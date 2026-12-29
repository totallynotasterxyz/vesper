import Darwin
import Foundation
import SwiftUI
import UIKit

@MainActor
final class AccessModel: ObservableObject {
    @Published private(set) var isPreparing = false
    @Published private(set) var isReady = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var statusLine = "Sandbox is closed. Nothing has been touched."
    @Published private(set) var logs: [String] = []
    @Published private(set) var lastError: String?
    @Published private(set) var tokensCached = false
    @Published private(set) var attemptsBlocked = false
    @Published private(set) var interruptedRuns = 0
    @Published private(set) var ownershipGuardTripped = false
    @Published private(set) var persistedStatus: String?

    let machine: String
    let build: String
    let osVersion: String
    let supported: Bool
    let profileSummary: String
    let profileIsStatic: Bool

    private static let maxLogLines = 220
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    init() {
        let info = ProcessInfo.processInfo.operatingSystemVersion
        let version = "\(info.majorVersion).\(info.minorVersion)"
            + (info.patchVersion > 0 ? ".\(info.patchVersion)" : "")
        let versionOK = info.majorVersion == 27 && (info.minorVersion < 2
            || (info.minorVersion == 2 && info.patchVersion <= 1))
        let bridgeOK = vesper_build_supported()

        machine = AccessModel.sysctlString("hw.machine")
        build = AccessModel.sysctlString("kern.osversion")
        osVersion = version
        supported = versionOK && bridgeOK
        profileSummary = vesper_target_summary()
        profileIsStatic = vesper_profile_is_static()
        tokensCached = vesper_tokens_cached_for_boot()
        interruptedRuns = vesper_interrupted_run_count()
        attemptsBlocked = vesper_attempts_blocked()
        ownershipGuardTripped = vesper_ownership_guard_tripped()
        persistedStatus = vesper_persisted_status()

        if attemptsBlocked {
            statusLine = "Paused after \(interruptedRuns) interrupted runs."
            lastError = blockedMessage
        } else if let persisted = persistedStatus {
            statusLine = "Last run — \(persisted)"
        }

        vesper_set_log_handler { [weak self] line in
            DispatchQueue.main.async {
                self?.ingest(line)
            }
        }
    }

    var deviceLine: String {
        "\(machine) · iOS \(osVersion) (\(build))"
    }

    var unsupportedReason: String? {
        if supported { return nil }
        return "Terminus covers arm64e iPhones/iPads on iOS 27.0–27.2.1 release builds (24A/24B). This device is outside that window."
    }

    var blockedMessage: String {
        "Terminus is paused after \(interruptedRuns) interrupted runs in a row. Reboot the device, wait a minute, then tap Reset attempts."
    }

    /// Re-read the persisted attempt counters and last-run status.
    func refreshAttemptState() {
        interruptedRuns = vesper_interrupted_run_count()
        attemptsBlocked = vesper_attempts_blocked()
        ownershipGuardTripped = vesper_ownership_guard_tripped()
        persistedStatus = vesper_persisted_status()
    }

