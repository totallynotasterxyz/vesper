import Foundation
import SwiftUI
import Darwin

// MARK: - Shared backup helper

/// Keeps an untouched copy of a system file inside the app container before a
/// tweak edits it, and can put it back byte-for-byte later. A `.missing`
/// marker records files that did not exist before Vesper created them.
enum TweakBackup {
    static func directory(_ folder: String) -> URL {
        FileTools.backupFolder(for: folder)
    }

    static func backupURL(folder: String, target: String) -> URL {
        let name = target.replacingOccurrences(of: "/", with: "_") + ".orig"
        return directory(folder).appendingPathComponent(name)
    }

    static func missingMarker(folder: String, target: String) -> URL {
        let name = target.replacingOccurrences(of: "/", with: "_") + ".missing"
        return directory(folder).appendingPathComponent(name)
    }

    static func hasBackup(folder: String, target: String) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: backupURL(folder: folder, target: target).path)
            || fm.fileExists(atPath: missingMarker(folder: folder, target: target).path)
    }

    static func ensureOriginal(folder: String, target: String) -> String? {
        let fm = FileManager.default
        if hasBackup(folder: folder, target: target) { return nil }
        guard FileTools.ensureDirectory(directory(folder)) == nil else {
            return "Could not create backup folder for \(folder)."
        }
        if fm.fileExists(atPath: target) {
            guard let data = FileTools.readData(target) else {
                return "Could not read \(target) to back it up."
            }
            if let error = FileTools.overwriteInPlace(path: backupURL(folder: folder, target: target).path,
                                                      data: data, createIfMissing: true, mode: 0o600) {
                return "Could not back up \(target): \(error)"
            }
        } else {
            let marker = missingMarker(folder: folder, target: target)
            if let error = FileTools.overwriteInPlace(path: marker.path,
                                                      data: Data("missing".utf8),
                                                      createIfMissing: true, mode: 0o600) {
                return "Could not record that \(target) was originally missing: \(error)"
            }
            guard FileManager.default.fileExists(atPath: marker.path) else {
                return "Could not verify the missing-file marker for \(target)."
            }
        }
        return nil
    }

    static func restore(folder: String, target: String) -> (ok: Bool, message: String) {
        let fm = FileManager.default
        if fm.fileExists(atPath: missingMarker(folder: folder, target: target).path) {
            if fm.fileExists(atPath: target) {
                if let error = FileTools.removeItem(atPath: target) {
                    return (false, "Could not remove created file: \(error)")
                }
            }
            return (true, "Removed the file Vesper created (it did not exist originally).")
        }
        let url = backupURL(folder: folder, target: target)
        guard let data = FileTools.readData(url.path) else {
            return (false, "No backup exists yet for \(target).")
        }
        if let error = FileTools.overwriteInPlace(path: target, data: data,
                                                  createIfMissing: true, mode: 0o644) {
            return (false, "Restore failed: \(error)")
        }
        guard FileTools.readData(target) == data else {
            return (false, "Restore read-back did not verify.")
        }
        return (true, "Restored original bytes for \((target as NSString).lastPathComponent).")
    }
}

// MARK: - Notifications / cfprefsd

enum VesperNotify {
    @_silgen_name("notify_post")
    private static func rawNotifyPost(_ name: UnsafePointer<CChar>) -> UInt32

    static func post(_ name: String) {
        _ = name.withCString { rawNotifyPost($0) }
    }

    /// Best-effort cfprefsd flush by signalling matching processes. In a
    /// sandboxed app only same-user processes can be signalled; failures are
    /// ignored and the UI still tells the user to reboot or respring.
    static func flushCfprefsd() {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return }
        let count = size / MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return }
        let actual = size / MemoryLayout<kinfo_proc>.stride
        var killed = 0
        for i in 0..<actual {
            let pid = procs[i].kp_proc.p_pid
            guard pid > 0 else { continue }
            var cName = procs[i].kp_proc.p_comm
            let name = withUnsafePointer(to: &cName) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "cfprefsd" {
                if kill(pid, SIGKILL) == 0 { killed += 1 }
            }
        }
        if killed > 0 { usleep(180_000) }
    }
}

// MARK: - Plist helpers

enum PlistEdit {
    static func read(_ path: String) -> (dict: NSMutableDictionary, format: PropertyListSerialization.PropertyListFormat, data: Data?, exists: Bool)? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else {
            return (NSMutableDictionary(), .binary, nil, false)
        }
        guard let data = FileTools.readData(path) else { return nil }
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let object = try? PropertyListSerialization.propertyList(
            from: data, options: [.mutableContainersAndLeaves], format: &format
        ), let dict = object as? NSMutableDictionary else { return nil }
        return (dict, format, data, true)
    }

    static func serialize(_ dict: NSDictionary, format: PropertyListSerialization.PropertyListFormat) -> Data? {
        try? PropertyListSerialization.data(fromPropertyList: dict, format: format, options: 0)
    }

    static func writeVerified(path: String, dict: NSDictionary,
                              format: PropertyListSerialization.PropertyListFormat,
                              createIfMissing: Bool = true,
                              postWrite: ((NSMutableDictionary) -> Bool)? = nil) -> (ok: Bool, message: String) {
        guard let data = serialize(dict, format: format) else {
            return (false, "Could not serialize the property list.")
        }
        let original = FileTools.readData(path)
        func rollback() {
            if let original {
                _ = FileTools.overwriteInPlace(path: path, data: original,
                                               createIfMissing: true, mode: 0o644)
            } else if FileManager.default.fileExists(atPath: path) {
                _ = FileTools.removeItem(atPath: path)
            }
        }
        if let error = FileTools.overwriteInPlace(path: path, data: data,
                                                  createIfMissing: createIfMissing, mode: 0o644) {
            rollback()
            return (false, "Write failed: \(error)")
        }
        guard let checkData = FileTools.readData(path),
              let parsed = try? PropertyListSerialization.propertyList(
                from: checkData, options: [.mutableContainersAndLeaves], format: nil
              ),
              let check = parsed as? NSMutableDictionary,
              checkData == data else {
            rollback()
            return (false, "Read-back did not verify; original restored.")
        }
        if let postWrite, !postWrite(check) {
            rollback()
            return (false, "Post-write verification failed; original restored.")
        }
        return (true, "written")
    }
}

