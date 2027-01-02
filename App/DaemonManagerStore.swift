import Foundation
import SwiftUI
import UIKit

/// Curated launchd daemon groups adapted from lara-f2's DaemonCatalog.swift
/// (ported from Cyanide's daemon_catalog.m, based on Nugget's daemon list,
/// AGPL-3.0). Every toggle only adds or removes label->true entries in
/// launchd's disabled.plist through LaunchdOps, so it stays a plain plist edit.
struct DaemonGroup: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let summary: String
    let symbol: String
    let labels: [String]
    let caution: String?
    let advanced: Bool
}

enum DaemonCatalog {
    static let groups: [DaemonGroup] = [
        DaemonGroup(id: "ota", title: "Software Updates", summary: "iOS stops checking for and downloading updates. Same switch as OTA & Screen Time.", symbol: "arrow.down.circle", labels: ["com.apple.mobile.softwareupdated", "com.apple.OTATaskingAgent", "com.apple.softwareupdateservicesd", "com.apple.mobile.NRDUpdated"], caution: nil, advanced: false),
        DaemonGroup(id: "usage", title: "Usage Tracking", summary: "Stops collecting app usage statistics.", symbol: "chart.bar", labels: ["com.apple.UsageTrackingAgent"], caution: nil, advanced: false),
        DaemonGroup(id: "screentime", title: "Screen Time", summary: "Screen Time limits, Ask to Buy and Family Sharing requests stop working.", symbol: "hourglass", labels: ["com.apple.ScreenTimeAgent", "com.apple.familycircled", "com.apple.familynotification", "com.apple.asktod"], caution: nil, advanced: false),
        DaemonGroup(id: "gamecenter", title: "Game Center", summary: "Game Center sign-in, achievements and leaderboards stop working.", symbol: "gamecontroller", labels: ["com.apple.gamed"], caution: nil, advanced: false),
        DaemonGroup(id: "tips", title: "Tips", summary: "No more Tips notifications.", symbol: "lightbulb", labels: ["com.apple.tipsd"], caution: nil, advanced: false),
        DaemonGroup(id: "followup", title: "Setup Suggestions", summary: "Removes Settings suggestions such as \"Finish setting up your iPhone\".", symbol: "exclamationmark.bubble", labels: ["com.apple.followupd"], caution: nil, advanced: false),
        DaemonGroup(id: "wapi", title: "Chinese WLAN (WAPI)", summary: "WAPI networks, used mainly in China, can no longer be joined.", symbol: "wifi", labels: ["com.apple.wifi.wapic"], caution: nil, advanced: false),
        DaemonGroup(id: "vpn", title: "IPsec VPN", summary: "The built-in IPsec (IKEv1) VPN stops working. VPN apps are not affected.", symbol: "lock.shield", labels: ["com.apple.racoon"], caution: nil, advanced: false),
        DaemonGroup(id: "assistivetouch", title: "AssistiveTouch", summary: "The AssistiveTouch button stops working.", symbol: "circle.circle", labels: ["com.apple.assistivetouchd"], caution: nil, advanced: false),
        DaemonGroup(id: "hotspot", title: "Personal Hotspot", summary: "Sharing your cellular connection stops working.", symbol: "personalhotspot", labels: ["com.apple.MobileInternetSharing"], caution: nil, advanced: false),
        DaemonGroup(id: "watchface", title: "Watch Face Sync", summary: "Apple Watch faces no longer sync from this iPhone.", symbol: "applewatch", labels: ["com.apple.nanotimekitcompaniond"], caution: nil, advanced: false),
        DaemonGroup(id: "musiccloud", title: "Music Cloud Library", summary: "Apple Music / iTunes cloud library sync stops.", symbol: "music.note", labels: ["com.apple.itunescloudd"], caution: nil, advanced: false),
        DaemonGroup(id: "diagnostics", title: "Diagnostics", summary: "Hardware and performance diagnostics stop, including sysdiagnose.", symbol: "stethoscope", labels: ["com.apple.diagnosticd", "com.apple.diagnosticextensionsd", "com.apple.diagnosticservicesd", "com.apple.diagnosticspushd", "com.apple.symptomsd-diag", "com.apple.sysdiagnose", "com.apple.sysdiagnose_helper"], caution: nil, advanced: true),
        DaemonGroup(id: "crashreports", title: "Logs & Crash Reports", summary: "System logging and crash reports stop.", symbol: "doc.text.magnifyingglass", labels: ["com.apple.ReportCrash", "com.apple.ReportMemoryException", "com.apple.OTACrashCopier", "com.apple.analyticsd", "com.apple.wifianalyticsd", "com.apple.aslmanager", "com.apple.coresymbolicationd", "com.apple.crash_mover", "com.apple.crashreportcopymobile", "com.apple.DumpBasebandCrash", "com.apple.DumpPanic", "com.apple.logd", "com.apple.logd_helper", "com.apple.logd_reporter", "com.apple.hangreporter", "com.apple.hangtracerd", "com.apple.spindump", "com.apple.tailspind", "com.apple.rtcreportingd", "com.apple.syslogd", "com.apple.signpost.signpost_reporter", "com.apple.pluginkit.pkreporter", "com.apple.ProxiedCrashCopier.ProxyingDevice", "com.apple.ReportSystemMemory"], caution: "Panic and crash logs are no longer saved, so a reboot from a failed run can't be diagnosed. Turn this back on before reporting a bug.", advanced: true),
        DaemonGroup(id: "spotlight", title: "Spotlight", summary: "Searching from the Home Screen and in apps stops working.", symbol: "magnifyingglass", labels: ["com.apple.searchd", "com.apple.corespotlightservice", "com.apple.spotlightknowledged", "com.apple.spotlightknowledged.updater", "com.apple.spotlight.IndexAgent"], caution: "Spotlight search, app search and Siri Suggestions stop working.", advanced: true),
        DaemonGroup(id: "siri", title: "Siri & Dictation", summary: "Siri, Voice Control and dictation stop working.", symbol: "waveform", labels: ["com.apple.assistant_service", "com.apple.assistantd", "com.apple.voiced"], caution: "Siri, \"Hey Siri\", Voice Control and keyboard dictation stop working.", advanced: true),
        DaemonGroup(id: "health", title: "HealthKit", summary: "The Health app and apps that use health data stop getting updates.", symbol: "heart", labels: ["com.apple.healthd"], caution: "Health data stops being recorded and synced, including from Apple Watch.", advanced: true),
        DaemonGroup(id: "wallet", title: "Wallet", summary: "Wallet passes and Apple Pay stop working.", symbol: "wallet.pass", labels: ["com.apple.passd"], caution: "Apple Pay, transit cards, car keys and all Wallet passes stop working.", advanced: true),
        DaemonGroup(id: "location", title: "Location Services", summary: "GPS and everything that needs your location stops working.", symbol: "location", labels: ["com.apple.locationd"], caution: "Maps, Find My, Weather, location-based reminders and the Location Services toggle stop working.", advanced: true),
        DaemonGroup(id: "thermal", title: "Thermal Monitor", summary: "iOS stops lowering performance when the device gets warm.", symbol: "thermometer.medium", labels: ["com.apple.thermalmonitord"], caution: "Without thermalmonitord iOS no longer throttles when hot. The device can get very warm under load; the hardware still shuts down at critical temperatures.", advanced: true)
    ]

