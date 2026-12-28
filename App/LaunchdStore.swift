import Foundation
import UIKit

struct LaunchdStatus: Equatable, Sendable {
    var checked = false
    var disabledPlistExists = false
    var otaDisabled = false
    var screenTimeDisabled = false
    var screenTimePrefsExists = false
    var screenTimeBackupExists = false
    var backupExists = false
    var error: String?
}

enum LaunchdOps {
    static let disabledPath = "/private/var/db/com.apple.xpc.launchd/disabled.plist"
    static let screenTimePrefsPath = "/private/var/mobile/Library/Preferences/com.apple.ScreenTimeAgent.plist"
    static let screenTimeBackupPath = screenTimePrefsPath + ".bak"

    static let otaLabels = [
        "com.apple.mobile.softwareupdated",
        "com.apple.OTATaskingAgent",
        "com.apple.softwareupdateservicesd",
        "com.apple.mobile.NRDUpdated"
    ]

    static let screenTimeLabels = [
        "com.apple.ScreenTimeAgent",
        "com.apple.UsageTrackingAgent"
    ]

    /// Optional labels lara's Screen Time enable path also removes so a
    /// previously disabled family/Home daemon does not stay stuck off.
    static let screenTimeOptionalLabels = [
        "com.apple.homed",
        "com.apple.familycircled"
    ]

    static let otaPrefsPaths = [
        "/var/mobile/Library/Preferences/com.apple.softwareupdateservicesd.plist",
        "/var/mobile/Library/Preferences/com.apple.MobileSoftwareUpdate.plist"
    ]
    static let otaNotifyName = "SUPreferencesChangedNotification"

    static func backupURL() -> URL {
        FileTools.backupFolder(for: "Launchd").appendingPathComponent("disabled.plist")
    }

    static func isDisabled(_ label: String, in dict: NSDictionary) -> Bool {
        (dict[label] as? NSNumber)?.boolValue == true
    }