// MARK: - Supervision

enum SupervisionOps {
    static let path = "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.configurationprofiles/Library/ConfigurationProfiles/CloudConfigurationDetails.plist"
    static let organization = "Vesper"
    static let folder = "Supervision"

    struct State {
        var exists = false
        var supervised = false
        var organization = ""
        var backup = false
        var error: String?
    }

    static func read() -> (dict: NSMutableDictionary, format: PropertyListSerialization.PropertyListFormat)? {
        guard let read = PlistEdit.read(path) else { return nil }
        return (read.dict, read.format)
    }

    static func state() -> State {
        var st = State()
        st.backup = TweakBackup.hasBackup(folder: folder, target: path)
        guard vesper_has_sandbox_access() else { return st }
        guard FileManager.default.fileExists(atPath: path) else {
            st.exists = false
            return st
        }
        st.exists = true
        guard let loaded = read() else {
            st.error = "CloudConfigurationDetails.plist could not be parsed."
            return st
        }
        let dict = loaded.dict
        st.supervised = (dict["IsSupervised"] as? Bool) == true
        st.organization = dict["OrganizationName"] as? String ?? ""
        return st
    }

    static func activate() -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else {
            return (false, "Prepare access first.")
        }
        guard let loaded = read() else {
            return (false, "Could not read CloudConfigurationDetails.plist.")
        }
        let dict = loaded.dict
        let format = loaded.format
        let supervised = (dict["IsSupervised"] as? Bool) == true
        let org = dict["OrganizationName"] as? String ?? ""
        if supervised && org != organization {
            return (false, "This device is already supervised by \"\(org.isEmpty ? "another organization" : org)\"; left unchanged.")
        }
        if supervised && org == organization {
            return (true, "Supervision by Vesper is already active.")
        }
        if let error = TweakBackup.ensureOriginal(folder: folder, target: path) {
            return (false, error)
        }
        dict["IsSupervised"] = true
        dict["OrganizationName"] = organization
        let result = PlistEdit.writeVerified(path: path, dict: dict, format: format) { check in
            (check["IsSupervised"] as? Bool) == true
                && (check["OrganizationName"] as? String) == organization
        }
        guard result.ok else { return (false, result.message) }
        return (true, "Supervision activated (organization: \(organization)). Reopen Settings to see it.")
    }

    static func deactivate() -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else {
            return (false, "Prepare access first.")
        }
        guard FileManager.default.fileExists(atPath: path) else {
            return (false, "CloudConfigurationDetails.plist does not exist; nothing to deactivate.")
        }
        guard TweakBackup.hasBackup(folder: folder, target: path) else {
            return (false, "No Vesper supervision backup exists; refusing to remove someone else's supervision.")
        }
        guard let current = read() else {
            return (false, "CloudConfigurationDetails.plist could not be parsed; nothing was changed.")
        }
        // Only revert the two keys Vesper writes; newer unrelated cloud
        // configuration keys stay untouched. Use the full backup for that.
        let backupURL = TweakBackup.backupURL(folder: folder, target: path)
        let originalDict: NSDictionary?
        if let data = FileTools.readData(backupURL.path),
           let object = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil
           ) as? NSDictionary {
            originalDict = object
        } else {
            originalDict = nil
        }
        for key in ["IsSupervised", "OrganizationName"] {
            if let value = originalDict?[key] {
                current.dict[key] = value
            } else {
                current.dict.removeObject(forKey: key)
            }
        }
        let result = PlistEdit.writeVerified(path: path, dict: current.dict, format: current.format) { check in
            let wantSupervised = (originalDict?["IsSupervised"] as? Bool) ?? false
            let currentSupervised = (check["IsSupervised"] as? Bool) ?? false
            let wantOrg = originalDict?["OrganizationName"] as? String
            return currentSupervised == wantSupervised
                && (check["OrganizationName"] as? String) == wantOrg
        }
        guard result.ok else { return (false, result.message) }
        VesperNotify.flushCfprefsd()
        return (true, "Supervision deactivated (other cloud configuration keys kept). Reopen Settings to see it.")
    }

    static func restoreBackup() -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else {
            return (false, "Prepare access first.")
        }
        return TweakBackup.restore(folder: folder, target: path)
    }
}

// MARK: - Watch pairing override

enum WatchPairingOps {
    static let plistPath = "/var/mobile/Library/Preferences/com.apple.NanoRegistry.plist"
    static let daemonPlistPath = "/var/mobile/Library/Preferences/com.apple.nanoregistryd.plist"
    static let assetName = "NanoRegistryPairingCompatibilityIndex.plist"
    static let keys = [
        "maxPairingCompatibilityVersion",
        "minPairingCompatibilityVersion",
        "minPairingCompatibilityVersionWithChipID",
        "minQuickSwitchCompatibilityVersion"
    ]
    static let folder = "WatchPairing"
    static let notifyName = "com.apple.nanoregistry.pairingcompatibilityversion"

    struct Values: Equatable {
        var max = 99
        var min = 23
        var chip = 10
        var quick = 6
    }

    struct State {
        var values = Values()
        var hasOverride = false
        var backup = false
        var error: String?
    }

    static func readCurrent() -> Values {
        var vals = Values()
        guard vesper_has_sandbox_access(),
              let read = PlistEdit.read(plistPath),
              read.exists else { return vals }
        let dict = read.dict
        if let v = dict[keys[0]] as? Int { vals.max = v }
        if let v = dict[keys[1]] as? Int { vals.min = v }
        if let v = dict[keys[2]] as? Int { vals.chip = v }
        if let v = dict[keys[3]] as? Int { vals.quick = v }
        return vals
    }