    static let legacyLabels: [String] = [
        "com.apple.atc.atwakeup",
        "com.apple.wapic",
        "com.apple.printd",
        "com.apple.sysdiagnose.darwinos",
        "com.apple.ReportCrash.Jetsam",
        "com.apple.logd.admin",
        "com.apple.logd.events",
        "com.apple.logd.watchdog",
        "com.apple.logd_reporter.report_statistics",
        "com.apple.system.logger",
        "com.apple.ProxiedCrashCopier"
    ]

    static let legacyRecoveryGroupID = "legacy-recovery"

    static func legacyRecoveryGroup(present: [String]) -> DaemonGroup? {
        guard !present.isEmpty else { return nil }
        return DaemonGroup(
            id: legacyRecoveryGroupID,
            title: "Legacy Disabled Services",
            summary: "Older tools could disable these labels. Tap Remove entries to clear their persisted disabled flags.",
            symbol: "arrow.uturn.backward.circle",
            labels: present,
            caution: nil,
            advanced: true
        )
    }
}

@MainActor
final class DaemonManagerStore: ObservableObject {
    @Published private(set) var disabledLabels: Set<String> = []
    @Published private(set) var loaded = false
    @Published private(set) var parseError: String?
    @Published private(set) var backupExists = false
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false

    private var refreshGeneration = 0

