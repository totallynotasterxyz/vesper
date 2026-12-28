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

    private struct IOResult {
        let error: String?
        let code: Int32
    }

    private nonisolated static func writeOnce(path: String, data: Data,
                                             createIfMissing: Bool,
                                             mode: mode_t) -> IOResult {
        var flags = O_WRONLY | O_TRUNC
        if createIfMissing { flags |= O_CREAT }
        let fd = open(path, flags, mode)
        if fd < 0 {
            let code = errno
            return IOResult(error: "open: \(String(cString: strerror(code)))", code: code)
        }
        defer { close(fd) }

        var failure: String?
        var failureCode: Int32 = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    failureCode = errno
                    failure = "write: \(String(cString: strerror(failureCode)))"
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
        return IOResult(error: failure, code: failureCode)
    }

    /// In-place overwrite keeps the existing inode; no temp file is created in
    /// a directory we may not be allowed to modify. If POSIX permissions or
    /// immutable flags block the write, the file (and parent directory when
    /// creating) is handed to the current user through Terminus APFS
    /// ownership, owner bits and immutable flags are repaired, and the write
    /// is retried once.
    nonisolated static func overwriteInPlace(path: String, data: Data,
                                             createIfMissing: Bool = false,
                                             mode: mode_t = 0o600) -> String? {
        var result = writeOnce(path: path, data: data,
                               createIfMissing: createIfMissing, mode: mode)
        guard let firstError = result.error,
              result.code == EACCES || result.code == EPERM else {
            return result.error
        }
        let exists = FileManager.default.fileExists(atPath: path)
        let parent = (path as NSString).deletingLastPathComponent
        let parentForWrites = createIfMissing && !exists ? parent : nil
        let note = FileOwnership.makeWritable(
            items: exists ? [path] : [],
            parent: parentForWrites,
            forceItems: exists,
            forceParent: parentForWrites != nil
        )
        result = writeOnce(path: path, data: data,
                           createIfMissing: createIfMissing, mode: mode)
        guard let secondError = result.error else { return nil }
        if let note, !note.isEmpty {
            return "\(secondError) [ownership: \(note); first: \(firstError)]"
        }
        return "\(secondError) (ownership and permission repair did not unblock this file)"
    }

    private nonisolated static func removeOnce(_ path: String) -> IOResult {
        var st = stat()
        if lstat(path, &st) != 0 {
            let code = errno
            if code == ENOENT { return IOResult(error: nil, code: 0) }
            return IOResult(error: "remove: \(String(cString: strerror(code)))", code: code)
        }
        let isDirectory = (st.st_mode & 0o170000) == 0o040000
        let rc = isDirectory ? rmdir(path) : unlink(path)
        if rc == 0 { return IOResult(error: nil, code: 0) }
        let code = errno
        return IOResult(error: "remove: \(String(cString: strerror(code)))", code: code)
    }

    /// Remove a system file, taking ownership of the item and its parent
    /// directory if POSIX permissions block the unlink (e.g. root-owned
    /// directories or sticky-bit parents).
    nonisolated static func removeItem(atPath path: String) -> String? {
        let result = removeOnce(path)
        guard let firstError = result.error,
              result.code == EACCES || result.code == EPERM else {
            return result.error
        }
        let parent = (path as NSString).deletingLastPathComponent
        let exists = FileManager.default.fileExists(atPath: path)
        let note = FileOwnership.makeWritable(
            items: exists ? [path] : [],
            parent: parent,
            forceItems: exists,
            forceParent: true
        )
        let second = removeOnce(path)
        guard let secondError = second.error else { return nil }
        if let note, !note.isEmpty {
            return "\(secondError) [ownership: \(note); first: \(firstError)]"
        }
        return "\(secondError) (ownership and permission repair did not unblock this file)"
    }

    /// Read a file, requesting ownership only when POSIX permissions actually
    /// block the read (for example a root-only plist that must be backed up).
    nonisolated static func readFile(_ path: String) throws -> Data {
        do {
            return try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            guard vesper_has_sandbox_access() else { throw error }
            let note = FileOwnership.makeReadable([path])
            do {
                return try Data(contentsOf: URL(fileURLWithPath: path))
            } catch let second {
                if let note, !note.isEmpty {
                    throw NSError(domain: "VesperFileTools", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey:
                                    "\(second.localizedDescription) [ownership: \(note)]"])
                }
                throw second
            }
        }
    }

    nonisolated static func readData(_ path: String) -> Data? {
        try? readFile(path)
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

    nonisolated static func makeWritable(items: [String], parent: String? = nil,
                                         forceItems: Bool = false,
                                         forceParent: Bool = false) -> String? {
        FileOwnership.makeWritable(items: items, parent: parent,
                                   forceItems: forceItems, forceParent: forceParent)
    }

    nonisolated static func makeReadable(_ items: [String]) -> String? {
        FileOwnership.makeReadable(items)
    }
}


