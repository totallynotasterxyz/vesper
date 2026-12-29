import Darwin
import Foundation
import SwiftUI
import UIKit

struct BlacklistEntry: Identifiable, Sendable {
    let id: String
    let name: String
    let path: String
    var exists: Bool = false
    var byteCount: Int = 0
    var entryCount: Int = 0
    var preview: String = ""
    var readError: String?
}

struct BlacklistBackup: Identifiable, Sendable {
    let url: URL
    let fileCount: Int

    var id: String { url.path }
    var name: String { url.lastPathComponent }
    var fileLabel: String { "\(fileCount) \(fileCount == 1 ? "file" : "files")" }
}

enum BlacklistFiles {
    static let legacyDirectory = "/private/var/db/MobileIdentityData"
    static let allowedDirectories: [String] = [
        "/private/var/db/MobileIdentityData",
        "/private/var/mobile/Library/MobileIdentityData",
        "/private/var/root/Library/MobileIdentityData"
    ]

    static let all: [BlacklistEntry] = [
        BlacklistEntry(id: "rejections",
                       name: "Rejections.plist",
                       path: "/private/var/db/MobileIdentityData/Rejections.plist"),
        BlacklistEntry(id: "banned-apps",
                       name: "AuthListBannedUpps.plist",
                       path: "/private/var/db/MobileIdentityData/AuthListBannedUpps.plist"),
        BlacklistEntry(id: "banned-hashes",
                       name: "AuthListBannedCdHashes.plist",
                       path: "/private/var/db/MobileIdentityData/AuthListBannedCdHashes.plist")
    ]

    private static let maxPlistBytes: Int64 = 8 * 1024 * 1024

    static func isSafeBlacklistName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", name != "manifest.plist",
              name.lowercased().hasSuffix(".plist"), !name.hasPrefix(".") else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        return name.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    static func isAllowedPath(_ path: String) -> Bool {
        let clean = (path as NSString).standardizingPath
        guard clean == path, !clean.contains("/../") else { return false }
        let parent = (clean as NSString).deletingLastPathComponent
        let name = (clean as NSString).lastPathComponent
        guard allowedDirectories.contains(parent), isSafeBlacklistName(name) else { return false }
        return true
    }

    static func isBlacklistLikeName(_ name: String) -> Bool {
        let lower = name.lowercased()
        guard lower.hasSuffix(".plist"), isSafeBlacklistName(name) else { return false }
        // Never clear trust/override/definition lists that are not ban lists.
        let excluded = ["useroverridden", "usertrusted", "authlistready", "documentchecker", "docchecker"]
        if excluded.contains(where: { lower.contains($0) }) { return false }
        let stems = ["ban", "reject", "blacklist"]
        return stems.contains { lower.contains($0) }
    }

    static func safeRegularFile(_ path: String, maxBytes: Int64) -> String? {
        let clean = (path as NSString).standardizingPath
        guard clean == path, clean.hasPrefix("/private/var/") else { return "path is not canonical" }
        var st = stat()
        guard lstat(path, &st) == 0 else { return "cannot stat file" }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return "not a regular file" }
        guard st.st_nlink <= 8 else { return "unexpected link count" }
        guard st.st_size > 0, st.st_size <= maxBytes else { return "unexpected size" }
        guard let resolved = path.withCString({ realpath($0, nil) }) else { return "cannot resolve path" }
        defer { free(resolved) }
        let real = String(cString: resolved)
        guard real == clean else { return "resolves through a symlink" }
        return nil
    }

    /// Known files plus bounded discovery of other ban/rejection plists in
    /// the MobileIdentityData directories. Symlinks and non-plists are ignored.
    static func discover() -> [BlacklistEntry] {
        var out = all
        var seen = Set(out.map(\.path))
        let fm = FileManager.default
        for dir in allowedDirectories {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in names.sorted() {
                guard isBlacklistLikeName(name) else { continue }
                let path = (dir as NSString).appendingPathComponent(name)
                guard !seen.contains(path), safeRegularFile(path, maxBytes: maxPlistBytes) == nil else { continue }
                let id = "discovered-\((path as NSString).deletingLastPathComponent.replacingOccurrences(of: "/", with: "-"))-\(name)"
                out.append(BlacklistEntry(id: id, name: name, path: path))
                seen.insert(path)
            }
        }
        return out
    }
}

@MainActor
final class BlacklistStore: ObservableObject {
    @Published private(set) var entries: [BlacklistEntry] = BlacklistFiles.all
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false
    @Published private(set) var backups: [BlacklistBackup] = []