    static func readDisabled() -> (ok: Bool, dict: NSMutableDictionary, data: Data?, exists: Bool) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: disabledPath) else {
            return (true, NSMutableDictionary(), nil, false)
        }
        guard let data = FileTools.readData(disabledPath), !data.isEmpty else {
            return (false, NSMutableDictionary(), nil, true)
        }
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let object = try? PropertyListSerialization.propertyList(
            from: data, options: [.mutableContainersAndLeaves], format: &format
        ), let dict = object as? NSMutableDictionary else {
            return (false, NSMutableDictionary(), data, true)
        }
        return (true, dict, data, true)
    }

    static func status() -> LaunchdStatus {
        var st = LaunchdStatus()
        st.checked = true
        let result = readDisabled()
        st.disabledPlistExists = result.exists
        if !result.ok {
            st.error = "disabled.plist could not be parsed; it will not be edited."
        }
        st.otaDisabled = otaLabels.allSatisfy { isDisabled($0, in: result.dict) }
        st.screenTimeDisabled = screenTimeLabels.allSatisfy { isDisabled($0, in: result.dict) }
        let fm = FileManager.default
        st.screenTimePrefsExists = fm.fileExists(atPath: screenTimePrefsPath)
        st.screenTimeBackupExists = fm.fileExists(atPath: screenTimeBackupPath)
        st.backupExists = fm.fileExists(atPath: backupURL().path)
        return st
    }

    /// Add or remove labels in launchd's disabled.plist with a verified
    /// first-time backup and byte-for-byte read-back.
    static func applyLabels(_ labels: [String], disabled: Bool) -> (ok: Bool, message: String) {
        let read = readDisabled()
        guard read.ok else {
            return (false, "disabled.plist could not be parsed; nothing was changed.")
        }
        // Never create launchd's disabled.plist from scratch: it is a
        // root-owned system file and a new mobile-owned copy in that directory
        // is not equivalent. It exists on every booted device.
        guard read.exists else {
            return (false, "disabled.plist does not exist at \(disabledPath). Boot the device once, then retry.")
        }
        guard !(read.data?.isEmpty ?? false) else {
            return (false, "disabled.plist is 0 bytes; refusing to overwrite it.")
        }
        let dict = read.dict
        var changed = 0
        for label in labels {
            if disabled {
                if !isDisabled(label, in: dict) {
                    dict[label] = true
                    changed += 1
                }
            } else if dict[label] != nil {
                dict.removeObject(forKey: label)
                changed += 1
            }
        }
        if changed == 0 {
            return (true, disabled
                ? "Those daemons were already disabled."
                : "Those daemons were already enabled.")
        }

        let newData: Data
        switch FileTools.serializeBinaryPlist(dict) {
        case .success(let data):
            newData = data
        case .failure(let error):
            return (false, error)
        }

        let backupFile = backupURL()
        if let error = FileTools.ensureDirectory(backupFile.deletingLastPathComponent()) {
            return (false, "Could not create the backup folder: \(error)")
        }
        let fm = FileManager.default
        if !fm.fileExists(atPath: backupFile.path) {
            if let original = read.data {
                if let error = FileTools.overwriteInPlace(path: backupFile.path, data: original,
                                                          createIfMissing: true, mode: 0o600) {
                    return (false, "Could not back up disabled.plist: \(error)")
                }
                guard FileTools.readData(backupFile.path) == original else {
                    return (false, "disabled.plist backup did not verify; nothing was changed.")
                }
            } else {
                let marker = backupFile.deletingLastPathComponent().appendingPathComponent("disabled.plist.missing")
                let markerData = Data("created by Vesper".utf8)
                if let error = FileTools.overwriteInPlace(path: marker.path, data: markerData,
                                                          createIfMissing: true, mode: 0o600) {
                    return (false, "Could not record the missing-file state (\(error)); nothing was changed.")
                }
                guard FileTools.readData(marker.path) == markerData else {
                    return (false, "Could not verify the missing-file record; nothing was changed.")
                }
            }
        }

        func rollback() -> Bool {
            if let original = read.data {
                return FileTools.overwriteInPlace(path: disabledPath, data: original) == nil
            }
            _ = FileTools.removeItem(atPath: disabledPath)
            return !fm.fileExists(atPath: disabledPath)
        }

        if let error = FileTools.overwriteInPlace(path: disabledPath, data: newData,
                                                  createIfMissing: true, mode: 0o644) {
            let restored = rollback()
            return (false, "Write failed: \(error).\(restored ? " Original restored." : " Restore disabled.plist from the backup.")")
        }
        guard FileTools.readData(disabledPath) == newData else {
            let restored = rollback()
            return (false, "Read-back did not verify.\(restored ? " Original restored." : " Restore disabled.plist from the backup.")")
        }
        VesperNotify.flushCfprefsd()
        return (true, "Updated \(changed) launchd label(s). Reboot the device to apply.")
    }

    /// lara's OTA cleanup: mark customer builds as queried so the update pane
    /// stops re-enabling checks after the update daemons are turned back on.
    static func applyOTACleanup() -> String? {
        let fm = FileManager.default
        for path in otaPrefsPaths {
            var dict = NSMutableDictionary()
            if fm.fileExists(atPath: path) {
                guard let parsed = FileTools.readMutablePlist(path) else {
                    return "Could not read \(path); its OTA cleanup key was not set."
                }
                dict = parsed.dict
            }
            dict["SUQueryCustomerBuilds"] = true
            guard PropertyListSerialization.propertyList(dict, isValidFor: .xml),
                  let data = try? PropertyListSerialization.data(
                    fromPropertyList: dict, format: .xml, options: 0
                  ) else {
                return "Could not encode \(path)."
            }
            if let error = FileTools.overwriteInPlace(path: path, data: data,
                                                      createIfMissing: true, mode: 0o644) {
                return "Could not write \(path): \(error)"
            }
            guard let check = FileTools.readMutablePlist(path),
                  (check.dict["SUQueryCustomerBuilds"] as? NSNumber)?.boolValue == true else {
                return "Read-back did not verify \(path)."
            }
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        }
        VesperNotify.flushCfprefsd()
        VesperNotify.post(otaNotifyName)
        return nil
    }

    static func setOTA(disabled: Bool) -> (ok: Bool, message: String) {
        let result = applyLabels(otaLabels, disabled: disabled)
        guard result.ok else { return result }
        let prefix = disabled ? "OTA update daemons disabled." : "OTA update daemons enabled."
        var note = ""
        if !disabled {
            if let cleanupError = applyOTACleanup() {
                note = " OTA cleanup warning: \(cleanupError)"
            } else {
                note = " SUQueryCustomerBuilds set in both update preference plists."
            }
        }
        let body = result.message.contains("already") ? result.message : prefix + " " + result.message
        return (true, body + note)
    }

    static func setScreenTime(disabled: Bool) -> (ok: Bool, message: String) {
        let fm = FileManager.default

        if disabled {
            if fm.fileExists(atPath: screenTimePrefsPath) && !fm.fileExists(atPath: screenTimeBackupPath) {
                guard let prefs = FileTools.readData(screenTimePrefsPath), !prefs.isEmpty,
                      (try? PropertyListSerialization.propertyList(from: prefs, options: [], format: nil)) is NSDictionary else {
                    return (false, "ScreenTimeAgent.plist is empty or unreadable; nothing was changed.")
                }
                if let error = FileTools.overwriteInPlace(
                    path: screenTimeBackupPath, data: prefs, createIfMissing: true, mode: 0o600
                ) {
                    return (false, "Could not back up ScreenTimeAgent.plist (\(error)); nothing was changed.")
                }
                guard FileTools.readData(screenTimeBackupPath) == prefs else {
                    return (false, "ScreenTimeAgent.plist backup did not verify; nothing was changed.")
                }
            }
            let labels = applyLabels(screenTimeLabels + screenTimeOptionalLabels, disabled: true)
            guard labels.ok else { return labels }
            var removedNote = ""
            if fm.fileExists(atPath: screenTimePrefsPath) {
                if let error = FileTools.removeItem(atPath: screenTimePrefsPath) {
                    removedNote = " The daemons are disabled, but ScreenTimeAgent.plist could not be removed: \(error)."
                } else {
                    removedNote = " ScreenTimeAgent.plist removed (backup kept at .bak)."
                }
            }
            VesperNotify.flushCfprefsd()
            return (true, "Screen Time disabled." + removedNote + " " + labels.message)
        } else {
            var restoredNote = ""
            if fm.fileExists(atPath: screenTimeBackupPath) {
                guard let prefs = FileTools.readData(screenTimeBackupPath), !prefs.isEmpty,
                      (try? PropertyListSerialization.propertyList(from: prefs, options: [], format: nil)) is NSDictionary else {
                    return (false, "The ScreenTimeAgent.plist backup is empty or invalid; nothing was changed.")
                }
                if let error = FileTools.overwriteInPlace(path: screenTimePrefsPath, data: prefs,
                                                          createIfMissing: true, mode: 0o644) {
                    return (false, "Could not restore ScreenTimeAgent.plist: \(error)")
                }
                guard FileTools.readData(screenTimePrefsPath) == prefs else {
                    return (false, "ScreenTimeAgent.plist restore did not verify. Backup kept at .bak.")
                }
                try? fm.removeItem(atPath: screenTimeBackupPath)
                restoredNote = " ScreenTimeAgent.plist restored from .bak."
            }
            let labels = applyLabels(screenTimeLabels + screenTimeOptionalLabels, disabled: false)
            guard labels.ok else {
                return (false, restoredNote + " " + labels.message)
            }
            VesperNotify.flushCfprefsd()
            return (true, "Screen Time enabled." + restoredNote + " " + labels.message)
        }
    }

    static func restoreDisabledBackup() -> (ok: Bool, message: String) {
        let fm = FileManager.default
        let backup = backupURL()
        let marker = backup.deletingLastPathComponent().appendingPathComponent("disabled.plist.missing")
        var backupData: Data?
        if fm.fileExists(atPath: backup.path) {
            if let data = FileTools.readData(backup.path), !data.isEmpty,
               (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) is NSDictionary {
                backupData = data
            } else {
                return (false, "The disabled.plist backup is empty or not a valid plist; nothing was changed.")
            }
        }
        if let data = backupData {
            let previous = fm.fileExists(atPath: disabledPath) ? FileTools.readData(disabledPath) : nil
            if let error = FileTools.overwriteInPlace(path: disabledPath, data: data,
                                                      createIfMissing: true, mode: 0o644) {
                return (false, "Restore failed: \(error)")
            }
            guard FileTools.readData(disabledPath) == data else {
                if let previous {
                    _ = FileTools.overwriteInPlace(path: disabledPath, data: previous)
                } else {
                    _ = FileTools.removeItem(atPath: disabledPath)
                }
                return (false, "Restore read-back did not verify; previous file put back.")
            }
            _ = FileTools.removeItem(atPath: marker.path)
            VesperNotify.flushCfprefsd()
            return (true, "Restored the original disabled.plist. Reboot to apply.")
        }
        if fm.fileExists(atPath: marker.path) {
            if fm.fileExists(atPath: disabledPath) {
                if let error = FileTools.removeItem(atPath: disabledPath) {
                    return (false, "Could not remove the created disabled.plist: \(error)")
                }
                if fm.fileExists(atPath: disabledPath) {
                    return (false, "Could not remove the created disabled.plist: it still exists.")
                }
            }
            _ = FileTools.removeItem(atPath: marker.path)
            return (true, "Removed disabled.plist because it did not exist before Vesper created it.")
        }
        return (false, "There is no disabled.plist backup yet.")
    }
}

@MainActor
final class LaunchdStore: ObservableObject {
    @Published private(set) var status = LaunchdStatus()
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false

    func refresh() {
        status = LaunchdOps.status()
    }

    func setOTA(_ disabled: Bool) {
        run { LaunchdOps.setOTA(disabled: disabled) }
    }

    func setScreenTime(_ disabled: Bool) {
        run { LaunchdOps.setScreenTime(disabled: disabled) }
    }

    func restoreDisabledBackup() {
        run { LaunchdOps.restoreDisabledBackup() }
    }

    private func run(_ work: @escaping () -> (ok: Bool, message: String)) {
        guard !isBusy else { return }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = work()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.banner = result.message
                self.bannerIsError = !result.ok
                self.status = LaunchdOps.status()
                UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
            }
        }
    }
}