    /// Resolve the compatibility index next to nanoregistryd's latestAssetURL.
    static func compatibilityIndexPath() -> String? {
        guard let dRead = PlistEdit.read(daemonPlistPath), dRead.exists,
              let urlString = dRead.dict["latestAssetURL"] as? String, !urlString.isEmpty else {
            return nil
        }
        var assetPath = urlString
        if let url = URL(string: urlString), url.isFileURL { assetPath = url.path }
        return assetPath.hasSuffix("/") ? assetPath + assetName : assetPath + "/" + assetName
    }

    static func state() -> State {
        var st = State()
        st.backup = TweakBackup.hasBackup(folder: folder, target: plistPath)
        if !st.backup, let compat = compatibilityIndexPath() {
            st.backup = TweakBackup.hasBackup(folder: folder, target: compat)
        }
        guard vesper_has_sandbox_access() else { return st }
        guard let read = PlistEdit.read(plistPath), read.exists else { return st }
        let dict = read.dict
        st.values = readCurrent()
        st.hasOverride = keys.allSatisfy { dict[$0] != nil }
        return st
    }

    private static func writePairingPlist(_ path: String, dict: NSDictionary) -> (ok: Bool, message: String) {
        guard let data = PlistEdit.serialize(dict, format: .binary) else {
            return (false, "Could not serialize the property list.")
        }
        let original = FileTools.readData(path)
        if let error = FileTools.overwriteInPlace(path: path, data: data, createIfMissing: true, mode: 0o644) {
            if let original { _ = FileTools.overwriteInPlace(path: path, data: original) }
            return (false, "Write failed: \(error)")
        }
        guard FileTools.readData(path) == data else {
            if let original { _ = FileTools.overwriteInPlace(path: path, data: original) }
            return (false, "Read-back did not verify; original restored.")
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        VesperNotify.post(notifyName)
        VesperNotify.flushCfprefsd()
        return (true, "written")
    }

    static func apply(_ values: Values) -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        guard values.min <= values.max, values.chip <= values.max, values.quick <= values.max else {
            return (false, "Minimum values must not exceed the maximum.")
        }
        if let error = TweakBackup.ensureOriginal(folder: folder, target: plistPath) {
            return (false, error)
        }
        let dict: NSMutableDictionary
        if let read = PlistEdit.read(plistPath), read.exists {
            dict = read.dict
        } else if FileManager.default.fileExists(atPath: plistPath) {
            return (false, "com.apple.NanoRegistry.plist could not be parsed; nothing changed.")
        } else {
            dict = NSMutableDictionary()
        }
        dict[keys[0]] = NSNumber(value: values.max)
        dict[keys[1]] = NSNumber(value: values.min)
        dict[keys[2]] = NSNumber(value: values.chip)
        dict[keys[3]] = NSNumber(value: values.quick)
        let result = writePairingPlist(plistPath, dict: dict)
        guard result.ok else { return (false, result.message) }
        return (true, "Pairing override written (\(values.max)/\(values.min)/\(values.chip)/\(values.quick)). Respring before pairing.")
    }

    static func clear() -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        // Remove only the four override keys from the current plist instead
        // of restoring the whole first-run snapshot, which would discard
        // unrelated registry data written since.
        guard let read = PlistEdit.read(plistPath), read.exists else {
            return (false, "No pairing override plist exists.")
        }
        var removed = 0
        for key in keys where read.dict[key] != nil {
            read.dict.removeObject(forKey: key)
            removed += 1
        }
        guard removed > 0 else { return (true, "There were no override keys to clear.") }
        let result = writePairingPlist(plistPath, dict: read.dict)
        guard result.ok else { return (false, result.message) }
        return (true, "Cleared \(removed) override key(s). Respring to apply.")
    }

    static func restoreBackup() -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        var restored: [String] = []
        var failures: [String] = []
        if TweakBackup.hasBackup(folder: folder, target: plistPath) {
            let result = TweakBackup.restore(folder: folder, target: plistPath)
            if result.ok { restored.append("NanoRegistry.plist") } else { failures.append(result.message) }
        }
        if let compat = compatibilityIndexPath(),
           TweakBackup.hasBackup(folder: folder, target: compat) {
            let result = TweakBackup.restore(folder: folder, target: compat)
            if result.ok { restored.append(assetName) } else { failures.append(result.message) }
        }
        if restored.isEmpty && failures.isEmpty {
            return (false, "No Watch Pairing backups exist yet.")
        }
        if !restored.isEmpty { VesperNotify.post(notifyName) }
        if failures.isEmpty {
            return (true, "Restored \(restored.joined(separator: " and ")). Respring to apply.")
        }
        return (false, "Restored \(restored.count) file(s); \(failures.prefix(2).joined(separator: "; "))")
    }

    static func seedCompatibilityIndex(maxValue: Int) -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        guard let compatPath = compatibilityIndexPath() else {
            return (false, "No latestAssetURL found in com.apple.nanoregistryd.plist.")
        }
        guard let read = PlistEdit.read(compatPath), read.exists,
              let iphone = read.dict["iPhone"] as? NSMutableDictionary else {
            return (false, "Compatibility index missing or unreadable at \(compatPath).")
        }
        if let error = TweakBackup.ensureOriginal(folder: folder, target: compatPath) {
            return (false, error)
        }
        var info = utsname()
        uname(&info)
        let machine = withUnsafePointer(to: &info.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) { String(cString: $0) }
        }
        iphone[machine] = NSNumber(value: maxValue)
        read.dict["iPhone"] = iphone
        let result = writePairingPlist(compatPath, dict: read.dict)
        guard result.ok else { return (false, result.message) }
        return (true, "Seeded \(machine) = \(maxValue) in the compatibility index. Respring to apply.")
    }
}

