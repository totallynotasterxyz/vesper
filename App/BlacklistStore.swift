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

    var existingCount: Int { entries.filter(\.exists).count }

    var totalEntries: Int {
        entries.filter(\.exists).reduce(0) { $0 + $1.entryCount }
    }

    var hasExistingFiles: Bool { existingCount > 0 }

    // MARK: - Read

    func refresh() {
        entries = BlacklistStore.readEntries()
        backups = BlacklistStore.listBackups()
    }

    nonisolated static func readEntries() -> [BlacklistEntry] {
        BlacklistFiles.discover().map { def in
            var entry = def
            let fm = FileManager.default
            guard fm.fileExists(atPath: def.path) else { return entry }
            entry.exists = true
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
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = BlacklistStore.performClear()
            DispatchQueue.main.async { [weak self] in
                self?.apply(result)
            }
        }
    }

    nonisolated static func performClear() -> (ok: Bool, message: String) {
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
        var cleared: [String] = []
        var failed: [String] = []
        var manifestEntries: [[String: String]] = []
        var usedNames = Set<String>()

        for def in existing {
            guard BlacklistFiles.isAllowedPath(def.path),
                  BlacklistFiles.safeRegularFile(def.path, maxBytes: 8 * 1024 * 1024) == nil else {
                failed.append("\(def.name) (unsafe path or file type)")
                continue
            }
            let original: Data
            do {
                original = try FileTools.readFile(def.path)
            } catch {
                failed.append("\(def.name) (read: \(error.localizedDescription))")
                continue
            }
            guard let originalPlist = try? PropertyListSerialization.propertyList(from: original, options: [], format: nil),
                  (originalPlist is NSDictionary) || (originalPlist is NSArray) else {
                // Unknown format or scalar root: do not wipe a file we cannot
                // safely replace with an empty collection of the same kind.
                failed.append("\(def.name) (not a valid ban-list plist; left untouched)")
                continue
            }
            guard let empty = emptyPlistData(like: originalPlist) else {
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
            guard (try? Data(contentsOf: destination)) == original else {
                failed.append("\(def.name) (backup did not verify)")
                continue
            }
            manifestEntries.append(["path": def.path, "file": backupFileName])

            if let error = overwriteInPlace(path: def.path, data: empty) {
                let restored = overwriteInPlace(path: def.path, data: original) == nil
                failed.append("\(def.name) (\(error)\(restored ? "; original restored" : "; RESTORE FROM BACKUP \(backupName)"))")
                continue
            }
            if verifyEmptyPlist(atPath: def.path) {
                cleared.append(def.name)
            } else {
                let restored = overwriteInPlace(path: def.path, data: original) == nil
                failed.append("\(def.name) (read-back did not verify\(restored ? "; original restored" : "; RESTORE FROM BACKUP \(backupName)"))")
            }
        }

        if !manifestEntries.isEmpty {
            if let manifestError = writeManifest(in: backupDir, entries: manifestEntries) {
                if cleared.isEmpty {
                    try? fm.removeItem(at: backupDir)
                    return (false, "Could not write a verifiable backup manifest (\(manifestError)); nothing was changed.")
                }
                failed.append("backup manifest: \(manifestError)")
            }
        }

        if cleared.isEmpty {
            let backedUp = ((try? fm.contentsOfDirectory(atPath: backupDir.path)) ?? []).isEmpty == false
            if !backedUp {
                try? fm.removeItem(at: backupDir)
            }
            let note = backedUp ? " Nothing was changed; backup copies are in Documents/BlacklistBackups/\(backupName)." : ""
            return (false, "Nothing was cleared. " + failed.joined(separator: "; ") + note)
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
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = BlacklistStore.performRestore(from: backup)
            DispatchQueue.main.async { [weak self] in
                self?.apply(result)
            }
        }
    }

    nonisolated static func performRestore(from backup: URL) -> (ok: Bool, message: String) {
        let fm = FileManager.default
        var restored: [String] = []
        var failed: [String] = []
        var plan: [(path: String, name: String, file: String)] = []

        if let manifestPlan = readManifest(in: backup) {
            plan = manifestPlan
        } else {
            // Legacy backups (three known files, stored under their basenames).
            for def in BlacklistFiles.all {
                let source = backup.appendingPathComponent(def.name)
                if fm.fileExists(atPath: source.path) {
                    plan.append((def.path, def.name, def.name))
                }
            }
        }

        let backupRoot = backup.standardizedFileURL.path
        for item in plan {
            let source = backup.appendingPathComponent(item.file)
            guard BlacklistFiles.isAllowedPath(item.path),
                  BlacklistFiles.isSafeBlacklistName(item.file),
                  source.standardizedFileURL.path.hasPrefix(backupRoot + "/") else {
                failed.append("\(item.name) (unsafe path in backup)")
                continue
            }
            guard fm.fileExists(atPath: source.path) else { continue }
            do {
                let data = try Data(contentsOf: source)
                guard data.count > 0, data.count <= 8 * 1024 * 1024,
                      let parsed = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                      (parsed is NSDictionary) || (parsed is NSArray) else {
                    failed.append("\(item.name) (backup is not a valid ban-list plist)")
                    continue
                }
                if let error = overwriteInPlace(path: item.path, data: data, createIfMissing: true) {
                    failed.append("\(item.name) (\(error))")
                } else if (try? Data(contentsOf: URL(fileURLWithPath: item.path))) == data {
                    restored.append(item.name)
                } else {
                    failed.append("\(item.name) (read-back did not verify)")
                }
            } catch {
                failed.append("\(item.name) (\(error.localizedDescription))")
            }
        }

        if restored.isEmpty {
            return (false, failed.isEmpty
                ? "That backup has no matching files."
                : "Restore failed: " + failed.joined(separator: "; "))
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
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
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
        var candidate = root.appendingPathComponent(stamp, isDirectory: true)
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            guard suffix <= 99 else { return nil }
            candidate = root.appendingPathComponent("\(stamp)-\(suffix)", isDirectory: true)
            suffix += 1
        }
        do {
            try fm.createDirectory(at: candidate, withIntermediateDirectories: false)
            return candidate
        } catch {
            return nil
        }
    }

    nonisolated static func listBackups() -> [BlacklistBackup] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: backupsRoot(),
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return items
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map { url in
                let files = ((try? fm.contentsOfDirectory(atPath: url.path)) ?? [])
                    .filter { $0 != "manifest.plist" }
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
        guard let readBack = try? Data(contentsOf: url),
              let parsed = try? PropertyListSerialization.propertyList(from: readBack, format: nil),
              let check = parsed as? [String: Any],
              let list = check["entries"] as? [[String: String]], list == entries else {
            return "read-back failed"
        }
        return nil
    }

    private nonisolated static func readManifest(in backup: URL) -> [(path: String, name: String, file: String)]? {
        let url = backup.appendingPathComponent("manifest.plist")
        guard let data = try? Data(contentsOf: url),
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

    nonisolated static func emptyPlistData(like plist: Any? = nil) -> Data? {
        let empty: Any
        if plist is NSArray || plist is [Any] {
            empty = [Any]()
        } else if plist is NSDictionary || plist is [String: Any] {
            empty = [String: Any]()
        } else {
            return nil
        }
        return try? PropertyListSerialization.data(fromPropertyList: empty, format: .xml, options: 0)
    }

    nonisolated static func verifyEmptyPlist(atPath path: String) -> Bool {
        guard let verify = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let plist = try? PropertyListSerialization.propertyList(from: verify, options: [], format: nil) else {
            return false
        }
        if let dict = plist as? NSDictionary { return dict.count == 0 }
        if let array = plist as? NSArray { return array.count == 0 }
        return false
    }

    nonisolated static func overwriteInPlace(path: String, data: Data,
                                             createIfMissing: Bool = false) -> String? {
        FileTools.overwriteInPlace(path: path, data: data,
                                   createIfMissing: createIfMissing, mode: 0o600)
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