/// Repairs POSIX ownership/permissions on system files using Terminus APFS
/// inode ownership. Everything is cached for the launch so an impossible path
/// (for example a read-only volume or System-volume file) is not retried in a
/// loop, and changes are journaled by the Terminus bridge to
/// Documents/terminus_owned.txt.
enum FileOwnership {
    private static let lock = NSRecursiveLock()
    private static var refused: [String: String] = [:]

    private static let userImmutableFlags: UInt32 = 0x00000002 | 0x00000004

    private static func normalized(_ raw: String) -> String {
        var path = raw
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private static func depth(_ path: String) -> Int {
        path.split(separator: "/").count
    }

    private static func isSymlink(_ mode: mode_t) -> Bool {
        (mode & 0o170000) == 0o120000
    }

    private static func isDirectory(_ mode: mode_t) -> Bool {
        (mode & 0o170000) == 0o040000
    }

    private static func statPath(_ path: String) -> stat? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return st
    }

    private static func eligible(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path != "/", path != "/System",
              !path.hasPrefix("/System/") else { return false }
        let home = NSHomeDirectory()
        if path == home || path.hasPrefix(home + "/") { return false }
        if path.contains("/_CodeSignature") || path.contains("/SC_Info") { return false }
        return true
    }

    /// Clear UF_IMMUTABLE/UF_APPEND and add the owner mode bits needed for the
    /// operation. Only works after the item belongs to the current user.
    private static func repair(_ path: String, wantWrite: Bool) -> String? {
        guard var st = statPath(path), !isSymlink(st.st_mode) else { return nil }
        guard st.st_uid == getuid() else { return nil }
        var failure: String?
        let clear = st.st_flags & userImmutableFlags
        if clear != 0 {
            if chflags(path, st.st_flags & ~clear) != 0 {
                let code = errno
                failure = "could not clear flags on \(path): \(String(cString: strerror(code)))"
            } else if let updated = statPath(path) {
                st = updated
            }
        }
        let dir = isDirectory(st.st_mode)
        let wanted: mode_t
        if wantWrite {
            wanted = dir ? 0o700 : 0o600
        } else {
            wanted = dir ? 0o500 : 0o400
        }
        let current = st.st_mode & 0o7777
        if (current & wanted) != wanted {
            if chmod(path, current | wanted) != 0 && failure == nil {
                let code = errno
                failure = "could not fix permissions on \(path): \(String(cString: strerror(code)))"
            }
        }
        return failure
    }

    private static func addAncestors(of rawPath: String, to candidates: inout Set<String>) {
        let home = NSHomeDirectory()
        var dir = (normalized(rawPath) as NSString).deletingLastPathComponent
        var steps = 0
        while dir.count > 1 && steps < 64 {
            steps += 1
            if dir == home || dir.hasPrefix(home + "/") { break }
            if dir != "/System" && !dir.hasPrefix("/System/") {
                if let st = statPath(dir), !isSymlink(st.st_mode) {
                    var needs = false
                    errno = 0
                    if access(dir, X_OK) != 0 {
                        // Only a POSIX permission denial is fixed by handing
                        // the directory to mobile. A sandbox EPERM on access()
                        // is not an ownership problem and must never make a
                        // root-owned ancestor (for example MobileDevice) a
                        // candidate.
                        needs = errno == EACCES
                    }
                    if (st.st_flags & userImmutableFlags) != 0 { needs = true }
                    if needs { candidates.insert(dir) }
                }
            }
            let next = (dir as NSString).deletingLastPathComponent
            if next == dir { break }
            dir = next
        }
    }

