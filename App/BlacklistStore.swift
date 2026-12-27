import Darwin
import Foundation
import SwiftUI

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
    @Published private(set) var backups: [URL] = []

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
                self.isBusy = false
                self.banner = result.message
                self.bannerIsError = !result.ok
                self.refresh()
            }
        }
    }

    nonisolated static func performClear() -> (ok: Bool, message: String) {
        let fm = FileManager.default
        let existing = BlacklistFiles.all.filter { fm.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else {
            return (false, "No blacklist files exist at /private/var/db/MobileIdentityData.")
        }

        let stamp = backupStamp()
        let backupDir = backupsRoot().appendingPathComponent(stamp, isDirectory: true)
        var cleared: [String] = []
        var failed: [String] = []

        for def in existing {
            // Backup first. If the backup cannot be written, do not touch the original.
            do {
                try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
                let destination = backupDir.appendingPathComponent(def.name)
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.copyItem(atPath: def.path, toPath: destination.path)
            } catch {
                failed.append("\(def.name) (backup: \(error.localizedDescription))")
                continue
            }

            guard let empty = emptyPlistData() else {
                failed.append("\(def.name) (could not build empty plist)")
                continue
            }
            if let error = overwriteInPlace(path: def.path, data: empty) {
                failed.append("\(def.name) (\(error))")
                continue
            }
            // Verify by reading back and parsing.
            if let verify = try? Data(contentsOf: URL(fileURLWithPath: def.path)),
               let plist = try? PropertyListSerialization.propertyList(from: verify, options: [], format: nil),
               let dict = plist as? NSDictionary, dict.count == 0 {
                cleared.append(def.name)
            } else {
                failed.append("\(def.name) (read-back did not verify)")
            }
        }

        if cleared.isEmpty {
            return (false, "Nothing was cleared. " + failed.joined(separator: "; "))
        }
        var message = "Cleared \(cleared.count) of \(existing.count) blacklist file(s). Backup: Documents/BlacklistBackups/\(stamp)."
        if !failed.isEmpty {
            message += " Failed: " + failed.joined(separator: "; ")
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
                self.isBusy = false
                self.banner = result.message
                self.bannerIsError = !result.ok
                self.refresh()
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
                guard fm.fileExists(atPath: def.path) else {
                    failed.append("\(def.name) (destination missing)")
                    continue
                }
                if let error = overwriteInPlace(path: def.path, data: data) {
                    failed.append("\(def.name) (\(error))")
                } else {
                    restored.append(def.name)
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

    // MARK: - Backups

    nonisolated static func backupsRoot() -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("BlacklistBackups", isDirectory: true)
    }

    nonisolated static func listBackups() -> [URL] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: backupsRoot(),
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return items
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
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

    /// In-place overwrite keeps the existing inode and ownership; no temp file
    /// is created in a directory we may not be allowed to modify.
    nonisolated static func overwriteInPlace(path: String, data: Data) -> String? {
        let fd = open(path, O_WRONLY | O_TRUNC)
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
}
