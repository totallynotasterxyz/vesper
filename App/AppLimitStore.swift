import Darwin
import Foundation
import UIKit

struct InstalledAppEntry: Identifiable, Sendable {
    let id: String
    let name: String
    let bundleID: String
    let hasValidationXattr: Bool
    let error: String?
}

/// Removes `com.apple.installd.validatedByFreeProfile` from sideloaded app
/// bundles, the same xattr removal lara's "3 App Bypass" performs via the
/// sandbox escape. Reinstalling or refreshing an app may add the marker back.
enum AppLimitOps {
    static let key = "com.apple.installd.validatedByFreeProfile"
    static let roots = ["/private/var/containers/Bundle/Application"]

    static func scan() -> [InstalledAppEntry] {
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
                    let info = NSDictionary(contentsOfFile: bundlePath + "/Info.plist") as? [String: Any]
                    let name = (info?["CFBundleDisplayName"] as? String)
                        ?? (info?["CFBundleName"] as? String) ?? app
                    let bundleID = (info?["CFBundleIdentifier"] as? String) ?? "unknown"

                    errno = 0
                    let size = getxattr(bundlePath, key, nil, 0, 0, 0)
                    var has = false
                    var errorText: String?
                    if size >= 0 {
                        has = true
                    } else if errno != ENOATTR {
                        errorText = String(cString: strerror(errno))
                    }
                    results.append(InstalledAppEntry(
                        id: bundlePath, name: name, bundleID: bundleID,
                        hasValidationXattr: has, error: errorText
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

    static func removeValidationXattr(at path: String) -> String? {
        var result = attemptRemoveXattr(path)
        var ownNote: String?
        if result.error != nil && (result.code == EACCES || result.code == EPERM) {
            // The bundle directory may be root-owned or immutable; hand it to
            // mobile (and add owner write) before retrying the xattr removal.
            ownNote = FileTools.makeWritable(items: [path], forceItems: true)
            result = attemptRemoveXattr(path)
        }
        if let error = result.error {
            if let ownNote, !ownNote.isEmpty {
                return "\(error) [ownership: \(ownNote)]"
            }
            return error
        }
        // Verify it is really gone.
        errno = 0
        if getxattr(path, key, nil, 0, 0, 0) >= 0 {
            return "marker is still present"
        }
        if errno != ENOATTR {
            return "verification failed: \(String(cString: strerror(errno)))"
        }
        return nil
    }

    static func bypassAll() -> (ok: Bool, message: String) {
        let targets = scan().filter(\.hasValidationXattr)
        guard !targets.isEmpty else {
            return (true, "No sideloaded app currently carries the free-profile validation marker.")
        }
        var cleared = 0
        var failed: [String] = []
        for app in targets {
            if let error = removeValidationXattr(at: app.id) {
                failed.append("\(app.name): \(error)")
            } else {
                cleared += 1
            }
        }
        if failed.isEmpty {
            return (true, "Cleared the validation marker from \(cleared) app(s). Opening a blocked app again should skip the 3-app limit.")
        }
        if cleared == 0 {
            return (false, "No apps were changed. " + failed.joined(separator: "; "))
        }
        return (false, "Cleared \(cleared) app(s). Failed: " + failed.joined(separator: "; "))
    }
}

@MainActor
final class AppLimitStore: ObservableObject {
    @Published private(set) var apps: [InstalledAppEntry] = []
    @Published private(set) var scanned = false
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false

    var markedCount: Int { apps.filter(\.hasValidationXattr).count }

    func refresh() {
        guard !isBusy else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let scannedApps = AppLimitOps.scan()
            DispatchQueue.main.async { [weak self] in
                self?.apps = scannedApps
                self?.scanned = true
            }
        }
    }

    func bypassAll() {
        guard !isBusy else { return }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = AppLimitOps.bypassAll()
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
