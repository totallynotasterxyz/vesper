import Darwin
import Foundation
import UIKit

struct InstalledAppEntry: Identifiable, Sendable {
    let id: String
    let name: String
    let bundleID: String
    let hasValidationXattr: Bool
    let pluginPaths: [String]
    let markedPluginPaths: [String]
    let ownerSummary: String
    let error: String?

    var totalMarkedTargets: Int {
        (hasValidationXattr ? 1 : 0) + markedPluginPaths.count
    }

    var allTargetPaths: [String] {
        var out: [String] = []
        if hasValidationXattr || error != nil {
            out.append(id)
        }
        out.append(contentsOf: markedPluginPaths)
        return out
    }
}

/// Removes `com.apple.installd.validatedByFreeProfile` from sideloaded app
/// bundles and their embedded extensions (`.appex` / nested `.app`).
/// Reinstalling or refreshing an app may add the marker back.
enum AppLimitOps {
    static let key = "com.apple.installd.validatedByFreeProfile"
    static let roots = ["/private/var/containers/Bundle/Application"]

    static func nestedExtensionPaths(in bundlePath: String) -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        for sub in ["PlugIns", "Extensions", "Watch"] {
            let folder = bundlePath + "/" + sub
            guard FileTools.isDirectory(folder),
                  let items = try? fm.contentsOfDirectory(atPath: folder) else { continue }
            for item in items where item.hasSuffix(".appex") || item.hasSuffix(".app") {
                let full = folder + "/" + item
                var st = stat()
                if lstat(full, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
                    out.append(full)
                }
            }
        }
        return out.sorted()
    }

    private static func ownerLabel(for path: String) -> String {
        var st = stat()
        guard lstat(path, &st) == 0 else { return "unavailable" }
        let mode = String(st.st_mode & 0o7777, radix: 8)
        return "\(st.st_uid):\(st.st_gid) · 0\(mode)"
    }

    private static func probeXattr(_ path: String) -> (present: Bool, error: String?) {
        errno = 0
        let size = getxattr(path, key, nil, 0, 0, 0)
        if size >= 0 { return (true, nil) }
        let code = errno
        if code == ENOATTR { return (false, nil) }
        return (false, "\(String(cString: strerror(code))) (errno \(code))")
    }

    static func scan() -> [InstalledAppEntry] {
        guard vesper_has_sandbox_access() else { return [] }
        let fm = FileManager.default
        var results: [InstalledAppEntry] = []
        var seen = Set<String>()
        for root in roots {
            guard let uuids = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for uuid in uuids {
                let dir = root + "/" + uuid
                guard FileTools.isDirectory(dir) else { continue }
                guard let apps = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                for app in apps where app.hasSuffix(".app") {
                    let bundlePath = dir + "/" + app
                    guard fm.fileExists(atPath: bundlePath + "/embedded.mobileprovision") else { continue }
                    guard seen.insert(bundlePath).inserted else { continue }
                    let info: [String: Any]?
                    if let data = FileTools.readData(bundlePath + "/Info.plist"),
                       let parsed = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
                        info = parsed
                    } else {
                        info = nil
                    }
                    let displayName = (info?["CFBundleDisplayName"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let bundleName = (info?["CFBundleName"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let name = (displayName?.isEmpty == false ? displayName : nil)
                        ?? (bundleName?.isEmpty == false ? bundleName : nil)
                        ?? app
                    let bundleID = (info?["CFBundleIdentifier"] as? String) ?? "unknown"

                    let mainProbe = probeXattr(bundlePath)
                    let plugins = nestedExtensionPaths(in: bundlePath)
                    var markedPlugins: [String] = []
                    for plugin in plugins {
                        let p = probeXattr(plugin)
                        if p.present || p.error != nil {
                            markedPlugins.append(plugin)
                        }
                    }

                    results.append(InstalledAppEntry(
                        id: bundlePath,
                        name: name,
                        bundleID: bundleID,
                        hasValidationXattr: mainProbe.present,
                        pluginPaths: plugins,
                        markedPluginPaths: markedPlugins,
                        ownerSummary: ownerLabel(for: bundlePath),
                        error: mainProbe.error
                    ))
                }
            }
        }
        return results.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func attemptRemoveXattr(_ path: String) -> (error: String?, code: Int32) {
        errno = 0
        if removexattr(path, key, 0) != 0 {
            let code = errno
            if code == ENOATTR { return (nil, 0) }
            return (String(cString: strerror(code)), code)
        }
        return (nil, 0)
    }

    private static func ensureExecutableBundleMode(_ path: String) {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else { return }
        let perms = st.st_mode & 0o7777
        if (perms & 0o755) != 0o755 {
            _ = chmod(path, perms | 0o755)
        }
    }

    private static func verifyRemoved(_ path: String) -> String? {
        errno = 0
        if getxattr(path, key, nil, 0, 0, 0) >= 0 {
            return "marker is still present"
        }
        if errno != ENOATTR {
            return "verification failed: \(String(cString: strerror(errno)))"
        }
        return nil
    }

    /// Clear `com.apple.installd.validatedByFreeProfile` across a batch of
    /// bundle paths using at most one ownership repair pass for all blocked paths.
    static func removeValidationXattrs(at paths: [String]) -> (cleared: Int, failed: [String]) {
        let unique = Array(Set(paths)).sorted()
        guard !unique.isEmpty else { return (0, []) }

        var blocked: [String] = []
        var cleared = 0
        var failed: [String] = []

        for path in unique {
            let first = attemptRemoveXattr(path)
            if first.error == nil {
                if let verifyErr = verifyRemoved(path) {
                    failed.append("\((path as NSString).lastPathComponent): \(verifyErr)")
                } else {
                    cleared += 1
                }
            } else if first.code == EACCES || first.code == EPERM {
                blocked.append(path)
            } else {
                failed.append("\((path as NSString).lastPathComponent): \(first.error ?? "unknown error")")
            }
        }

        if !blocked.isEmpty {
            let ownNote = FileTools.makeWritable(items: blocked, forceItems: true)
            for path in blocked {
                ensureExecutableBundleMode(path)
            }
            sync()
            for path in blocked {
                let retry = attemptRemoveXattr(path)
                if let err = retry.error {
                    let suffix = (ownNote?.isEmpty == false) ? " [ownership: \(ownNote!)]" : ""
                    failed.append("\((path as NSString).lastPathComponent): \(err) (errno \(retry.code))\(suffix)")
                    continue
                }
                if let verifyErr = verifyRemoved(path) {
                    failed.append("\((path as NSString).lastPathComponent): \(verifyErr)")
                } else {
                    cleared += 1
                }
            }
        }

        if cleared > 0 {
            sync()
            PendingChange.post(subsystem: "App Install Limit", kind: .appRelaunch)
        }
        return (cleared, failed)
    }

    static func removeValidationXattr(at path: String) -> String? {
        let targets = [path] + nestedExtensionPaths(in: path)
        let res = removeValidationXattrs(at: targets)
        return res.failed.first
    }

    static func bypass(app: InstalledAppEntry) -> (ok: Bool, message: String) {
        let targets = app.allTargetPaths.isEmpty ? [app.id] : app.allTargetPaths
        let res = removeValidationXattrs(at: targets)
        if res.failed.isEmpty {
            return (true, "Cleared validation marker on \(app.name) (\(res.cleared) bundle target(s)).")
        }
        return (false, "Cleared \(res.cleared) target(s) on \(app.name). Failed: \(res.failed.prefix(2).joined(separator: "; "))")
    }

    static func bypassAll() -> (ok: Bool, message: String) {
        let allApps = scan()
        let targets = allApps.flatMap(\.allTargetPaths)
        guard !targets.isEmpty else {
            return (true, "No sideloaded app or extension currently carries the free-profile validation marker.")
        }
        let res = removeValidationXattrs(at: targets)
        if res.failed.isEmpty {
            return (true, "Cleared the validation marker from \(res.cleared) bundle target(s) in one pass. Retry installing or reboot if installd cached the previous count.")
        }
        if res.cleared == 0 {
            return (false, "No targets were changed. " + res.failed.prefix(3).joined(separator: "; "))
        }
        return (false, "Cleared \(res.cleared) target(s). Failed: " + res.failed.prefix(3).joined(separator: "; "))
    }
}

@MainActor
final class AppLimitStore: ObservableObject {
    @Published private(set) var apps: [InstalledAppEntry] = []
    @Published private(set) var scanned = false
    @Published private(set) var isScanning = false
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false

    private var scanGeneration = 0

    var markedCount: Int { apps.filter { $0.totalMarkedTargets > 0 }.count }
    var unreadableCount: Int { apps.filter { $0.error != nil }.count }
    var actionableCount: Int { apps.filter { $0.totalMarkedTargets > 0 || $0.error != nil }.count }

    func refresh() {
        guard !isBusy else { return }
        scanGeneration += 1
        let gen = scanGeneration
        isScanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let scannedApps = AppLimitOps.scan()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isBusy, self.scanGeneration == gen else { return }
                self.apps = scannedApps
                self.scanned = true
                self.isScanning = false
            }
        }
    }

    func bypassAll() {
        runAction { AppLimitOps.bypassAll() }
    }

    func bypassSingle(_ app: InstalledAppEntry) {
        runAction { AppLimitOps.bypass(app: app) }
    }

    private func runAction(_ work: @escaping () -> (ok: Bool, message: String)) {
        guard !isBusy else { return }
        scanGeneration += 1
        isBusy = true
        isScanning = false
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = work()
            let scannedApps = AppLimitOps.scan()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.apps = scannedApps
                self.scanned = true
                self.banner = result.message
                self.bannerIsError = !result.ok
                UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
            }
        }
    }
}
