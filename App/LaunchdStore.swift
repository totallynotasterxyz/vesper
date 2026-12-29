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
    private static let opLock = NSRecursiveLock()
    static let disabledPath = "/private/var/db/com.apple.xpc.launchd/disabled.plist"
    static let screenTimePrefsPath = "/private/var/mobile/Library/Preferences/com.apple.ScreenTimeAgent.plist"
    static let legacyScreenTimeBackupPath = screenTimePrefsPath + ".bak"

    static func screenTimeBackupURL() -> URL {
        FileTools.backupFolder(for: "ScreenTime").appendingPathComponent("com.apple.ScreenTimeAgent.plist")
    }

    static func otaBackupURL(for path: String) -> URL {
        FileTools.backupFolder(for: "OTA").appendingPathComponent((path as NSString).lastPathComponent)
    }

    static func serialized<T>(_ body: () -> T) -> T {
        opLock.lock()
        defer { opLock.unlock() }
        return body()
    }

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

    static func missingMarkerURL() -> URL {
        backupURL().deletingLastPathComponent().appendingPathComponent("disabled.plist.missing")
    }

    static func isDisabled(_ label: String, in dict: NSDictionary) -> Bool {
        FileTools.boolValue(dict[label]) == true
    }

    static func readDisabled() -> (ok: Bool, dict: NSMutableDictionary, data: Data?, exists: Bool) {
        serialized {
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
    }

    static func status() -> LaunchdStatus {
        serialized {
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
            st.screenTimeBackupExists = fm.fileExists(atPath: screenTimeBackupURL().path)
                || fm.fileExists(atPath: legacyScreenTimeBackupPath)
            st.backupExists = fm.fileExists(atPath: backupURL().path)
                || fm.fileExists(atPath: missingMarkerURL().path)
            return st
        }
    }

    /// Add or remove labels in launchd's disabled.plist with a verified
    /// first-time backup and byte-for-byte read-back.
    static func applyLabels(_ labels: [String], disabled: Bool) -> (ok: Bool, message: String) {
        serialized {
            let read = readDisabled()
            guard read.ok else {
                return (false, "disabled.plist could not be parsed; nothing was changed.")
            }
            guard read.exists, let originalData = read.data, !originalData.isEmpty else {
                return (false, "disabled.plist is missing or 0 bytes at \(disabledPath); refusing to edit.")
            }
            let dict = read.dict
            var changed = 0
            for label in labels {
                if disabled {
                    if !isDisabled(label, in: dict) {
                        dict[label] = true
                        changed += 1
                    }
                } else if isDisabled(label, in: dict) {
                    // Only remove entries that are actually disabled (<true/>),
                    // preserving explicit <false/> overrides.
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
                if let error = FileTools.overwriteInPlace(path: backupFile.path, data: originalData,
                                                          createIfMissing: true, mode: 0o600) {
                    try? fm.removeItem(atPath: backupFile.path)
                    return (false, "Could not back up disabled.plist: \(error)")
                }
                guard FileTools.readData(backupFile.path) == originalData else {
                    try? fm.removeItem(atPath: backupFile.path)
                    return (false, "disabled.plist backup did not verify; nothing was changed.")
                }
            }

            func rollback() -> Bool {
                FileTools.overwriteInPlace(path: disabledPath, data: originalData, createIfMissing: true, mode: 0o644) == nil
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
            PendingChange.post(subsystem: "Launchd", kind: .reboot)
            return (true, "Updated \(changed) launchd label(s). Reboot the device to apply.")
        }
    }

    /// Mark customer builds as queried so the update pane stops re-enabling
    /// checks after the update daemons are turned back on.
    static func applyOTACleanup() -> String? {
        serialized {
            let fm = FileManager.default
            struct PriorFile {
                let path: String
                let existed: Bool
                let data: Data?
            }
            var modified: [PriorFile] = []

            func rollbackAll() {
                for item in modified.reversed() {
                    if let data = item.data {
                        _ = FileTools.overwriteInPlace(path: item.path, data: data, createIfMissing: true, mode: 0o644)
                    } else if !item.existed {
                        _ = FileTools.removeItem(atPath: item.path)
                    }
                }
            }

            for path in otaPrefsPaths {
                let existed = fm.fileExists(atPath: path)
                let dict: NSMutableDictionary
                let originalData: Data?
                let format: PropertyListSerialization.PropertyListFormat
                if existed {
                    guard let parsed = FileTools.readMutablePlistWithFormat(path) else {
                        rollbackAll()
                        return "Could not read \(path); its OTA cleanup key was not set."
                    }
                    dict = parsed.dict
                    originalData = parsed.data
                    format = parsed.format
                } else {
                    dict = NSMutableDictionary()
                    originalData = nil
                    format = .xml
                }

                // First-time backup into Documents/ModBackups/OTA.
                let backupFile = otaBackupURL(for: path)
                if let originalData, !fm.fileExists(atPath: backupFile.path) {
                    if let dirErr = FileTools.ensureDirectory(backupFile.deletingLastPathComponent()) {
                        rollbackAll()
                        return "Could not create OTA backup folder: \(dirErr)"
                    }
                    if let err = FileTools.overwriteInPlace(path: backupFile.path, data: originalData,
                                                            createIfMissing: true, mode: 0o600) {
                        try? fm.removeItem(atPath: backupFile.path)
                        rollbackAll()
                        return "Could not back up \(path): \(err)"
                    }
                }

                dict["SUQueryCustomerBuilds"] = true
                let data: Data
                switch FileTools.serializePlist(dict, format: format) {
                case .success(let encoded):
                    data = encoded
                case .failure(let err):
                    rollbackAll()
                    return "Could not encode \(path): \(err)"
                }

                if let error = FileTools.overwriteInPlace(path: path, data: data,
                                                          createIfMissing: true, mode: 0o644) {
                    if let originalData {
                        _ = FileTools.overwriteInPlace(path: path, data: originalData, createIfMissing: true, mode: 0o644)
                    } else if !existed {
                        _ = FileTools.removeItem(atPath: path)
                    }
                    rollbackAll()
                    return "Could not write \(path): \(error)"
                }
                guard let check = FileTools.readMutablePlist(path),
                      FileTools.boolValue(check.dict["SUQueryCustomerBuilds"]) == true else {
                    if let originalData {
                        _ = FileTools.overwriteInPlace(path: path, data: originalData, createIfMissing: true, mode: 0o644)
                    } else if !existed {
                        _ = FileTools.removeItem(atPath: path)
                    }
                    rollbackAll()
                    return "Read-back did not verify \(path)."
                }
                try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
                modified.append(PriorFile(path: path, existed: existed, data: originalData))
            }
            VesperNotify.flushCfprefsd()
            VesperNotify.post(otaNotifyName)
            return nil
        }
    }

    static func setOTA(disabled: Bool) -> (ok: Bool, message: String) {
        serialized {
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
    }

    static func setScreenTime(disabled: Bool) -> (ok: Bool, message: String) {
        serialized {
            let fm = FileManager.default
            let containerBackup = screenTimeBackupURL()

            if disabled {
                var createdBackupThisRun = false
                if fm.fileExists(atPath: screenTimePrefsPath) &&
                    !fm.fileExists(atPath: containerBackup.path) &&
                    !fm.fileExists(atPath: legacyScreenTimeBackupPath) {
                    guard let prefs = FileTools.readData(screenTimePrefsPath), !prefs.isEmpty,
                          (try? PropertyListSerialization.propertyList(from: prefs, options: [], format: nil)) is NSDictionary else {
                        return (false, "ScreenTimeAgent.plist is empty or unreadable; nothing was changed.")
                    }
                    if let dirErr = FileTools.ensureDirectory(containerBackup.deletingLastPathComponent()) {
                        return (false, "Could not create ScreenTime backup folder (\(dirErr)); nothing was changed.")
                    }
                    if let error = FileTools.overwriteInPlace(
                        path: containerBackup.path, data: prefs, createIfMissing: true, mode: 0o600
                    ) {
                        try? fm.removeItem(atPath: containerBackup.path)
                        return (false, "Could not back up ScreenTimeAgent.plist (\(error)); nothing was changed.")
                    }
                    guard FileTools.readData(containerBackup.path) == prefs else {
                        try? fm.removeItem(atPath: containerBackup.path)
                        return (false, "ScreenTimeAgent.plist backup did not verify; nothing was changed.")
                    }
                    createdBackupThisRun = true
                }
                // Disable only Screen Time daemons; never disable com.apple.homed or com.apple.familycircled.
                let labels = applyLabels(screenTimeLabels, disabled: true)
                guard labels.ok else {
                    if createdBackupThisRun { try? fm.removeItem(atPath: containerBackup.path) }
                    return labels
                }
                var removedNote = ""
                if fm.fileExists(atPath: screenTimePrefsPath) {
                    if let error = FileTools.removeItem(atPath: screenTimePrefsPath) {
                        removedNote = " The daemons are disabled, but ScreenTimeAgent.plist could not be removed: \(error)."
                    } else {
                        removedNote = " ScreenTimeAgent.plist removed (backup saved in ModBackups/ScreenTime)."
                    }
                }
                VesperNotify.flushCfprefsd()
                return (true, "Screen Time disabled." + removedNote + " " + labels.message)
            } else {
                let backupPath: String?
                if fm.fileExists(atPath: containerBackup.path) {
                    backupPath = containerBackup.path
                } else if fm.fileExists(atPath: legacyScreenTimeBackupPath) {
                    backupPath = legacyScreenTimeBackupPath
                } else {
                    backupPath = nil
                }

                let labels = applyLabels(screenTimeLabels + screenTimeOptionalLabels, disabled: false)
                guard labels.ok else { return labels }

                var restoredNote = ""
                if let backupPath {
                    guard let prefs = FileTools.readData(backupPath), !prefs.isEmpty,
                          (try? PropertyListSerialization.propertyList(from: prefs, options: [], format: nil)) is NSDictionary else {
                        return (false, "The ScreenTimeAgent.plist backup is empty or invalid; daemons enabled, plist left untouched.")
                    }
                    if let error = FileTools.overwriteInPlace(path: screenTimePrefsPath, data: prefs,
                                                              createIfMissing: true, mode: 0o644) {
                        return (false, "Daemons enabled, but could not restore ScreenTimeAgent.plist: \(error)")
                    }
                    guard FileTools.readData(screenTimePrefsPath) == prefs else {
                        return (false, "Daemons enabled, but ScreenTimeAgent.plist restore did not verify.")
                    }
                    if backupPath == legacyScreenTimeBackupPath {
                        _ = FileTools.removeItem(atPath: legacyScreenTimeBackupPath)
                    }
                    restoredNote = " ScreenTimeAgent.plist restored from backup."
                }
                VesperNotify.flushCfprefsd()
                return (true, "Screen Time enabled." + restoredNote + " " + labels.message)
            }
        }
    }

    static func restoreDisabledBackup() -> (ok: Bool, message: String) {
        serialized {
            let fm = FileManager.default
            let backup = backupURL()
            let marker = missingMarkerURL()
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
                let existedBefore = fm.fileExists(atPath: disabledPath)
                let previous = existedBefore ? FileTools.readData(disabledPath) : nil
                if let error = FileTools.overwriteInPlace(path: disabledPath, data: data,
                                                          createIfMissing: true, mode: 0o644) {
                    if let previous {
                        let rb = FileTools.overwriteInPlace(path: disabledPath, data: previous, createIfMissing: true, mode: 0o644) == nil
                        return (false, "Restore failed: \(error).\(rb ? " Previous file restored." : " Rollback also failed.")")
                    }
                    return (false, "Restore failed: \(error)")
                }
                guard FileTools.readData(disabledPath) == data else {
                    if let previous {
                        _ = FileTools.overwriteInPlace(path: disabledPath, data: previous, createIfMissing: true, mode: 0o644)
                    } else if !existedBefore {
                        _ = FileTools.removeItem(atPath: disabledPath)
                    }
                    return (false, "Restore read-back did not verify; previous file put back.")
                }
                _ = FileTools.removeItem(atPath: marker.path)
                VesperNotify.flushCfprefsd()
                PendingChange.post(subsystem: "Launchd", kind: .reboot)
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
                PendingChange.post(subsystem: "Launchd", kind: .reboot)
                return (true, "Removed disabled.plist because it did not exist before Vesper created it.")
            }
            return (false, "There is no disabled.plist backup yet.")
        }
    }
}

@MainActor
final class LaunchdStore: ObservableObject {
    @Published private(set) var status = LaunchdStatus()
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false

    private var refreshGeneration = 0

    func refresh() {
        refreshGeneration += 1
        let gen = refreshGeneration
        DispatchQueue.global(qos: .userInitiated).async {
            let next = LaunchdOps.status()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isBusy, self.refreshGeneration == gen else { return }
                self.status = next
            }
        }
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
        refreshGeneration += 1
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = work()
            let nextStatus = LaunchdOps.status()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.banner = result.message
                self.bannerIsError = !result.ok
                self.status = nextStatus
                UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
            }
        }
    }
}
