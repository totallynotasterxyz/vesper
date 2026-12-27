import Darwin
import Foundation
import SwiftUI

@MainActor
final class AccessModel: ObservableObject {
    @Published private(set) var isPreparing = false
    @Published private(set) var isReady = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var statusLine = "Sandbox is closed. Nothing has been touched."
    @Published private(set) var logs: [String] = []
    @Published private(set) var lastError: String?

    let machine: String
    let build: String
    let osVersion: String
    let supported: Bool
    let profileSummary: String
    let profileIsStatic: Bool

    private static let maxLogLines = 220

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

    /// Silently re-consume tokens cached for this boot so a relaunch is immediate.
    func restoreCachedIfPossible() {
        guard !isReady, !isPreparing, supported else { return }
        if vesper_has_sandbox_access() || vesper_consume_cached_tokens() {
            isReady = true
            progress = 1
            statusLine = "Access ready — sandbox tokens restored for this boot."
        }
    }

    func prepare() {
        guard !isPreparing, !isReady else { return }
        guard supported else {
            statusLine = unsupportedReason ?? "Unsupported build."
            return
        }
        if vesper_has_sandbox_access() {
            isReady = true
            progress = 1
            statusLine = "Access ready — sandbox tokens are live."
            return
        }

        isPreparing = true
        lastError = nil
        progress = 0.03
        logs.removeAll(keepingCapacity: true)
        statusLine = "Starting Terminus for this exact build…"
        ingest("— prepare \(machine) · iOS \(osVersion) (\(build)) —")

        DispatchQueue.global(qos: .userInitiated).async {
            let cached = vesper_consume_cached_tokens()
            if cached {
                DispatchQueue.main.async { [weak self] in
                    self?.finish(success: true,
                                 message: "Access ready — tokens restored for this boot.")
                }
                return
            }

            let status = vesper_sandbox_escape()
            let detail = vesper_last_status()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if status == 0 {
                    self.finish(success: true,
                                message: "Access ready — / and /private/var are writable.")
                } else {
                    self.finish(success: false, message: detail)
                }
            }
        }
    }

    func resetAttempts() {
        vesper_reset_attempts()
        lastError = nil
        statusLine = "Attempt counters cleared. Reboot before retrying if the device restarted mid-run."
    }

    private func finish(success: Bool, message: String) {
        isPreparing = false
        isReady = success
        lastError = success ? nil : message
        statusLine = message
        if success { progress = 1 }
        ingest(success ? "— access ready —" : "— failed: \(message) —")
    }

    private func ingest(_ rawLine: String) {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        logs.append(line)
        if logs.count > AccessModel.maxLogLines {
            logs.removeFirst(logs.count - AccessModel.maxLogLines)
        }

        let lower = line.lowercased()
        if lower.contains("kernelcache downloading") {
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
        } else if lower.contains("token") || lower.contains("sandbox") {
            bump(0.90, "Issuing sandbox extensions for / and /private/var…")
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
