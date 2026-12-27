import Darwin
import Foundation

/// Shared file helpers for every mod in Vesper.
///
/// All edits overwrite in place so the existing inode, owner and protection
/// class survive. Backups are only ever taken inside the app container.
enum FileTools {
    nonisolated static func backupsRoot() -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("ModBackups", isDirectory: true)
    }

    nonisolated static func backupFolder(for mod: String) -> URL {
        backupsRoot().appendingPathComponent(mod, isDirectory: true)
    }

    nonisolated static func ensureDirectory(_ url: URL) -> String? {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    nonisolated static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: Date())
    }

    /// A fresh, timestamped directory name under `parent` that cannot collide
    /// with an existing backup made in the same second.
    nonisolated static func uniqueDirectory(in parent: URL, stamp: String) -> URL? {
        let fm = FileManager.default
        if let error = ensureDirectory(parent) { _ = error; return nil }
        var candidate = parent.appendingPathComponent(stamp, isDirectory: true)
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            guard suffix <= 99 else { return nil }
            candidate = parent.appendingPathComponent("\(stamp)-\(suffix)", isDirectory: true)
            suffix += 1
        }
        do {
            try fm.createDirectory(at: candidate, withIntermediateDirectories: false)
            return candidate
        } catch {
            return nil
        }
    }

    /// In-place overwrite keeps the existing inode and ownership; no temp file
    /// is created in a directory we may not be allowed to modify.
    nonisolated static func overwriteInPlace(path: String, data: Data,
                                             createIfMissing: Bool = false,
                                             mode: mode_t = 0o600) -> String? {
        var flags = O_WRONLY | O_TRUNC
        if createIfMissing { flags |= O_CREAT }
        let fd = open(path, flags, mode)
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

    nonisolated static func readData(_ path: String) -> Data? {
        try? Data(contentsOf: URL(fileURLWithPath: path))
    }

    /// Parse a plist into a mutable container tree.
    nonisolated static func readMutablePlist(_ path: String) -> (dict: NSMutableDictionary, data: Data)? {
        guard let data = readData(path), !data.isEmpty else { return nil }
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let object = try? PropertyListSerialization.propertyList(
            from: data, options: [.mutableContainersAndLeaves], format: &format
        ) else { return nil }
        guard let dict = object as? NSMutableDictionary else { return nil }
        return (dict, data)
    }

    enum PlistSerializeResult {
        case success(Data)
        case failure(String)
    }

    /// Serialize a plist dictionary as a binary plist and prove the bytes
    /// parse back to a dictionary before anyone writes them.
    nonisolated static func serializeBinaryPlist(_ dict: NSDictionary) -> PlistSerializeResult {
        guard dict.count > 0 else { return .failure("Refusing to write an empty plist.") }
        guard PropertyListSerialization.propertyList(dict, isValidFor: .binary) else {
            return .failure("Plist is not valid for binary serialization.")
        }
        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: dict, format: .binary, options: 0
        ), !data.isEmpty else {
            return .failure("Could not serialize the plist.")
        }
        guard let check = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil
        ) as? NSDictionary, check.count > 0 else {
            return .failure("Serialized plist did not verify.")
        }
        return .success(data)
    }

    nonisolated static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }
}