// MARK: - Call recording disclosure sounds

enum CallRecordingOps {
    static let targetDir = "/var/mobile/Library/CallServices/Greetings/default"
    static let names = ["StartDisclosureWithTone.m4a", "StopDisclosure.caf"]
    static let folder = "CallRecordingSound"

    /// A 0.25 s silent AAC-LC m4a generated locally (no third-party asset).
    private static let silentBase64 = "AAAAHGZ0eXBNNEEgAAACAE00QSBpc29taXNvMgAAAyptb292AAAAbG12aGQAAAAAAAAAAAAAAAAAAKxEAAArEQABAAABAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAACVXRyYWsAAABcdGtoZAAAAAMAAAAAAAAAAAAAAAEAAAAAAAArEQAAAAAAAAAAAAAAAQEAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAACRlZHRzAAAAHGVsc3QAAAAAAAAAAQAAKxEAAAQAAAEAAAAAAc1tZGlhAAAAIG1kaGQAAAAAAAAAAAAAAAAAAKxEAAAvEVXEAAAAAAAtaGRscgAAAAAAAAAAc291bgAAAAAAAAAAAAAAAFNvdW5kSGFuZGxlcgAAAAF4bWluZgAAABBzbWhkAAAAAAAAAAAAAAAkZGluZgAAABxkcmVmAAAAAAAAAAEAAAAMdXJsIAAAAAEAAAE8c3RibAAAAGpzdHNkAAAAAAAAAAEAAABabXA0YQAAAAAAAAABAAAAAAAAAAAAAQAQAAAAAKxEAAAAAAA2ZXNkcwAAAAADgICAJQABAASAgIAXQBUAAAAAAH0AAAAHNAWAgIAFEghW5QAGgICAAQIAAAAgc3R0cwAAAAAAAAACAAAACwAABAAAAAABAAADEQAAABxzdHNjAAAAAAAAAAEAAAABAAAADAAAAAEAAABEc3RzegAAAAAAAAAAAAAADAAAABMAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAABRzdGNvAAAAAAAAAAEAAANWAAAAGnNncGQBAAAAcm9sbAAAAAIAAAAB//8AAAAcc2JncAAAAAByb2xsAAAAAQAAAAwAAAABAAAAYXVkdGEAAABZbWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAbWRpcmFwcGwAAAAAAAAAAAAAAAAsaWxzdAAAACSpdG9vAAAAHGRhdGEAAAABAAAAAExhdmY2My4xLjEwMgAAAAhmcmVlAAAAR21kYXTcAExhdmM2My4xLjEwMgACMEAOARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAc="

    static var silentData: Data? {
        Data(base64Encoded: silentBase64)
    }

    static func state() -> (silenced: Bool, backup: Bool) {
        let fm = FileManager.default
        var backup = false
        for name in names {
            if TweakBackup.hasBackup(folder: folder, target: targetDir + "/" + name) {
                backup = true
            }
        }
        guard vesper_has_sandbox_access(), let payload = silentData else { return (false, backup) }
        var all = true
        for name in names {
            let target = targetDir + "/" + name
            guard fm.fileExists(atPath: target),
                  let current = FileTools.readData(target), current == payload else {
                all = false
                continue
            }
        }
        return (all, backup)
    }

    static func silence() -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        guard let payload = silentData else { return (false, "Silent payload missing.") }
        var changed = 0
        var failures: [String] = []
        for name in names {
            let target = targetDir + "/" + name
            if let error = TweakBackup.ensureOriginal(folder: folder, target: target) {
                failures.append(error)
                continue
            }
            let original = FileTools.readData(target)
            if let error = FileTools.overwriteInPlace(path: target, data: payload,
                                                      createIfMissing: true, mode: 0o644) {
                if let original { _ = FileTools.overwriteInPlace(path: target, data: original) }
                failures.append("\(name): \(error)")
                continue
            }
            if FileTools.readData(target) == payload {
                changed += 1
            } else {
                if let original { _ = FileTools.overwriteInPlace(path: target, data: original) }
                failures.append("\(name): read-back mismatch")
            }
        }
        if failures.isEmpty {
            return (true, "Silenced \(changed) call-recording disclosure sound(s). Respring or reboot to reload call services.")
        }
        return (false, "Silenced \(changed); failures: \(failures.prefix(2).joined(separator: "; "))")
    }

    static func restore() -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        var restored = 0
        var failures: [String] = []
        for name in names {
            let target = targetDir + "/" + name
            guard TweakBackup.hasBackup(folder: folder, target: target) else { continue }
            let result = TweakBackup.restore(folder: folder, target: target)
            if result.ok { restored += 1 } else { failures.append(result.message) }
        }
        if restored == 0 && failures.isEmpty {
            return (false, "No original disclosure sound backups exist yet.")
        }
        if failures.isEmpty {
            return (true, "Restored \(restored) original disclosure sound(s).")
        }
        return (false, "Restored \(restored); \(failures.prefix(2).joined(separator: "; "))")
    }
}

// MARK: - Lock Screen idle duration

enum LockScreenDurationOps {
    static let path = "/var/mobile/Library/Preferences/com.apple.springboard.plist"
    static let key = "SBMinimumLockscreenIdleTime"
    static let folder = "LockScreenDuration"

    static func current() -> Int64 {
        guard vesper_has_sandbox_access(),
              let read = PlistEdit.read(path), read.exists else { return 0 }
        return (read.dict[key] as? NSNumber)?.int64Value ?? 0
    }

    static func hasBackup() -> Bool {
        TweakBackup.hasBackup(folder: folder, target: path)
    }