    var standardGroups: [DaemonGroup] {
        DaemonCatalog.groups.filter { !$0.advanced }
    }

    var advancedGroups: [DaemonGroup] {
        var result = DaemonCatalog.groups.filter { $0.advanced }
        let legacy = DaemonCatalog.legacyLabels.filter { disabledLabels.contains($0) }
        if let recovery = DaemonCatalog.legacyRecoveryGroup(present: legacy) {
            result.append(recovery)
        }
        return result
    }

    var groups: [DaemonGroup] {
        standardGroups + advancedGroups
    }

    var disabledGroupCount: Int {
        DaemonCatalog.groups.filter { group in
            group.labels.allSatisfy { disabledLabels.contains($0) }
        }.count
    }

    private nonisolated static func snapshot() -> (labels: Set<String>, parseError: String?, backupExists: Bool) {
        let read = LaunchdOps.readDisabled()
        let parseError: String?
        var set = Set<String>()
        if !read.ok {
            parseError = "disabled.plist could not be parsed; edits are disabled."
        } else {
            parseError = nil
            for (key, value) in read.dict {
                guard let label = key as? String else { continue }
                if FileTools.boolValue(value) == true {
                    set.insert(label)
                }
            }
        }
        let fm = FileManager.default
        let backupExists = fm.fileExists(atPath: LaunchdOps.backupURL().path)
            || fm.fileExists(atPath: LaunchdOps.missingMarkerURL().path)
        return (set, parseError, backupExists)
    }

    func refresh() {
        refreshGeneration += 1
        let gen = refreshGeneration
        DispatchQueue.global(qos: .userInitiated).async {
            let snap = DaemonManagerStore.snapshot()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isBusy, self.refreshGeneration == gen else { return }
                self.loaded = true
                self.parseError = snap.parseError
                self.disabledLabels = snap.labels
                self.backupExists = snap.backupExists
            }
        }
    }

    func isDisabled(_ label: String) -> Bool {
        disabledLabels.contains(label)
    }

    func setGroup(_ group: DaemonGroup, disabled: Bool) {
        guard !isBusy else { return }
        refreshGeneration += 1
        isBusy = true
        banner = nil
        let groupID = group.id
        let labels = group.labels
        DispatchQueue.global(qos: .userInitiated).async {
            let result: (ok: Bool, message: String)
            if groupID == "ota" {
                result = LaunchdOps.setOTA(disabled: disabled)
            } else {
                result = LaunchdOps.applyLabels(labels, disabled: disabled)
            }
            let snap = DaemonManagerStore.snapshot()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.banner = result.message
                self.bannerIsError = !result.ok
                self.loaded = true
                self.parseError = snap.parseError
                self.disabledLabels = snap.labels
                self.backupExists = snap.backupExists
                UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
            }
        }
    }

    func restoreBackup() {
        guard !isBusy else { return }
        refreshGeneration += 1
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = LaunchdOps.restoreDisabledBackup()
            let snap = DaemonManagerStore.snapshot()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.banner = result.message
                self.bannerIsError = !result.ok
                self.loaded = true
                self.parseError = snap.parseError
                self.disabledLabels = snap.labels
                self.backupExists = snap.backupExists
                UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
            }
        }
    }
}

