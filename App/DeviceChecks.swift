import Foundation

struct CheckItem: Identifiable, Sendable {
    enum Status: Sendable {
        case pass, warn, fail, info
    }

    let id: String
    let title: String
    let detail: String
    let status: Status
}

/// Read-only health snapshot of the device, runtime state and revocation
/// lists. Shown in the Checks sheet and safe to run off the main thread.
enum DeviceChecks {
    struct AccessSnapshot: Sendable {
        let machine: String
        let osVersion: String
        let build: String
        let supported: Bool
        let unsupportedReason: String?
        let isReady: Bool
        let attemptsBlocked: Bool
        let interruptedRuns: Int
        let persistedStatus: String?

        @MainActor
        init(access: AccessModel) {
            access.refreshAttemptState()
            self.machine = access.machine
            self.osVersion = access.osVersion
            self.build = access.build
            self.supported = access.supported
            self.unsupportedReason = access.unsupportedReason
            self.isReady = access.isReady
            self.attemptsBlocked = access.attemptsBlocked
            self.interruptedRuns = access.interruptedRuns
            self.persistedStatus = access.persistedStatus
        }
    }

    /// Collect all health checks completely off `@MainActor` in one pass.
    nonisolated static func collect(snapshot: AccessSnapshot) -> [CheckItem] {
        var items: [CheckItem] = []

        // 1. Support gate
        if snapshot.supported {
            items.append(CheckItem(
                id: "support",
                title: "Terminus support gate",
                detail: "\(snapshot.machine) on iOS \(snapshot.osVersion) (\(snapshot.build)) is inside the arm64e iOS 27.0–27.2.1 window.",
                status: .pass))
        } else {
            items.append(CheckItem(
                id: "support",
                title: "Terminus support gate",
                detail: snapshot.unsupportedReason ?? "Unsupported build.",
                status: .fail))
        }

        // 2. Interrupted runs
        if snapshot.attemptsBlocked {
            items.append(CheckItem(
                id: "attempts",
                title: "Interrupted runs",
                detail: "\(snapshot.interruptedRuns) of 2 — Terminus is paused. Reboot, wait a minute, then Reset attempts.",
                status: .fail))
        } else if snapshot.interruptedRuns > 0 {
            items.append(CheckItem(
                id: "attempts",
                title: "Interrupted runs",
                detail: "\(snapshot.interruptedRuns) of 2 — one more interrupted run pauses Terminus until you reset attempts.",
                status: .warn))
        } else {
            items.append(CheckItem(
                id: "attempts",
                title: "Interrupted runs",
                detail: "0 of 2 — the attempt counter is clean.",
                status: .pass))
        }

        // 3. Sandbox access, verified live
        if snapshot.isReady {
            if vesper_has_sandbox_access() {
                let window = vesper_misdb_window_state()
                items.append(CheckItem(
                    id: "sandbox",
                    title: "Sandbox access",
                    detail: window == "none"
                        ? "Open — a live write test outside the app container succeeded."
                        : "Open — sandbox tokens are live; mis.db writes use the \(window) directory path window.",
                    status: .pass))
            } else {
                items.append(CheckItem(
                    id: "sandbox",
                    title: "Sandbox access",
                    detail: "Marked ready, but the live write test failed. Reboot and prepare access again.",
                    status: .fail))
            }
        } else {
            items.append(CheckItem(
                id: "sandbox",
                title: "Sandbox access",
                detail: "Closed — nothing outside the app container is writable yet.",
                status: .info))
        }

        // 4. Token cache
        let cached = vesper_tokens_cached_for_boot()
        if cached && snapshot.isReady {
            items.append(CheckItem(
                id: "tokens",
                title: "Boot token cache",
                detail: "Cached for this boot and live — relaunching restores access without re-running Terminus.",
                status: .pass))
        } else if cached {
            items.append(CheckItem(
                id: "tokens",
                title: "Boot token cache",
                detail: "Cached for this boot but not active in this process. Relaunch Vesper, or prepare access again.",
                status: .warn))
        } else {
            items.append(CheckItem(
                id: "tokens",
                title: "Boot token cache",
                detail: "Empty — tokens are issued once when Terminus runs and stay valid until the device reboots.",
                status: .info))
        }

        // 5. APFS ownership helper
        if vesper_ownership_guard_tripped() {
            items.append(CheckItem(
                id: "ownership",
                title: "APFS ownership helper",
                detail: "Paused — the device restarted during an ownership change. Tap Reset attempts (or delete Documents/.terminus_own_attempt) before editing root-owned files.",
                status: .fail))
        } else if snapshot.isReady {
            let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            let journalCount: Int
            if let journal = docsURL?.appendingPathComponent("terminus_owned.txt"),
               let text = try? String(contentsOf: journal, encoding: .utf8) {
                journalCount = text.split(separator: "\n").count
            } else {
                journalCount = 0
            }
            items.append(CheckItem(
                id: "ownership",
                title: "APFS ownership helper",
                detail: "Ready — root-owned or immutable system files are handed to mobile through Terminus before writing. \(journalCount) path(s) journaled in Documents/terminus_owned.txt.",
                status: .pass))
        } else {
            items.append(CheckItem(
                id: "ownership",
                title: "APFS ownership helper",
                detail: "Locked — prepare access before changing ownership of root-owned system files.",
                status: .info))
        }

        // 6. Revocation lists
        let entries = BlacklistStore.readEntries()
        let present = entries.filter(\.exists)
        let unreadable = entries.filter { $0.readError != nil }
        let entryTotal = present.reduce(0) { $0 + $1.entryCount }
        if !unreadable.isEmpty {
            items.append(CheckItem(
                id: "lists",
                title: "MobileIdentityData lists",
                detail: "Unreadable: \(unreadable.map(\.name).joined(separator: ", ")). Try refreshing.",
                status: .fail))
        } else if present.isEmpty {
            if snapshot.isReady {
                items.append(CheckItem(
                    id: "lists",
                    title: "MobileIdentityData lists",
                    detail: "None of the known or discovered blacklist plists exist under the MobileIdentityData directories on this build.",
                    status: .warn))
            } else {
                items.append(CheckItem(
                    id: "lists",
                    title: "MobileIdentityData lists",
                    detail: "Locked — prepare access to inspect /private/var/db/MobileIdentityData.",
                    status: .info))
            }
        } else {
            let missing = entries.filter { !$0.exists }.map(\.name)
            let missingNote = missing.isEmpty ? "" : " Not present: \(missing.joined(separator: ", "))."
            if entryTotal == 0 {
                items.append(CheckItem(
                    id: "lists",
                    title: "MobileIdentityData lists",
                    detail: "\(present.count) of \(entries.count) files readable · all empty.\(missingNote)",
                    status: .pass))
            } else {
                items.append(CheckItem(
                    id: "lists",
                    title: "MobileIdentityData lists",
                    detail: "\(present.count) of \(entries.count) files readable · \(entryTotal) \(entryTotal == 1 ? "entry" : "entries") still listed. Clear the blacklist to empty them.\(missingNote)",
                    status: .warn))
            }
        }

        // 7. Backups
        let backups = BlacklistStore.listBackups()
        if let latest = backups.first {
            items.append(CheckItem(
                id: "backups",
                title: "Backups",
                detail: "\(backups.count) backup folder(s); latest is \(latest.name) (\(latest.fileLabel)).",
                status: .pass))
        } else {
            items.append(CheckItem(
                id: "backups",
                title: "Backups",
                detail: "No backups yet — the first clear saves a verified copy automatically.",
                status: .info))
        }

        // 8. Mis.db state and Mod backups
        let misList = MisDBSQL.statuses()
        let existingMis = misList.filter { $0.exists }
        let readableMis = existingMis.filter { $0.accessible }
        let misErrors = misList.filter { ($0.error?.isEmpty == false) && ($0.exists || snapshot.isReady) }
        if !snapshot.isReady && readableMis.isEmpty {
            items.append(CheckItem(
                id: "misdb",
                title: "Mis.db triggers",
                detail: "Locked — prepare access to inspect \(MisDBSQL.dbPath) and alternate locations.",
                status: .info))
        } else if existingMis.isEmpty {
            if let firstError = misErrors.first, let error = firstError.error {
                items.append(CheckItem(
                    id: "misdb",
                    title: "Mis.db triggers",
                    detail: "mis.db could not be read: \(error)",
                    status: .fail))
            } else {
                items.append(CheckItem(
                    id: "misdb",
                    title: "Mis.db triggers",
                    detail: "No mis.db was found at \(MisDBSQL.dbPath) or any alternate known location on this build.",
                    status: .warn))
            }
        } else if let firstError = readableMis.first(where: { $0.error != nil }) ?? existingMis.first(where: { $0.error != nil }) {
            items.append(CheckItem(
                id: "misdb",
                title: "Mis.db triggers",
                detail: "\(firstError.label) mis.db could not be read: \(firstError.error ?? "unknown error")",
                status: .fail))
        } else if readableMis.count == existingMis.count && readableMis.allSatisfy(\.bypassInstalled) {
            let summaries = readableMis.map { st in
                "\(st.label): \(st.validTriggers.count)/\(st.expectedTriggerCount) triggers, \(st.profileCount) profile(s), \(st.rejectedCount) rejected, \(st.bannedUUIDCount + st.bannedHashCount) banned"
            }
            items.append(CheckItem(
                id: "misdb",
                title: "Mis.db triggers",
                detail: "Hardened \(readableMis.count) location(s) · " + summaries.joined(separator: " · "),
                status: .pass))
        } else {
            let summaries = existingMis.map { st -> String in
                let state = st.accessible ? (st.bypassInstalled ? "hardened" : "not hardened") : "unreadable"
                return "\(st.label): \(state) (\(st.validTriggers.count)/\(st.expectedTriggerCount) triggers, schema \(st.schemaVersion ?? "?"))"
            }
            items.append(CheckItem(
                id: "misdb",
                title: "Mis.db triggers",
                detail: "mis.db status · " + summaries.joined(separator: " · "),
                status: .warn))
        }

        let related = MisDBRelatedStores.inspect()
        let legacy = MisDBRelatedStores.legacyProfileCount()
        if related.isEmpty && legacy == 0 {
            items.append(CheckItem(
                id: "revokestores",
                title: "Related revocation stores",
                detail: "No legacy MobileIdentityData or trustd revocation stores (valid.sqlite3, ocspcache.sqlite3) were found or are accessible.",
                status: .info))
        } else {
            var parts = related.map { "\($0.label): \($0.stateText)" }
            if legacy > 0 {
                parts.insert("\(legacy) legacy profile file(s) in ProvisioningProfiles", at: 0)
            }
            items.append(CheckItem(
                id: "revokestores",
                title: "Related revocation stores",
                detail: "Read-only inspection · " + parts.joined(separator: " · "),
                status: .info))
        }

        let modBackups = (try? FileManager.default.contentsOfDirectory(atPath: FileTools.backupsRoot().path)) ?? []
        if modBackups.isEmpty {
            items.append(CheckItem(
                id: "modbackups",
                title: "Mod backups",
                detail: "No mod backups yet — every mod saves the original plist or database to Documents/ModBackups before its first edit.",
                status: .info))
        } else {
            items.append(CheckItem(
                id: "modbackups",
                title: "Mod backups",
                detail: "\(modBackups.count) mod backup folder(s) in Documents/ModBackups: \(modBackups.sorted().joined(separator: ", ")).",
                status: .pass))
        }

        // 9. Free storage for the kernelcache download
        var freeBytes: Int64 = 0
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
           let values = try? caches.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            freeBytes = capacity
        }
        if freeBytes <= 0 {
            items.append(CheckItem(
                id: "storage",
                title: "Free storage",
                detail: "Available capacity could not be read on this device.",
                status: .info))
        } else if freeBytes < 500 * 1_048_576 {
            items.append(CheckItem(
                id: "storage",
                title: "Free storage",
                detail: String(format: "%.0f MB free — a kernelcache download may need about 300 MB.", Double(freeBytes) / 1_048_576),
                status: .warn))
        } else {
            items.append(CheckItem(
                id: "storage",
                title: "Free storage",
                detail: String(format: "%.1f GB available for the kernelcache and backups.", Double(freeBytes) / 1_073_741_824),
                status: .pass))
        }

        // 10. Last recorded run
        items.append(CheckItem(
            id: "last",
            title: "Last recorded run",
            detail: snapshot.persistedStatus ?? "No run has been recorded yet.",
            status: .info))

        return items
    }
}