    static func apply(seconds: Int64) -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        guard seconds >= 1 else { return (false, "Enter a duration of at least 1 second, or use Remove.") }
        if let error = TweakBackup.ensureOriginal(folder: folder, target: path) {
            return (false, error)
        }
        guard let read = PlistEdit.read(path) else {
            return (false, "com.apple.springboard.plist could not be parsed; nothing changed.")
        }
        read.dict[key] = NSNumber(value: seconds)
        let format: PropertyListSerialization.PropertyListFormat = read.exists ? read.format : .binary
        let result = PlistEdit.writeVerified(path: path, dict: read.dict, format: format) { check in
            (check[key] as? NSNumber)?.int64Value == seconds
        }
        guard result.ok else { return (false, result.message) }
        VesperNotify.flushCfprefsd()
        return (true, "Lock Screen floor set to \(seconds)s. Respring to apply.")
    }

    static func remove() -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        // Remove only Vesper's key; SpringBoard writes plenty of other keys
        // after the first backup was taken.
        guard let read = PlistEdit.read(path), read.exists else {
            return (false, "com.apple.springboard.plist does not exist; nothing to remove.")
        }
        guard read.dict[key] != nil else {
            return (true, "No lock screen floor was set.")
        }
        read.dict.removeObject(forKey: key)
        let result = PlistEdit.writeVerified(path: path, dict: read.dict, format: read.format) { check in
            check[key] == nil
        }
        guard result.ok else { return (false, result.message) }
        VesperNotify.flushCfprefsd()
        return (true, "Lock Screen floor removed. Respring to apply.")
    }

    static func restoreBackup() -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        let result = TweakBackup.restore(folder: folder, target: path)
        if result.ok { VesperNotify.flushCfprefsd() }
        return result
    }
}

// MARK: - Show hidden icons / Application State DB

enum HiddenIconsOps {
    static let globalPrefs = "/private/var/Managed Preferences/mobile/.GlobalPreferences.plist"
    static let key = "SBIconVisibility"
    static let folder = "HiddenIcons"
    static let stateDB = "/var/mobile/Library/FrontBoard/applicationState.db"
    static let stateDBSiblings = [stateDB, stateDB + "-wal", stateDB + "-shm"]

    static func state() -> (enabled: Bool, backup: Bool, dbBytes: Int64) {
        let fm = FileManager.default
        var backup = TweakBackup.hasBackup(folder: folder, target: globalPrefs)
        for path in stateDBSiblings {
            if TweakBackup.hasBackup(folder: folder, target: path) { backup = true }
        }
        var bytes: Int64 = 0
        for path in stateDBSiblings {
            if let attrs = try? fm.attributesOfItem(atPath: path),
               let size = attrs[.size] as? NSNumber {
                bytes += size.int64Value
            }
        }
        guard vesper_has_sandbox_access(),
              let read = PlistEdit.read(globalPrefs), read.exists else { return (false, backup, bytes) }
        return ((read.dict[key] as? Bool) == true, backup, bytes)
    }

    static func setEnabled(_ enabled: Bool) -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        if let error = TweakBackup.ensureOriginal(folder: folder, target: globalPrefs) {
            return (false, error)
        }
        guard let read = PlistEdit.read(globalPrefs) else {
            return (false, "GlobalPreferences.plist could not be parsed; nothing changed.")
        }
        if enabled {
            read.dict[key] = true
        } else {
            read.dict.removeObject(forKey: key)
        }
        let format: PropertyListSerialization.PropertyListFormat = read.exists ? read.format : .binary
        let result = PlistEdit.writeVerified(path: globalPrefs, dict: read.dict, format: format) { check in
            enabled ? ((check[key] as? Bool) == true) : (check[key] == nil)
        }
        guard result.ok else { return (false, result.message) }
        VesperNotify.flushCfprefsd()
        return (true, enabled
            ? "SBIconVisibility enabled. If hidden icons still do not appear, rebuild the Application State DB and reboot."
            : "SBIconVisibility removed. Rebuild the Application State DB and reboot if SpringBoard cached the old state.")
    }

    static func rebuildApplicationStateDB() -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        var failures: [String] = []
        for path in stateDBSiblings {
            let fm = FileManager.default
            guard fm.fileExists(atPath: path) else { continue }
            if let error = TweakBackup.ensureOriginal(folder: folder, target: path) {
                failures.append(error)
                continue
            }
            let original = FileTools.readData(path)
            if let error = FileTools.overwriteInPlace(path: path, data: Data()) {
                if let original { _ = FileTools.overwriteInPlace(path: path, data: original) }
                failures.append("\((path as NSString).lastPathComponent): \(error)")
                continue
            }
            if let after = FileTools.readData(path), !after.isEmpty {
                if let original { _ = FileTools.overwriteInPlace(path: path, data: original) }
                failures.append("\((path as NSString).lastPathComponent): not truncated")
            }
        }
        if failures.isEmpty {
            return (true, "Application State DB cleared. Reboot the device now; do not rely on respring, and expect some widget configuration to reset.")
        }
        return (false, "Rebuild had errors: \(failures.prefix(2).joined(separator: "; "))")
    }

    static func restoreBackup() -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        var restored = 0
        var failures: [String] = []
        for path in [globalPrefs] + stateDBSiblings {
            guard TweakBackup.hasBackup(folder: folder, target: path) else { continue }
            let result = TweakBackup.restore(folder: folder, target: path)
            if result.ok { restored += 1 } else { failures.append(result.message) }
        }
        if restored == 0 && failures.isEmpty {
            return (false, "No Hidden Icons backups exist yet.")
        }
        if failures.isEmpty {
            VesperNotify.flushCfprefsd()
            return (true, "Restored \(restored) hidden-icons file(s). Reboot to apply.")
        }
        return (false, "Restored \(restored); \(failures.prefix(2).joined(separator: "; "))")
    }
}

// MARK: - Store

struct SystemTweaksStatus {
    var supervision = SupervisionOps.State()
    var watch = WatchPairingOps.State()
    var callSilenced = false
    var callBackup = false
    var lockSeconds: Int64 = 0
    var lockBackup = false
    var hiddenIcons = false
    var hiddenBackup = false
    var hiddenDBBytes: Int64 = 0
}