struct DaemonManagerView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var store: DaemonManagerStore
    @State private var query = ""
    @State private var pendingDisable: DaemonGroup?
    @State private var showRestoreConfirm = false

    private var canEdit: Bool {
        access.isReady && !store.isBusy && store.loaded && store.parseError == nil
    }

    private func matchesQuery(_ group: DaemonGroup) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        return group.title.localizedCaseInsensitiveContains(q)
            || group.summary.localizedCaseInsensitiveContains(q)
            || group.labels.contains { $0.localizedCaseInsensitiveContains(q) }
    }

    private var filteredStandardGroups: [DaemonGroup] {
        store.standardGroups.filter(matchesQuery)
    }

    private var filteredAdvancedGroups: [DaemonGroup] {
        store.advancedGroups.filter(matchesQuery)
    }

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Daemon Manager")
                        .font(.system(size: 28, weight: .semibold, design: .default))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "Disable curated groups of launchd services by writing labels into /private/var/db/com.apple.xpc.launchd/disabled.plist. The original plist is backed up once in Documents/ModBackups/Launchd and every write is read back. Reboot to apply; switching a group back on removes its labels.")

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first. disabled.plist is hidden from the sandbox until Terminus opens it.")
                    }
                    if let error = store.parseError {
                        InsetNote(icon: "exclamationmark.triangle.fill", tint: VColor.danger, text: error)
                    }
                    ModBanner(message: store.banner, isError: store.bannerIsError)

                    VStack(spacing: 9) {
                        KeyRow(label: "GROUPS OFF", value: "\(store.disabledGroupCount) of \(DaemonCatalog.groups.count)",
                               tint: store.disabledGroupCount > 0 ? VColor.copper : VColor.muted)
                        KeyRow(label: "LABELS", value: "\(store.disabledLabels.count) disabled",
                               tint: store.disabledLabels.isEmpty ? VColor.muted : VColor.copper)
                        KeyRow(label: "BACKUP", value: store.backupExists ? "Saved" : "None yet",
                               tint: store.backupExists ? VColor.signal : VColor.muted)
                    }
                    .panel(padding: 14)

                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VColor.muted)
                        TextField("Filter daemons or labels…", text: $query)
                            .font(.system(size: 14))
                            .foregroundStyle(VColor.text)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        if !query.isEmpty {
                            Button {
                                query = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(VColor.muted)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear filter")
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(VColor.panel))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))

                    ForEach(filteredStandardGroups) { group in
                        groupCard(group)
                    }

                    if !filteredAdvancedGroups.isEmpty {
                        Text("ADVANCED · USE WITH CAUTION")
                            .font(.vsMono(10, weight: .semibold))
                            .tracking(1.6)
                            .foregroundStyle(VColor.copper)
                            .padding(.top, 6)

                        ForEach(filteredAdvancedGroups) { group in
                            groupCard(group)
                        }
                    }

                    if filteredStandardGroups.isEmpty && filteredAdvancedGroups.isEmpty {
                        InsetNote(icon: "magnifyingglass", tint: VColor.muted,
                                  text: "No daemon groups or labels match \"\(query)\".")
                    }

                    Button {
                        showRestoreConfirm = true
                    } label: {
                        SecondaryLabel(icon: "arrow.uturn.backward", title: "Restore original disabled.plist")
                    }
                    .buttonStyle(PressStyle())
                    .frame(maxWidth: .infinity)
                    .disabled(!access.isReady || store.isBusy || !store.backupExists)
                    .opacity(!access.isReady || store.isBusy || !store.backupExists ? 0.38 : 1)

                    Text(LaunchdOps.disabledPath)
                        .font(.vsMono(9.5))
                        .foregroundStyle(VColor.muted.opacity(0.75))
                        .textSelection(.enabled)
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Daemon Manager")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear { if access.isReady { store.refresh() } }
        .onChange(of: access.isReady) { _, ready in if ready { store.refresh() } }
        .alert("Disable \(pendingDisable?.title ?? "daemons")?",
               isPresented: Binding(get: { pendingDisable != nil },
                                    set: { if !$0 { pendingDisable = nil } })) {
            Button("Cancel", role: .cancel) { pendingDisable = nil }
            Button("Disable", role: .destructive) {
                if let group = pendingDisable {
                    store.setGroup(group, disabled: true)
                }
                pendingDisable = nil
            }
        } message: {
            if let group = pendingDisable {
                Text(group.caution ?? group.summary + " Reboot to apply; you can re-enable the group later.")
            } else {
                Text("Reboot to apply.")
            }
        }
        .alert("Restore original disabled.plist?", isPresented: $showRestoreConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Restore", role: .destructive) { store.restoreBackup() }
        } message: {
            Text("Writes the first backup of disabled.plist back and verifies the read-back. Reboot to apply.")
        }
    }

    @ViewBuilder
    private func groupCard(_ group: DaemonGroup) -> some View {
        let disabled = group.labels.allSatisfy { store.isDisabled($0) }
        let anyDisabled = group.labels.contains { store.isDisabled($0) }
        let tint: Color = disabled ? VColor.copper : (anyDisabled ? VColor.info : VColor.muted)
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(VColor.raised)
                    Image(systemName: group.symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(tint)
                }
                .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.title)
                        .font(.system(size: 15, weight: .semibold, design: .default))
                        .foregroundStyle(VColor.text)
                    Text(disabled ? "Disabled · \(group.labels.count) label(s)"
                         : (anyDisabled ? "Partly disabled" : "Enabled · \(group.labels.count) label(s)"))
                        .font(.vsMono(9.5, weight: .semibold))
                        .foregroundStyle(tint)
                }
                Spacer(minLength: 0)
                if group.id == DaemonCatalog.legacyRecoveryGroupID {
                    ActionButton(title: "Remove entries", icon: "trash", tint: VColor.raised, filled: false,
                                 fullWidth: false, enabled: canEdit) {
                        store.setGroup(group, disabled: false)
                    }
                } else {
                    HStack(spacing: 6) {
                        if anyDisabled && !disabled {
                            Button {
                                store.setGroup(group, disabled: false)
                            } label: {
                                Text("Enable")
                                    .font(.system(size: 12, weight: .semibold, design: .default))
                                    .foregroundStyle(VColor.ink)
                                    .padding(.horizontal, 10)
                                    .frame(height: 36)
                                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(VColor.copper))
                                    .padding(.vertical, 4)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Enable \(group.title)")
                        }
                        Button {
                            if disabled {
                                store.setGroup(group, disabled: false)
                            } else {
                                pendingDisable = group
                            }
                        } label: {
                            Text(disabled ? "Enable" : "Disable")
                                .font(.system(size: 12, weight: .semibold, design: .default))
                                .foregroundStyle(disabled ? VColor.ink : VColor.text)
                                .padding(.horizontal, 12)
                                .frame(height: 36)
                                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(disabled ? VColor.copper : VColor.raised))
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(VColor.stroke, lineWidth: 1))
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(disabled ? "Enable \(group.title)" : "Disable \(group.title)")
                    }
                }
            }
            ModHeaderText(text: group.summary)
            if let caution = group.caution {
                InsetNote(icon: "exclamationmark.triangle.fill", tint: VColor.danger, text: caution)
            }
            Text(group.labels.joined(separator: ", "))
                .font(.vsMono(9))
                .foregroundStyle(VColor.muted.opacity(0.75))
                .lineLimit(3)
                .textSelection(.enabled)
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(VColor.panel))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
        .disabled(!canEdit)
        .opacity(!canEdit ? 0.6 : 1)
    }
}