    private var refreshGeneration = 0
    private nonisolated static let opLock = NSRecursiveLock()
    private nonisolated static let maxPlistBytes: Int64 = 8 * 1024 * 1024

    var existingCount: Int { entries.filter(\.exists).count }

    var totalEntries: Int {
        entries.filter(\.exists).reduce(0) { $0 + $1.entryCount }
    }

    var hasExistingFiles: Bool { existingCount > 0 }

    // MARK: - Read

    func refresh() {
        refreshGeneration += 1
        let gen = refreshGeneration
        DispatchQueue.global(qos: .userInitiated).async {
            let nextEntries = BlacklistStore.readEntries()
            let nextBackups = BlacklistStore.listBackups()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isBusy, self.refreshGeneration == gen else { return }
                self.entries = nextEntries
                self.backups = nextBackups
            }
        }
    }

    nonisolated static func readEntries() -> [BlacklistEntry] {
        opLock.lock()
        defer { opLock.unlock() }
        return BlacklistFiles.discover().map { def in
            var entry = def
            var st = stat()
            guard lstat(def.path, &st) == 0 else { return entry }
            entry.exists = true
            if let unsafe = BlacklistFiles.safeRegularFile(def.path, maxBytes: maxPlistBytes) {
                entry.readError = unsafe
                return entry
            }
            do {
                let data = try FileTools.readFile(def.path)
                entry.byteCount = data.count
                if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
                    if let dict = plist as? NSDictionary {
                        entry.entryCount = dict.count
                    } else if let array = plist as? NSArray {
                        entry.entryCount = array.count
                    } else {
                        entry.entryCount = 1
                    }
                    if let xml = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0),
                       let text = String(data: xml, encoding: .utf8) {
                        entry.preview = String(text.prefix(12_000))
                    }
                } else if let text = String(data: data.prefix(4096), encoding: .utf8) {
                    entry.preview = text
                } else {
                    entry.preview = "<binary · \(data.count) bytes>"
                }
            } catch {
                entry.readError = error.localizedDescription
            }
            return entry
        }
    }

    // MARK: - Clear

    func clearBlacklist() {
        guard !isBusy else { return }
        refreshGeneration += 1
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = BlacklistStore.performClear()
            DispatchQueue.main.async { [weak self] in
                self?.apply(result)
            }
        }
    }

    private nonisolated static func existingMode(_ path: String, fallback: mode_t = 0o644) -> mode_t {
        var st = stat()
        guard lstat(path, &st) == 0 else { return fallback }
        let perms = st.st_mode & 0o777
        return perms == 0 ? fallback : perms
    }

    nonisolated static func performClear() -> (ok: Bool, message: String) {
        opLock.lock()
        defer { opLock.unlock() }
        let fm = FileManager.default
        let existing = BlacklistFiles.discover().filter {
            fm.fileExists(atPath: $0.path) && BlacklistFiles.isAllowedPath($0.path)
        }
        guard !existing.isEmpty else {
            return (false, "No blacklist files were found in the MobileIdentityData directories.")
        }

        let stamp = backupStamp()
        guard let backupDir = makeBackupDirectory(stamp: stamp) else {
            return (false, "Could not create a backup folder in Documents/BlacklistBackups; nothing was touched.")
        }
        let backupName = backupDir.lastPathComponent

        struct StagedClear {
            let def: BlacklistEntry
            let original: Data
            let empty: Data
            let isArray: Bool
            let mode: mode_t
        }

        var staged: [StagedClear] = []
        var failed: [String] = []
        var manifestEntries: [[String: String]] = []
        var usedNames = Set<String>()

        // Phase 1: validate, back up, verify, and persist manifest before any live write.
        for def in existing {
            if let unsafe = BlacklistFiles.safeRegularFile(def.path, maxBytes: maxPlistBytes) {
                failed.append("\(def.name) (\(unsafe))")
                continue
            }
            let original: Data
            do {
                original = try FileTools.readFile(def.path)
            } catch {
                failed.append("\(def.name) (read: \(error.localizedDescription))")
                continue
            }
            var format = PropertyListSerialization.PropertyListFormat.xml
            guard let originalPlist = try? PropertyListSerialization.propertyList(from: original, options: [], format: &format),
                  (originalPlist is NSDictionary) || (originalPlist is NSArray) else {
                failed.append("\(def.name) (not a valid ban-list plist; left untouched)")
                continue
            }
            let preservedFormat: PropertyListSerialization.PropertyListFormat =
                (format == .binary || format == .xml) ? format : .xml
            guard let empty = emptyPlistData(like: originalPlist, format: preservedFormat) else {
                failed.append("\(def.name) (could not build empty plist)")
                continue
            }

            var backupFileName = def.name
            var suffix = 2
            while usedNames.contains(backupFileName) {
                backupFileName = "\(suffix)-\(def.name)"
                suffix += 1
            }
            usedNames.insert(backupFileName)
            let destination = backupDir.appendingPathComponent(backupFileName)
            do {
                try original.write(to: destination, options: .atomic)
            } catch {
                failed.append("\(def.name) (backup: \(error.localizedDescription))")
                continue
            }
            guard (try? FileTools.readRegularNoFollow(destination.path, maxBytes: maxPlistBytes)) == original else {
                failed.append("\(def.name) (backup did not verify)")
                continue
            }
            manifestEntries.append(["path": def.path, "file": backupFileName])
            staged.append(StagedClear(def: def, original: original, empty: empty,
                                      isArray: originalPlist is NSArray,
                                      mode: existingMode(def.path)))
        }

        guard !staged.isEmpty else {
            try? fm.removeItem(at: backupDir)
            return (false, "Nothing was cleared. " + failed.joined(separator: "; "))
        }

        if let manifestError = writeManifest(in: backupDir, entries: manifestEntries) {
            try? fm.removeItem(at: backupDir)
            return (false, "Could not write a verifiable backup manifest (\(manifestError)); nothing was changed.")
        }

        // Phase 2: overwrite live targets only after all backups and manifest are durable.
        var cleared: [String] = []
        for item in staged {
            if let error = overwriteInPlace(path: item.def.path, data: item.empty, mode: item.mode) {
                let restored = overwriteInPlace(path: item.def.path, data: item.original, mode: item.mode) == nil
                failed.append("\(item.def.name) (\(error)\(restored ? "; original restored" : "; RESTORE FROM BACKUP \(backupName)"))")
                continue
            }
            if verifyEmptyPlist(atPath: item.def.path, expectArray: item.isArray) {
                cleared.append(item.def.name)
            } else {
                let restored = overwriteInPlace(path: item.def.path, data: item.original, mode: item.mode) == nil
                failed.append("\(item.def.name) (read-back did not verify\(restored ? "; original restored" : "; RESTORE FROM BACKUP \(backupName)"))")
            }
        }

        if cleared.isEmpty {
            return (false, "Nothing was cleared. " + failed.joined(separator: "; ")
                + " Nothing was changed; backup copies are in Documents/BlacklistBackups/\(backupName).")
        }

        var message = "Cleared \(cleared.count) of \(existing.count) blacklist file(s). Backup: Documents/BlacklistBackups/\(backupName)."
        if !failed.isEmpty {
            message += " Failed: " + failed.joined(separator: "; ")
        } else {
            message += " If a blocked app still refuses to open, relaunch it or reboot."
        }
        return (failed.isEmpty, message)
    }

    // MARK: - Restore

    func restore(from backup: URL) {
        guard !isBusy else { return }
        refreshGeneration += 1
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = BlacklistStore.performRestore(from: backup)
            DispatchQueue.main.async { [weak self] in
                self?.apply(result)
            }
        }
    }

    private nonisolated static func resolveReal(_ path: String) -> String? {
        guard let raw = path.withCString({ realpath($0, nil) }) else { return nil }
        defer { free(raw) }
        return String(cString: raw)
    }

    nonisolated static func performRestore(from backup: URL) -> (ok: Bool, message: String) {
        opLock.lock()
        defer { opLock.unlock() }
        let fm = FileManager.default
        guard let resolvedRoot = resolveReal(backupsRoot().path),
              let resolvedBackup = resolveReal(backup.path),
              resolvedBackup.hasPrefix(resolvedRoot + "/") else {
            return (false, "Backup folder is outside Documents/BlacklistBackups.")
        }
        var dirStat = stat()
        guard lstat(resolvedBackup, &dirStat) == 0, (dirStat.st_mode & S_IFMT) == S_IFDIR else {
            return (false, "Backup folder is not a valid directory.")
        }

        var plan: [(path: String, name: String, file: String)] = []
        let resolvedBackupURL = URL(fileURLWithPath: resolvedBackup, isDirectory: true)
        if let manifestPlan = readManifest(in: resolvedBackupURL) {
            plan = manifestPlan
        } else {
            for def in BlacklistFiles.all {
                let source = resolvedBackupURL.appendingPathComponent(def.name)
                if fm.fileExists(atPath: source.path) {
                    plan.append((def.path, def.name, def.name))
                }
            }
        }

        struct RestoreEntry {
            let path: String
            let name: String
            let data: Data
            let mode: mode_t
            let existedBefore: Bool
            let previousData: Data?
        }

        var validated: [RestoreEntry] = []
        var failed: [String] = []
        for item in plan {
            guard BlacklistFiles.isAllowedPath(item.path),
                  BlacklistFiles.isSafeBlacklistName(item.file) else {
                failed.append("\(item.name) (unsafe path in backup)")
                continue
            }
            let source = resolvedBackupURL.appendingPathComponent(item.file)
            guard let resolvedSource = resolveReal(source.path),
                  resolvedSource.hasPrefix(resolvedBackup + "/") else {
                failed.append("\(item.name) (backup source resolves outside backup folder)")
                continue
            }
            do {
                let data = try FileTools.readRegularNoFollow(resolvedSource, maxBytes: maxPlistBytes)
                guard !data.isEmpty,
                      let parsed = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                      (parsed is NSDictionary) || (parsed is NSArray) else {
                    failed.append("\(item.name) (backup is not a valid ban-list plist)")
                    continue
                }
                var dstStat = stat()
                let existed = lstat(item.path, &dstStat) == 0
                if existed {
                    if let unsafe = BlacklistFiles.safeRegularFile(item.path, maxBytes: maxPlistBytes) {
                        failed.append("\(item.name) (live target rejected: \(unsafe))")
                        continue
                    }
                }
                let previous = existed ? FileTools.readData(item.path) : nil
                let mode = existed ? existingMode(item.path) : 0o644
                validated.append(RestoreEntry(path: item.path, name: item.name, data: data,
                                              mode: mode, existedBefore: existed, previousData: previous))
            } catch {
                failed.append("\(item.name) (\(error.localizedDescription))")
            }
        }

        guard !validated.isEmpty else {
            return (false, failed.isEmpty
                ? "That backup has no matching files."
                : "Restore failed: " + failed.joined(separator: "; "))
        }

        var restored: [RestoreEntry] = []
        for entry in validated {
            if let error = overwriteInPlace(path: entry.path, data: entry.data,
                                            createIfMissing: true, mode: entry.mode) {
                if let prev = entry.previousData {
                    _ = overwriteInPlace(path: entry.path, data: prev, createIfMissing: true, mode: entry.mode)
                } else if !entry.existedBefore {
                    _ = FileTools.removeItem(atPath: entry.path)
                }
                failed.append("\(entry.name) (\(error))")
                continue
            }
            if (try? FileTools.readRegularNoFollow(entry.path, maxBytes: maxPlistBytes)) == entry.data {
                restored.append(entry)
            } else {
                if let prev = entry.previousData {
                    _ = overwriteInPlace(path: entry.path, data: prev, createIfMissing: true, mode: entry.mode)
                } else if !entry.existedBefore {
                    _ = FileTools.removeItem(atPath: entry.path)
                }
                failed.append("\(entry.name) (read-back did not verify)")
            }
        }

        if restored.isEmpty {
            return (false, "Restore failed: " + failed.joined(separator: "; "))
        }
        var message = "Restored \(restored.count) file(s) from \(backup.lastPathComponent)."
        if !failed.isEmpty {
            message += " Failed: " + failed.joined(separator: "; ")
        }
        return (failed.isEmpty, message)
    }

    // MARK: - Delete backups

    func deleteAllBackups() {
        guard !isBusy else { return }
        refreshGeneration += 1
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = BlacklistStore.performDeleteAllBackups()
            DispatchQueue.main.async { [weak self] in
                self?.apply(result)
            }
        }
    }

    nonisolated static func performDeleteAllBackups() -> (ok: Bool, message: String) {
        opLock.lock()
        defer { opLock.unlock() }
        let fm = FileManager.default
        let existing = listBackups()
        guard !existing.isEmpty else {
            return (false, "There are no backups to delete.")
        }
        var removed = 0
        var failed: [String] = []
        for backup in existing {
            do {
                try fm.removeItem(at: backup.url)
                removed += 1
            } catch {
                failed.append("\(backup.name) (\(error.localizedDescription))")
            }
        }
        if removed == 0 {
            return (false, "No backups were deleted. " + failed.joined(separator: "; "))
        }
        var message = "Deleted \(removed) backup folder(s)."
        if !failed.isEmpty {
            message += " Failed: " + failed.joined(separator: "; ")
        }
        return (failed.isEmpty, message)
    }

    // MARK: - Backups

    nonisolated static func backupsRoot() -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Documents", isDirectory: true)
        return documents.appendingPathComponent("BlacklistBackups", isDirectory: true)
    }

    nonisolated static func makeBackupDirectory(stamp: String) -> URL? {
        let fm = FileManager.default
        let root = backupsRoot()
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        for attempt in 1...99 {
            let name = attempt == 1 ? stamp : "\(stamp)-\(attempt)"
            let candidate = root.appendingPathComponent(name, isDirectory: true)
            do {
                try fm.createDirectory(at: candidate, withIntermediateDirectories: false)
                return candidate
            } catch let err as NSError where err.domain == NSCocoaErrorDomain && err.code == NSFileWriteFileExistsError {
                continue
            } catch let err as NSError where err.domain == NSPOSIXErrorDomain && err.code == Int(EEXIST) {
                continue
            } catch {
                return nil
            }
        }
        return nil
    }

    nonisolated static func listBackups() -> [BlacklistBackup] {
        opLock.lock()
        defer { opLock.unlock() }
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: backupsRoot(),
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return items
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map { url in
                let files = ((try? fm.contentsOfDirectory(atPath: url.path)) ?? []).filter { name in
                    guard name != "manifest.plist", !name.hasPrefix("."),
                          name.lowercased().hasSuffix(".plist") else { return false }
                    var st = stat()
                    let full = url.appendingPathComponent(name).path
                    return lstat(full, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
                }
                return BlacklistBackup(url: url, fileCount: files.count)
            }
            .sorted { $0.name > $1.name }
    }

    private nonisolated static func writeManifest(in dir: URL, entries: [[String: String]]) -> String? {
        let dict: [String: Any] = ["format": 1, "createdAt": Date(), "entries": entries]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) else {
            return "serialize failed"
        }
        let url = dir.appendingPathComponent("manifest.plist")
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            return error.localizedDescription
        }
        guard let readBack = try? FileTools.readRegularNoFollow(url.path, maxBytes: 1_048_576),
              let parsed = try? PropertyListSerialization.propertyList(from: readBack, format: nil),
              let check = parsed as? [String: Any],
              let list = check["entries"] as? [[String: String]], list == entries else {
            return "read-back failed"
        }
        return nil
    }

    private nonisolated static func readManifest(in backup: URL) -> [(path: String, name: String, file: String)]? {
        let url = backup.appendingPathComponent("manifest.plist")
        guard let data = try? FileTools.readRegularNoFollow(url.path, maxBytes: 1_048_576),
              let parsed = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = parsed as? [String: Any],
              let list = dict["entries"] as? [[String: String]] else { return nil }
        return list.compactMap { entry in
            guard let path = entry["path"], let file = entry["file"] else { return nil }
            return (path: path, name: (path as NSString).lastPathComponent, file: file)
        }
    }

    private nonisolated static func backupStamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: Date())
    }

    // MARK: - File I/O

    nonisolated static func emptyPlistData(
        like plist: Any? = nil,
        format: PropertyListSerialization.PropertyListFormat = .xml
    ) -> Data? {
        let empty: Any
        if plist is NSArray || plist is [Any] {
            empty = [Any]()
        } else if plist is NSDictionary || plist is [String: Any] {
            empty = [String: Any]()
        } else {
            return nil
        }
        return try? PropertyListSerialization.data(fromPropertyList: empty, format: format, options: 0)
    }

    nonisolated static func verifyEmptyPlist(atPath path: String, expectArray: Bool? = nil) -> Bool {
        guard let verify = try? FileTools.readRegularNoFollow(path, maxBytes: maxPlistBytes),
              let plist = try? PropertyListSerialization.propertyList(from: verify, options: [], format: nil) else {
            return false
        }
        if let expectArray {
            if expectArray {
                return (plist as? NSArray)?.count == 0
            }
            return (plist as? NSDictionary)?.count == 0
        }
        if let dict = plist as? NSDictionary { return dict.count == 0 }
        if let array = plist as? NSArray { return array.count == 0 }
        return false
    }

    nonisolated static func overwriteInPlace(path: String, data: Data,
                                             createIfMissing: Bool = false,
                                             mode: mode_t = 0o644) -> String? {
        FileTools.overwriteInPlace(path: path, data: data,
                                   createIfMissing: createIfMissing, mode: mode)
    }

    // MARK: - Completion

    private func apply(_ result: (ok: Bool, message: String)) {
        isBusy = false
        banner = result.message
        bannerIsError = !result.ok
        refresh()
        UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
    }
}
