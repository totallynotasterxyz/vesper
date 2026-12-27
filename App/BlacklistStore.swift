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
        BlacklistFiles.all.map { def in
            var entry = def
            let fm = FileManager.default
            guard fm.fileExists(atPath: def.path) else { return entry }
            entry.exists = true
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: def.path), options: .mappedIfSafe)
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
                guard let self else { return }
                self.apply(result)
            }
        }
    }

    nonisolated static func performClear() -> (ok: Bool, message: String) {
        let fm = FileManager.default
        let existing = BlacklistFiles.all.filter { fm.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else {
            return (false, "No blacklist files exist at /private/var/db/MobileIdentityData.")
        }
        guard let empty = emptyPlistData() else {
            return (false, "Could not build the empty plist.")
        }

        let stamp = backupStamp()
        guard let backupDir = makeBackupDirectory(stamp: stamp) else {
            return (false, "Could not create a backup folder in Documents/BlacklistBackups; nothing was touched.")
        }
        let backupName = backupDir.lastPathComponent
        var cleared: [String] = []
        var failed: [String] = []

        for def in existing {
            // Read the original first: it becomes both the backup and the
            // in-memory rollback copy if the overwrite or verify fails.
            let original: Data
            do {
                original = try Data(contentsOf: URL(fileURLWithPath: def.path))
            } catch {
                failed.append("\(def.name) (read: \(error.localizedDescription))")
                continue
            }

            let destination = backupDir.appendingPathComponent(def.name)
            do {
                try original.write(to: destination, options: .atomic)
            } catch {
                failed.append("\(def.name) (backup: \(error.localizedDescription))")
                continue
            }
            // Prove the backup before touching the live list.
            guard (try? Data(contentsOf: destination)) == original else {
                failed.append("\(def.name) (backup did not verify)")
                continue
            }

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
                guard let self else { return }
                self.apply(result)
            }
        }
    }

    nonisolated static func performRestore(from backup: URL) -> (ok: Bool, message: String) {
        let fm = FileManager.default
        var restored: [String] = []
        var failed: [String] = []

        for def in BlacklistFiles.all {
            let source = backup.appendingPathComponent(def.name)
            guard fm.fileExists(atPath: source.path) else { continue }
            do {
                let data = try Data(contentsOf: source)
                // Never overwrite a live list with a truncated or corrupt backup.
                guard (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) != nil else {
                    failed.append("\(def.name) (backup is not a valid plist)")
                    continue
                }
                // Recreate the destination if iOS (or a reset) removed it while cleared.
                if let error = overwriteInPlace(path: def.path, data: data, createIfMissing: true) {
                    failed.append("\(def.name) (\(error))")
                } else if (try? Data(contentsOf: URL(fileURLWithPath: def.path))) == data {
                    restored.append(def.name)
                } else {
                    failed.append("\(def.name) (read-back did not verify)")
                }
            } catch {
                failed.append("\(def.name) (\(error.localizedDescription))")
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
                guard let self else { return }
                self.apply(result)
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
                let files = (try? fm.contentsOfDirectory(atPath: url.path)) ?? []
                return BlacklistBackup(url: url, fileCount: files.count)
            }
            .sorted { $0.name > $1.name }
    }

    private nonisolated static func backupStamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: Date())
    }

    // MARK: - File I/O

    nonisolated static func emptyPlistData() -> Data? {
        try? PropertyListSerialization.data(
            fromPropertyList: NSDictionary(),
            format: .xml,
            options: 0
        )
    }

    nonisolated static func verifyEmptyPlist(atPath path: String) -> Bool {
        guard let verify = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let plist = try? PropertyListSerialization.propertyList(from: verify, options: [], format: nil),
              let dict = plist as? NSDictionary else { return false }
        return dict.count == 0
    }

    /// In-place overwrite keeps the existing inode and ownership; no temp file
    /// is created in a directory we may not be allowed to modify. When the
    /// destination was removed while the list was empty, `createIfMissing`
    /// lets a restore put the file back in the same directory.
    nonisolated static func overwriteInPlace(path: String, data: Data,
                                             createIfMissing: Bool = false) -> String? {
        var flags = O_WRONLY | O_TRUNC
        if createIfMissing { flags |= O_CREAT }
        let fd = open(path, flags, 0o600)
        if fd < 0 {
            return "open: \(String(cString: strerror(errno)))"
        }
        defer { close(fd) }

        var failure: String?
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    failure = "write: \(String(cString: strerror(errno)))"
                    break
                }
                if written == 0 {
                    failure = "write: short write"
                    break
                }
                offset += written
            }
        }
        if failure == nil {
            fsync(fd)
        }
        return failure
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