    /// Silently re-consume tokens cached for this boot so a relaunch is
    /// immediate. Runs off the main actor because consuming tokens or repairing
    /// a stale path window can bring up the kernel session and run probes.
    func restoreCachedIfPossible() {
        guard !isReady, !isPreparing, supported else { return }
        tokensCached = vesper_tokens_cached_for_boot()
        isPreparing = true
        let hadCache = tokensCached
        DispatchQueue.global(qos: .userInitiated).async {
            let alreadyLive = vesper_has_sandbox_access()
            let live = alreadyLive || (hadCache && vesper_consume_cached_tokens())
            let window = vesper_misdb_window_state()
            let stillCached = vesper_tokens_cached_for_boot()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isPreparing = false
                guard !self.isReady else { return }
                self.tokensCached = stillCached
                if live {
                    self.isReady = true
                    self.lastError = nil
                    self.progress = 1
                    self.statusLine = window == "none"
                        ? "Access ready — sandbox access restored for this boot."
                        : "Access ready — sandbox tokens restored; mis.db uses the \(window) path window."
                    self.refreshAttemptState()
                } else if hadCache {
                    self.statusLine = "Cached tokens do not cover the protected mis.db paths — tap Prepare Access."
                    self.lastError = "Cached sandbox tokens could not open /private/var/MobileDevice/ProvisioningProfiles in this process."
                }
            }
        }
    }

    func prepare() {
        guard !isPreparing, !isReady else { return }
        refreshAttemptState()
        guard supported else {
            statusLine = unsupportedReason ?? "Unsupported build."
            return
        }
        if attemptsBlocked {
            statusLine = "Paused after \(interruptedRuns) interrupted runs."
            lastError = blockedMessage
            return
        }

        isPreparing = true
        lastError = nil
        progress = 0.03
        logs.removeAll(keepingCapacity: true)
        statusLine = "Starting Terminus for this exact build…"
        ingest("— prepare \(machine) · iOS \(osVersion) (\(build)) —")
        beginKeepAlive()

        DispatchQueue.global(qos: .userInitiated).async {
            if vesper_has_sandbox_access() {
                let window = vesper_misdb_window_state()
                DispatchQueue.main.async { [weak self] in
                    let message = window == "none"
                        ? "Access ready — sandbox tokens are live."
                        : "Access ready — sandbox tokens live; mis.db uses the \(window) path window."
                    self?.finish(success: true, message: message)
                }
                return
            }

            let cached = vesper_consume_cached_tokens()
            if cached {
                let window = vesper_misdb_window_state()
                DispatchQueue.main.async { [weak self] in
                    let message = window == "none"
                        ? "Access ready — tokens restored for this boot."
                        : "Access ready — tokens restored; mis.db uses the \(window) path window."
                    self?.finish(success: true, message: message)
                }
                return
            }

            let status = vesper_sandbox_escape()
            let detail = vesper_last_status()
            let window = vesper_misdb_window_state()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if status == 0 {
                    let message = window == "none"
                        ? "Access ready — sandbox extensions live for / and /private/var."
                        : "Access ready — sandbox tokens live; mis.db uses the \(window) path window."
                    self.finish(success: true, message: message)
                } else {
                    self.finish(success: false, message: detail)
                }
            }
        }
    }

    func resetAttempts() {
        vesper_reset_attempts()
        vesper_reset_ownership_guard()
        refreshAttemptState()
        lastError = nil
        statusLine = "Attempt counters and ownership guard cleared. Reboot before retrying if the device restarted mid-run."
    }

    /// Log + device state for sharing diagnostics.
    func diagnosticsText() -> String {
        var lines: [String] = []
        lines.append("Vesper \(AccessModel.appVersion) diagnostics")
        lines.append("Device: \(deviceLine)")
        lines.append("Profile: \(profileSummary) (\(profileIsStatic ? "built-in" : "KPF auto"))")
        lines.append("Supported: \(supported ? "yes" : "no")")
        lines.append("Access ready: \(isReady ? "yes" : "no")")
        lines.append("Token cache: \(tokensCached ? "present for this boot" : "empty")")
        lines.append("mis.db path window: \(vesper_misdb_window_state())")
        let windowErr = vesper_misdb_window_error()
        if !windowErr.isEmpty { lines.append("Last window error: \(windowErr)") }
        lines.append("Interrupted runs: \(interruptedRuns) of 2\(attemptsBlocked ? " (paused)" : "")")
        lines.append("Ownership guard: \(ownershipGuardTripped ? "tripped (paused)" : "clear")")
        let ownErr = vesper_ownership_error()
        if !ownErr.isEmpty { lines.append("Last ownership error: \(ownErr)") }
        lines.append("Status: \(statusLine)")
        lines.append("--- log (\(logs.count) lines) ---")
        lines.append(contentsOf: logs)
        return lines.joined(separator: "\n")
    }

    nonisolated static var appVersion: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    private func finish(success: Bool, message: String) {
        endKeepAlive()
        isPreparing = false
        isReady = success
        lastError = success ? nil : message
        statusLine = message
        tokensCached = vesper_tokens_cached_for_boot()
        refreshAttemptState()
        if success { progress = 1 }
        ingest(success ? "— access ready —" : "— failed: \(message) —")
        UINotificationFeedbackGenerator().notificationOccurred(success ? .success : .error)
    }

    // MARK: - Keeping the exploit alive

    /// The kernelcache download and ANE bring-up must not be interrupted by
    /// the screen locking or the app being suspended right away.
    private func beginKeepAlive() {
        UIApplication.shared.isIdleTimerDisabled = true
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Terminus") { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.ingest("— background time expired; iOS may pause Vesper —")
                if self.backgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(self.backgroundTask)
                    self.backgroundTask = .invalid
                }
                if !self.isPreparing {
                    UIApplication.shared.isIdleTimerDisabled = false
                }
            }
        }
    }

    private func endKeepAlive() {
        UIApplication.shared.isIdleTimerDisabled = false
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - Log

    private func ingest(_ rawLine: String) {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        logs.append(line)
        if logs.count > AccessModel.maxLogLines {
            logs.removeFirst(logs.count - AccessModel.maxLogLines)
        }

        let lower = line.lowercased()
        if lower.contains("waiting") && lower.contains("settle") {
            bump(0.06, "Waiting for the system to settle after boot…")
        } else if lower.contains("kernelcache downloading") {
            bump(0.10, "Downloading the exact-build kernelcache from Apple…")
        } else if lower.contains("kernelcache downloaded") || lower.contains("cache hit") {
            bump(0.30, "Kernelcache ready — matching it against this device…")
        } else if lower.contains("kpf") || lower.contains("patchfinder") || lower.contains("derived") {
            bump(0.42, "Patchfinder is deriving offsets from the kernelcache…")
        } else if lower.contains("kaslr") {
            bump(0.56, "Resolving the KASLR slide…")
        } else if lower.contains("profile") {
            bump(0.64, "Profile selected — preparing the ANE carriers…")
        } else if lower.contains("bulk") || lower.contains("ane") || lower.contains("carrier") {
            bump(0.74, "Bringing up the ANE kernel primitive…")
        } else if lower.contains("krw") {
            bump(0.80, "Kernel R/W coming up…")
        } else if lower.contains("token") || lower.contains("sandbox") || lower.contains("window") {
            bump(0.90, "Issuing sandbox extensions for the protected paths…")
        }
    }

    private func bump(_ value: Double, _ text: String) {
        guard isPreparing else { return }
        if value > progress { progress = value }
        statusLine = text
    }

    private static func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "?" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "?" }
        return String(cString: buffer)
    }
}