@MainActor
final class SystemTweaksStore: ObservableObject {
    @Published private(set) var status = SystemTweaksStatus()
    @Published var watchMax = 99
    @Published var watchMin = 23
    @Published var watchChip = 10
    @Published var watchQuick = 6
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false
    private var watchFieldsLoaded = false

    /// Refresh state from disk. `reloadWatch` reloads the four stepper fields
    /// from disk (after apply/clear/restore); other refreshes keep whatever
    /// the user has typed.
    func refresh(reloadWatch: Bool = false) {
        var st = SystemTweaksStatus()
        st.supervision = SupervisionOps.state()
        st.watch = WatchPairingOps.state()
        st.watch.values = WatchPairingOps.readCurrent()
        if vesper_has_sandbox_access() && (reloadWatch || !watchFieldsLoaded) {
            watchMax = st.watch.values.max
            watchMin = st.watch.values.min
            watchChip = st.watch.values.chip
            watchQuick = st.watch.values.quick
            watchFieldsLoaded = true
        }
        let call = CallRecordingOps.state()
        st.callSilenced = call.silenced
        st.callBackup = call.backup
        st.lockSeconds = LockScreenDurationOps.current()
        st.lockBackup = LockScreenDurationOps.hasBackup()
        let hidden = HiddenIconsOps.state()
        st.hiddenIcons = hidden.enabled
        st.hiddenBackup = hidden.backup
        st.hiddenDBBytes = hidden.dbBytes
        status = st
    }

    func run(clearBanner: Bool = true, reloadWatch: Bool = false,
             _ work: @escaping () -> (ok: Bool, message: String)) {
        guard !isBusy else { return }
        isBusy = true
        if clearBanner { banner = nil }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = work()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.banner = result.message
                self.bannerIsError = !result.ok
                self.refresh(reloadWatch: reloadWatch)
            }
        }
    }

    func activateSupervision() { run { SupervisionOps.activate() } }
    func deactivateSupervision() { run { SupervisionOps.deactivate() } }
    func restoreSupervisionBackup() { run { SupervisionOps.restoreBackup() } }

    func applyWatchOverride() {
        let vals = WatchPairingOps.Values(max: watchMax, min: watchMin, chip: watchChip, quick: watchQuick)
        run(reloadWatch: true) { WatchPairingOps.apply(vals) }
    }
    func clearWatchOverride() { run(reloadWatch: true) { WatchPairingOps.clear() } }
    func restoreWatchBackup() { run(reloadWatch: true) { WatchPairingOps.restoreBackup() } }
    func seedWatchIndex() {
        let maxV = watchMax
        run { WatchPairingOps.seedCompatibilityIndex(maxValue: maxV) }
    }

    func silenceCallRecording() { run { CallRecordingOps.silence() } }
    func restoreCallRecording() { run { CallRecordingOps.restore() } }

    func applyLockDuration(seconds: Int64) { run { LockScreenDurationOps.apply(seconds: seconds) } }
    func removeLockDuration() { run { LockScreenDurationOps.remove() } }
    func restoreLockBackup() { run { LockScreenDurationOps.restoreBackup() } }

    func setHiddenIcons(_ enabled: Bool) { run { HiddenIconsOps.setEnabled(enabled) } }
    func rebuildHiddenIconsDB() { run { HiddenIconsOps.rebuildApplicationStateDB() } }
    func restoreHiddenIcons() { run { HiddenIconsOps.restoreBackup() } }
}

// MARK: - Views

struct SystemTweaksView: View {
    private enum PendingAction: String, Identifiable {
        case deactivateSupervision, restoreSupervision, clearWatch, restoreWatch
        case restoreCall, removeLock, restoreLock, restoreHidden

        var id: String { rawValue }

        var title: String {
            switch self {
            case .deactivateSupervision: return "Deactivate supervision?"
            case .restoreSupervision: return "Restore CloudConfigurationDetails backup?"
            case .clearWatch: return "Clear Watch pairing override?"
            case .restoreWatch: return "Restore Watch pairing backups?"
            case .restoreCall: return "Restore call recording sounds?"
            case .removeLock: return "Remove Lock Screen duration?"
            case .restoreLock: return "Restore SpringBoard plist backup?"
            case .restoreHidden: return "Restore hidden icons backups?"
            }
        }

        var message: String {
            switch self {
            case .deactivateSupervision:
                return "Reverts IsSupervised and OrganizationName in CloudConfigurationDetails.plist to their backed-up state. Other keys are kept."
            case .restoreSupervision:
                return "Overwrites CloudConfigurationDetails.plist with the full original backup, including any cloud configuration keys changed since."
            case .clearWatch:
                return "Removes the four pairing compatibility keys from com.apple.NanoRegistry.plist. Other registry keys are kept."
            case .restoreWatch:
                return "Restores NanoRegistry.plist and/or the compatibility index from Vesper's backups, replacing their current contents."
            case .restoreCall:
                return "Writes the backed-up disclosure sounds back over the current files."
            case .removeLock:
                return "Removes SBMinimumLockscreenIdleTime from com.apple.springboard.plist. Other SpringBoard keys are kept."
            case .restoreLock:
                return "Overwrites com.apple.springboard.plist with the full original backup, discarding any SpringBoard preferences saved since then."
            case .restoreHidden:
                return "Restores the backed-up GlobalPreferences and Application State DB files, replacing their current contents."
            }
        }

        var confirmTitle: String {
            switch self {
            case .deactivateSupervision: return "Deactivate"
            case .clearWatch: return "Clear"
            case .removeLock: return "Remove"
            default: return "Restore"
            }
        }
    }

    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var store: SystemTweaksStore
    @State private var lockText = "30"
    @State private var showRebuildConfirm = false
    @State private var pendingAction: PendingAction?