    /// Change ownership of unowned candidates and repair owned candidates.
    /// Caller holds `lock`.
    private static func resolve(candidates: Set<String>, wantWrite: Bool) -> String? {
        let ordered = candidates.filter { eligible($0) }
            .sorted { depth($0) != depth($1) ? depth($0) < depth($1) : $0.count < $1.count }
        var pending: [String] = []
        var firstFailure: String?
        var refusalNote: String?

        for path in ordered {
            guard let st = statPath(path), !isSymlink(st.st_mode) else { continue }
            if st.st_uid == getuid() {
                refused.removeValue(forKey: path)
                if let error = repair(path, wantWrite: wantWrite), firstFailure == nil {
                    firstFailure = error
                }
            } else if let reason = refused[path] {
                if refusalNote == nil { refusalNote = reason }
            } else {
                pending.append(path)
            }
        }

        if pending.isEmpty {
            return firstFailure ?? refusalNote
        }
        guard vesper_has_sandbox_access() else {
            return "unlock sandbox access before changing ownership of protected files"
        }

        let rc = vesper_take_ownership(pending)
        let bridgeError = vesper_ownership_error()
        // A paused guard or a failed kernel bring-up is transient: do not
        // poison the per-launch cache so Reset attempts / a retry can work.
        let transient = vesper_ownership_guard_tripped() ||
            bridgeError.contains("krw_init failed") ||
            bridgeError.contains("restart guard") ||
            bridgeError.contains("paused") ||
            bridgeError.contains("sandbox access")
        for path in pending {
            if let st = statPath(path), st.st_uid == getuid() {
                refused.removeValue(forKey: path)
                if let error = repair(path, wantWrite: wantWrite), firstFailure == nil {
                    firstFailure = error
                }
            } else {
                let reason = bridgeError.isEmpty
                    ? "ownership change was not applied to \(path)"
                    : bridgeError
                if !transient { refused[path] = reason }
                if refusalNote == nil { refusalNote = reason }
            }
        }
        if rc < 0 && refusalNote == nil {
            refusalNote = bridgeError.isEmpty ? "ownership change failed" : bridgeError
        }
        return firstFailure ?? refusalNote
    }

    /// Make existing items writable and, when `parent` is given, make the
    /// parent directory writable/searchable for creating or removing entries.
    /// Non-forced calls only act when `access()` or immutable flags show a
    /// blocker; forced calls are used after an operation returned EACCES/EPERM.
    static func makeWritable(items: [String], parent: String? = nil,
                             forceItems: Bool = false,
                             forceParent: Bool = false) -> String? {
        lock.lock()
        defer { lock.unlock() }
        var candidates = Set<String>()
        for raw in items {
            let path = normalized(raw)
            guard let st = statPath(path), !isSymlink(st.st_mode) else { continue }
            if forceItems {
                candidates.insert(path)
            } else {
                errno = 0
                if access(path, W_OK) != 0 { candidates.insert(path) }
                if (st.st_flags & userImmutableFlags) != 0 { candidates.insert(path) }
            }
            addAncestors(of: path, to: &candidates)
        }
        if let rawParent = parent {
            let path = normalized(rawParent)
            if let st = statPath(path), !isSymlink(st.st_mode) {
                if forceParent {
                    candidates.insert(path)
                } else {
                    errno = 0
                    if access(path, W_OK | X_OK) != 0 { candidates.insert(path) }
                    if (st.st_flags & userImmutableFlags) != 0 { candidates.insert(path) }
                }
                addAncestors(of: path, to: &candidates)
            }
        }
        if forceItems || forceParent {
            // A forced retry (triggered by a permission/read-only failure)
            // must not be short-circuited by an earlier refusal.
            for path in candidates { refused.removeValue(forKey: path) }
        }
        return resolve(candidates: candidates, wantWrite: true)
    }

    /// Make existing items readable/searchable, used only after a read failed
    /// and sandbox access is live.
    static func makeReadable(_ items: [String]) -> String? {
        lock.lock()
        defer { lock.unlock() }
        var candidates = Set<String>()
        for raw in items {
            let path = normalized(raw)
            guard let st = statPath(path), !isSymlink(st.st_mode) else { continue }
            errno = 0
            if access(path, R_OK) != 0 { candidates.insert(path) }
            addAncestors(of: path, to: &candidates)
        }
        return resolve(candidates: candidates, wantWrite: false)
    }
}