    private func locked(_ value: String) -> String {
        access.isReady ? value : "Locked"
    }

    private func perform(_ action: PendingAction) {
        switch action {
        case .deactivateSupervision: store.deactivateSupervision()
        case .restoreSupervision: store.restoreSupervisionBackup()
        case .clearWatch: store.clearWatchOverride()
        case .restoreWatch: store.restoreWatchBackup()
        case .restoreCall: store.restoreCallRecording()
        case .removeLock: store.removeLockDuration()
        case .restoreLock: store.restoreLockBackup()
        case .restoreHidden: store.restoreHiddenIcons()
        }
    }

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("System Tweaks")
                        .font(.system(size: 28, weight: .semibold, design: .serif))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "File-based tweaks ported from lara-f2's Cyanide port that only edit plist and media files under /var. No kernel memory writes are used, so they are safe under MIE.")

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first. These system paths are hidden from the sandbox until Terminus opens it.")
                    }
                    ModBanner(message: store.banner, isError: store.bannerIsError)

                    supervisionPanel
                    watchPanel
                    callRecordingPanel
                    lockDurationPanel
                    hiddenIconsPanel
                }
                .alert(pendingAction?.title ?? "", isPresented: Binding(
                    get: { pendingAction != nil },
                    set: { if !$0 { pendingAction = nil } }
                )) {
                    Button("Cancel", role: .cancel) { pendingAction = nil }
                    Button(pendingAction?.confirmTitle ?? "Continue", role: .destructive) {
                        if let action = pendingAction { perform(action) }
                        pendingAction = nil
                    }
                } message: {
                    Text(pendingAction?.message ?? "")
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("System Tweaks")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear {
            store.refresh()
        }
        .onChange(of: access.isReady) { _, _ in
            store.refresh()
        }
        .alert("Rebuild Application State DB?", isPresented: $showRebuildConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Rebuild", role: .destructive) {
                store.rebuildHiddenIconsDB()
            }
        } message: {
            Text("Truncates SpringBoard's applicationState.db and its -wal/-shm siblings after backing them up. Reboot afterward; respring can leave a black screen and widget configuration may reset.")
        }
    }

    private var canEdit: Bool { access.isReady && !store.isBusy }

    private var supervisionPanel: some View {
        let s = store.status.supervision
        return tweakCard(icon: "building.2", title: "Supervision",
                         subtitle: "Marks this device as supervised by Vesper in CloudConfigurationDetails.plist. Refuses to overwrite supervision from a real organization.") {
            VStack(spacing: 9) {
                KeyRow(label: "STATE", value: locked(s.error ?? (s.supervised
                        ? (s.organization == SupervisionOps.organization ? "Supervised by Vesper" : "Supervised by \(s.organization.isEmpty ? "other" : s.organization)")
                        : (s.exists ? "Not supervised" : "Plist missing"))),
                       tint: s.supervised && s.organization == SupervisionOps.organization ? VColor.signal : VColor.muted)
                KeyRow(label: "BACKUP", value: s.backup ? "Saved" : "None yet",
                       tint: s.backup ? VColor.signal : VColor.muted)
                HStack(spacing: 8) {
                    ActionButton(title: "Activate", icon: "checkmark.shield.fill", tint: VColor.copper,
                                 fullWidth: true, enabled: canEdit && !(s.supervised && s.organization == SupervisionOps.organization)) {
                        store.activateSupervision()
                    }
                    ActionButton(title: "Deactivate", icon: "xmark.shield", tint: VColor.raised, filled: false,
                                 fullWidth: true, enabled: canEdit && s.supervised && s.organization == SupervisionOps.organization) {
                        pendingAction = .deactivateSupervision
                    }
                }
                Button {
                    pendingAction = .restoreSupervision
                } label: {
                    SecondaryLabel(icon: "arrow.uturn.backward", title: "Restore plist backup")
                }
                .buttonStyle(PressStyle())
                .frame(maxWidth: .infinity)
                .disabled(!canEdit || !s.backup)
                .opacity(!canEdit || !s.backup ? 0.38 : 1)
            }
        }
    }

    private var watchPanel: some View {
        let s = store.status.watch
        return tweakCard(icon: "applewatch", title: "Watch Pairing Override",
                         subtitle: "Widens the pairing protocol range in com.apple.NanoRegistry.plist (99/23/10/6) and posts the NanoRegistry compatibility notification.") {
            VStack(spacing: 9) {
                KeyRow(label: "OVERRIDE", value: locked(s.hasOverride ? "Present" : "Not set"),
                       tint: s.hasOverride ? VColor.copper : VColor.muted)
                KeyRow(label: "BACKUP", value: s.backup ? "Saved" : "None yet",
                       tint: s.backup ? VColor.signal : VColor.muted)
                stepperRow("Max pairing", value: $store.watchMax, range: 1...255)
                stepperRow("Min pairing", value: $store.watchMin, range: 0...255)
                stepperRow("Min chip ID", value: $store.watchChip, range: 0...255)
                stepperRow("Min quick switch", value: $store.watchQuick, range: 0...255)
                HStack(spacing: 8) {
                    ActionButton(title: "Apply override", icon: "checkmark.circle.fill", tint: VColor.copper,
                                 fullWidth: true, enabled: canEdit) {
                        store.applyWatchOverride()
                    }
                    ActionButton(title: "Clear", icon: "trash", tint: VColor.raised, filled: false,
                                 fullWidth: true, enabled: canEdit) {
                        pendingAction = .clearWatch
                    }
                }
                HStack(spacing: 8) {
                    Button {
                        store.seedWatchIndex()
                    } label: {
                        SecondaryLabel(icon: "list.bullet.rectangle", title: "Seed index")
                    }
                    .buttonStyle(PressStyle())
                    .disabled(!canEdit)
                    Button {
                        pendingAction = .restoreWatch
                    } label: {
                        SecondaryLabel(icon: "arrow.uturn.backward", title: "Restore")
                    }
                    .buttonStyle(PressStyle())
                    .disabled(!canEdit || !s.backup)
                }
            }
        }
    }

    private var callRecordingPanel: some View {
        tweakCard(icon: "phone.badge.waveform", title: "Call Recording Sound",
                  subtitle: "Replaces the two call-recording disclosure sounds with a short silent clip. Originals are backed up in Documents/ModBackups/CallRecordingSound.") {
            VStack(spacing: 9) {
                KeyRow(label: "STATE", value: locked(store.status.callSilenced ? "Silenced" : "Stock"),
                       tint: store.status.callSilenced ? VColor.copper : VColor.signal)
                KeyRow(label: "BACKUP", value: store.status.callBackup ? "Saved" : "None yet",
                       tint: store.status.callBackup ? VColor.signal : VColor.muted)
                HStack(spacing: 8) {
                    ActionButton(title: "Silence sounds", icon: "speaker.slash.fill", tint: VColor.copper,
                                 fullWidth: true, enabled: canEdit) {
                        store.silenceCallRecording()
                    }
                    ActionButton(title: "Restore", icon: "arrow.counterclockwise", tint: VColor.raised, filled: false,
                                 fullWidth: true, enabled: canEdit && store.status.callBackup) {
                        pendingAction = .restoreCall
                    }
                }
            }
        }
    }

    private var lockDurationPanel: some View {
        tweakCard(icon: "timer", title: "Lock Screen Duration",
                  subtitle: "Extends SpringBoard's own Lock Screen dim/sleep floor with SBMinimumLockscreenIdleTime in com.apple.springboard.plist. Separate from Auto-Lock; respring to apply.") {
            VStack(spacing: 9) {
                KeyRow(label: "CURRENT", value: locked(store.status.lockSeconds > 0 ? "\(store.status.lockSeconds)s" : "Stock"),
                       tint: store.status.lockSeconds > 0 ? VColor.copper : VColor.muted)
                TextField("Seconds", text: $lockText)
                    .keyboardType(.numberPad)
                    .font(.vsMono(15))
                    .foregroundStyle(VColor.text)
                    .padding(11)
                    .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(VColor.inset))
                    .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
                HStack(spacing: 8) {
                    ActionButton(title: "Apply duration", icon: "checkmark.circle.fill", tint: VColor.copper,
                                 fullWidth: true, enabled: canEdit) {
                        let seconds = Int64(lockText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                        store.applyLockDuration(seconds: seconds)
                    }
                    ActionButton(title: "Remove", icon: "trash", tint: VColor.raised, filled: false,
                                 fullWidth: true, enabled: canEdit) {
                        pendingAction = .removeLock
                    }
                }
                Button {
                    pendingAction = .restoreLock
                } label: {
                    SecondaryLabel(icon: "arrow.uturn.backward", title: "Restore plist backup")
                }
                .buttonStyle(PressStyle())
                .frame(maxWidth: .infinity)
                .disabled(!canEdit || !store.status.lockBackup)
                .opacity(!canEdit || !store.status.lockBackup ? 0.38 : 1)
            }
        }
    }

    private var hiddenIconsPanel: some View {
        tweakCard(icon: "app.badge", title: "Show Hidden Icons",
                  subtitle: "Writes SBIconVisibility to GlobalPreferences and can rebuild SpringBoard's Application State DB. Rebuild truncates applicationState.db and siblings after backing them up; reboot afterward.") {
            VStack(spacing: 9) {
                KeyRow(label: "PREFERENCE", value: locked(store.status.hiddenIcons ? "Enabled" : "Disabled"),
                       tint: store.status.hiddenIcons ? VColor.signal : VColor.muted)
                KeyRow(label: "APP STATE DB", value: store.status.hiddenDBBytes > 0 ? "\(store.status.hiddenDBBytes) bytes" : "Absent / empty")
                ActionButton(title: store.status.hiddenIcons ? "Remove preference" : "Enable preference",
                             icon: store.status.hiddenIcons ? "xmark.circle" : "app.badge.checkmark",
                             tint: VColor.copper,
                             enabled: canEdit) {
                    store.setHiddenIcons(!store.status.hiddenIcons)
                }
                HStack(spacing: 8) {
                    ActionButton(title: "Rebuild DB", icon: "hammer.fill", tint: VColor.danger,
                                 fullWidth: true, enabled: canEdit) {
                        showRebuildConfirm = true
                    }
                    ActionButton(title: "Restore", icon: "arrow.uturn.backward", tint: VColor.raised, filled: false,
                                 fullWidth: true, enabled: canEdit && store.status.hiddenBackup) {
                        pendingAction = .restoreHidden
                    }
                }
            }
        }
    }

    private func tweakCard<Content: View>(icon: String, title: String, subtitle: String,
                                          @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(VColor.raised)
                    Image(systemName: icon)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(VColor.copper)
                }
                .frame(width: 32, height: 32)
                Text(title)
                    .font(.system(size: 16, weight: .semibold, design: .serif))
                    .foregroundStyle(VColor.text)
            }
            ModHeaderText(text: subtitle)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(VColor.panel))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
    }

    private func stepperRow(_ title: String, value: Binding<Int>, range: ClosedRange<Int>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundStyle(VColor.text)
            Spacer(minLength: 8)
            Stepper(value: value, in: range) {
                Text("\(value.wrappedValue)")
                    .font(.vsMono(12, weight: .semibold))
                    .foregroundStyle(VColor.copper)
                    .frame(minWidth: 32, alignment: .trailing)
            }
            .labelsHidden()
            .accessibilityLabel(title)
            .accessibilityValue("\(value.wrappedValue)")
            .disabled(!canEdit)
            Text("\(value.wrappedValue)")
                .font(.vsMono(12, weight: .semibold))
                .foregroundStyle(VColor.copper)
                .frame(minWidth: 32, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(VColor.inset))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
    }
}
