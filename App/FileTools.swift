import Darwin
import Foundation

/// Shared file helpers for every mod in Vesper.
///
/// All edits overwrite in place so the existing inode, owner and protection
/// class survive. Backups are only ever taken inside the app container.
enum FileTools {
    nonisolated static func backupsRoot() -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Documents", isDirectory: true)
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

    /// Read a just-written file back with O_NOFOLLOW and compare bytes.
    private nonisolated static func verifyContents(path: String, data: Data) -> String? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            return "verify open: \(String(cString: strerror(code)))"
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return "verify: target is not a regular file"
        }
        if Int64(st.st_size) != Int64(data.count) {
            return "verify: size mismatch (wrote \(data.count), read \(st.st_size))"
        }
        let chunk = 65_536
        var buffer = [UInt8](repeating: 0, count: min(chunk, max(data.count, 1)))
        var offset = 0
        while offset < data.count {
            let want = min(chunk, data.count - offset)
            let got = buffer.withUnsafeMutableBytes { raw -> ssize_t in
                pread(fd, raw.baseAddress, want, off_t(offset))
            }
            if got < 0 {
                if errno == EINTR { continue }
                return "verify read: \(String(cString: strerror(errno)))"
            }
            if got == 0 { return "verify: unexpected end of file" }
            let match = data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return got == 0 }
                return memcmp(base.advanced(by: offset), buffer, got) == 0
            }
            if !match { return "verify: read-back bytes differ from written data" }
            offset += got
        }
        return nil
    }

    private nonisolated static func writeOnce(path: String, data: Data,
                                             createIfMissing: Bool,
                                             mode: mode_t) -> IOResult {
        var flags = O_WRONLY | O_TRUNC | O_NOFOLLOW | O_CLOEXEC
        if createIfMissing { flags |= O_CREAT }
        let fd = open(path, flags, mode)
        if fd < 0 {
            let code = errno
            return IOResult(error: "open: \(String(cString: strerror(code)))", code: code)
        }

        var st = stat()
        if fstat(fd, &st) != 0 || (st.st_mode & S_IFMT) != S_IFREG {
            let code = errno == 0 ? EINVAL : errno
            close(fd)
            return IOResult(error: "open: target is not a regular file", code: code)
        }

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
        if failure == nil && fsync(fd) != 0 {
            failureCode = errno
            failure = "fsync: \(String(cString: strerror(failureCode)))"
        }
        if close(fd) != 0 && failure == nil {
            failureCode = errno
            failure = "close: \(String(cString: strerror(failureCode)))"
        }
        if failure == nil {
            if let mismatch = verifyContents(path: path, data: data) {
                failure = mismatch
                failureCode = EIO
            }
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
        var st = stat()
        errno = 0
        let statRC = lstat(path, &st)
        let statErr = errno
        let exists = statRC == 0
        let parent = (path as NSString).deletingLastPathComponent
        let parentBlocked = statRC != 0 && (statErr == EACCES || statErr == EPERM)
        let parentForWrites = (createIfMissing && !exists) || parentBlocked ? parent : nil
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

    /// Read a regular file without following symlinks on the final component.
    nonisolated static func readRegularNoFollow(_ path: String, maxBytes: Int64 = 128 * 1_048_576) throws -> Data {
        errno = 0
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let code = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                          userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))])
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let code = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                          userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))])
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL),
                          userInfo: [NSLocalizedDescriptionKey: "Target is not a regular file"])
        }
        if st.st_size < 0 || st.st_size > maxBytes {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EFBIG),
                          userInfo: [NSLocalizedDescriptionKey: "File exceeds safe size limit"])
        }
        if st.st_size == 0 { return Data() }
        var data = Data(count: Int(st.st_size))
        let total = Int(st.st_size)
        var offset = 0
        while offset < total {
            let got = data.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return pread(fd, base.advanced(by: offset), total - offset, off_t(offset))
            }
            if got < 0 {
                if errno == EINTR { continue }
                let code = errno
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                              userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))])
            }
            if got == 0 { break }
            offset += got
        }
        if offset < total { data.count = offset }
        return data
    }

    /// Read a file, requesting ownership only when POSIX permissions actually
    /// block the read (for example a root-only plist that must be backed up).
    nonisolated static func readFile(_ path: String) throws -> Data {
        do {
            return try readRegularNoFollow(path)
        } catch let first as NSError {
            let isPerm = (first.domain == NSPOSIXErrorDomain &&
                          (first.code == Int(EACCES) || first.code == Int(EPERM)))
                || (first.domain == NSCocoaErrorDomain &&
                    first.code == NSFileReadNoPermissionError)
            guard isPerm, vesper_has_sandbox_access() else { throw first }
            let note = FileOwnership.makeReadable([path])
            do {
                return try readRegularNoFollow(path)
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

    /// Standardize plist boolean decoding across Swift SE-0170 bridging so
    /// NSNumber(1)/NSNumber(0) and Bool decode identically.
    nonisolated static func boolValue(_ value: Any?) -> Bool? {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        return nil
    }

    /// Parse a plist into a mutable container tree, preserving its original format.
    nonisolated static func readMutablePlistWithFormat(
        _ path: String
    ) -> (dict: NSMutableDictionary, data: Data, format: PropertyListSerialization.PropertyListFormat)? {
        guard let data = readData(path), !data.isEmpty else { return nil }
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let object = try? PropertyListSerialization.propertyList(
            from: data, options: [.mutableContainersAndLeaves], format: &format
        ) else { return nil }
        guard let dict = object as? NSMutableDictionary else { return nil }
        return (dict, data, format)
    }

    /// Parse a plist into a mutable container tree.
    nonisolated static func readMutablePlist(_ path: String) -> (dict: NSMutableDictionary, data: Data)? {
        guard let parsed = readMutablePlistWithFormat(path) else { return nil }
        return (parsed.dict, parsed.data)
    }

    enum PlistSerializeResult {
        case success(Data)
        case failure(String)
    }

    /// Serialize a plist dictionary in the requested format and prove the bytes
    /// parse back identically before writing.
    nonisolated static func serializePlist(
        _ dict: NSDictionary,
        format: PropertyListSerialization.PropertyListFormat = .binary
    ) -> PlistSerializeResult {
        let targetFormat: PropertyListSerialization.PropertyListFormat =
            (format == .xml || format == .binary) ? format : .binary
        guard PropertyListSerialization.propertyList(dict, isValidFor: targetFormat) else {
            return .failure("Plist is not valid for serialization.")
        }
        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: dict, format: targetFormat, options: 0
        ), !data.isEmpty else {
            return .failure("Could not serialize the plist.")
        }
        guard let check = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil
        ) as? NSDictionary, check.isEqual(dict) else {
            return .failure("Serialized plist did not verify.")
        }
        return .success(data)
    }

    /// Serialize a plist dictionary as a binary plist and prove the bytes
    /// parse back to a dictionary before anyone writes them.
    nonisolated static func serializeBinaryPlist(_ dict: NSDictionary) -> PlistSerializeResult {
        serializePlist(dict, format: .binary)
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

    // UF_IMMUTABLE, UF_APPEND, UF_DATAVAULT, SF_IMMUTABLE, SF_APPEND,
    // SF_RESTRICTED, SF_NOUNLINK. System flags may still refuse to clear
    // without root privileges; leaving them in the rejection note is better
    // than silently retrying an operation the kernel will always deny.
    private static let blockingFlags: UInt32 =
        0x00000002 | 0x00000004 | 0x00000040 | 0x00000080 | 0x00020000 |
        0x00040000 | 0x00080000 | 0x00100000

    private static func normalized(_ raw: String) -> String {
        var path = raw
        if path == "/var" { path = "/private/var" }
        else if path.hasPrefix("/var/") { path = "/private" + path }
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

    /// Resolve a path through symlinks, including a nonexistent final
    /// component whose parent exists.
    private static func resolvedPath(_ path: String) -> String? {
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let parent = (path as NSString).deletingLastPathComponent
        guard let resolvedParent = realpath(parent, nil) else { return nil }
        defer { free(resolvedParent) }
        let name = (path as NSString).lastPathComponent
        return (String(cString: resolvedParent) as NSString).appendingPathComponent(name)
    }

    /// Only these protected subtrees may ever be handed to the current user.
    /// Critical system ancestors (/private/var, /private/var/db,
    /// /private/var/mobile, /private/var/MobileDevice, ...) are never eligible.
    private static let ownershipRoots: [String] = [
        "/private/var/MobileDevice/ProvisioningProfiles",
        "/private/var/mobile/Library/MobileDevice/ProvisioningProfiles",
        "/private/var/root/Library/MobileDevice/ProvisioningProfiles",
        "/private/var/Library/MobileDevice/ProvisioningProfiles",
        "/private/var/db/MobileDevice/ProvisioningProfiles",
        "/private/var/root/Library/Caches/MobileDevice/ProvisioningProfiles",
        "/private/var/Library/Caches/MobileDevice/ProvisioningProfiles",
        "/private/var/MobileDevice/mis.db",
        "/private/var/MobileDevice/mis.db-wal",
        "/private/var/MobileDevice/mis.db-shm",
        "/private/var/MobileDevice/mis.db-journal",
        "/private/var/db/MobileIdentityData",
        "/private/var/mobile/Library/MobileIdentityData",
        "/private/var/root/Library/MobileIdentityData",
        "/private/var/db/com.apple.xpc.launchd",
        "/private/var/mobile/Library/Preferences",
        "/private/var/Managed Preferences/mobile",
        "/private/var/containers/Shared/SystemGroup",
        "/private/var/mobile/Library/Passes",
        "/private/var/mobile/Library/Logs/CrashReporter",
        "/private/var/logs/CrashReporter",
        "/private/var/containers/Bundle/Application",
        "/private/var/mobile/Containers/Data/Application",
        "/private/var/mobile/Library/Caches",
        "/private/var/mobile/Library/CallServices",
        "/private/var/mobile/Library/FrontBoard",
        "/private/var/mobile/Media/Tones",
        "/private/var/protected/trustd",
        "/private/var/mobile/Media/iTunes_Control/Ringtones",
        "/private/var/mobile/Media/iTunes_Control/iTunes/Ringtones.plist"
    ]

    private static func underOwnershipRoot(_ path: String) -> Bool {
        ownershipRoots.contains { root in
            path == root || path.hasPrefix(root + "/")
        }
    }

    private static func eligible(_ rawPath: String) -> Bool {
        let path = normalized(rawPath)
        guard path.hasPrefix("/private/var/"), path != "/" else { return false }
        if path.contains("/../") || path.hasSuffix("/..") { return false }
        guard underOwnershipRoot(path) else { return false }
        guard let resolved = resolvedPath(path) else { return false }
        if !underOwnershipRoot(resolved) {
            // While the trustd path window redirects /private/var/protected,
            // realpath() mirrors trustd paths under the stand-in directory.
            let trustdRoot = "/private/var/protected/trustd"
            let isTrustd = path == trustdRoot || path.hasPrefix(trustdRoot + "/")
            guard isTrustd, vesper_trustd_window_active() else { return false }
            let suffix = String(path.dropFirst(trustdRoot.count))
            let mirrors = ["/private/var/mobile/trustd", "/private/var/tmp/trustd"]
            guard mirrors.contains(where: { resolved == $0 + suffix }) else { return false }
        }
        let home = NSHomeDirectory()
        if path == home || path.hasPrefix(home + "/") { return false }
        if path.contains("/_CodeSignature") || path.contains("/SC_Info") { return false }
        return true
    }

    /// Clear UF_IMMUTABLE/UF_APPEND and add the owner mode bits needed for the
    /// operation. Only works after the item belongs to the current user.
    private static func repair(_ path: String, wantWrite: Bool) -> String? {
        guard let looked = statPath(path), !isSymlink(looked.st_mode) else { return nil }
        guard looked.st_uid == getuid() else { return nil }
        // Open the target without following symlinks and change flags/mode on
        // the descriptor so a swapped path cannot redirect the repair.
        var fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && (looked.st_mode & 0o170000) != 0o040000 {
            fd = open(path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            let code = errno
            if code == EACCES || code == EPERM {
                // Mode bits can block open() itself (for example 0o000); the
                // owner can still repair flags/mode by path.
                return repairByPath(path, looked, wantWrite: wantWrite)
            }
            return "could not open \(path) for permission repair: \(String(cString: strerror(code)))"
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == getuid(),
              !isSymlink(st.st_mode) else { return nil }
        var failure: String?
        let clear = st.st_flags & blockingFlags
        if clear != 0 {
            if fchflags(fd, st.st_flags & ~clear) != 0 && errno != ENOTSUP {
                let code = errno
                failure = "could not clear flags on \(path): \(String(cString: strerror(code)))"
            } else if fstat(fd, &st) != 0 {
                return failure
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
            if fchmod(fd, current | wanted) != 0 {
                let code = errno
                let modeFailure = "could not fix permissions on \(path): \(String(cString: strerror(code)))"
                failure = failure.map { "\($0); \(modeFailure)" } ?? modeFailure
            }
        }
        return failure
    }

    private static func repairByPath(_ path: String, _ initial: stat,
                                     wantWrite: Bool) -> String? {
        func stillSameInode() -> stat? {
            guard let current = statPath(path), !isSymlink(current.st_mode),
                  current.st_dev == initial.st_dev, current.st_ino == initial.st_ino else { return nil }
            return current
        }
        guard var st = stillSameInode() else { return "path changed during permission repair" }
        var failure: String?
        let clear = st.st_flags & blockingFlags
        if clear != 0 {
            if lchflags(path, st.st_flags & ~clear) != 0 && errno != ENOTSUP {
                failure = "could not clear flags on \(path): \(String(cString: strerror(errno)))"
            } else if let updated = stillSameInode() {
                st = updated
            }
        }
        let dir = isDirectory(st.st_mode)
        let wanted: mode_t = wantWrite ? (dir ? 0o700 : 0o600) : (dir ? 0o500 : 0o400)
        let current = st.st_mode & 0o7777
        if (current & wanted) != wanted {
            guard stillSameInode() != nil else {
                return failure ?? "path changed during permission repair"
            }
            if chmod(path, current | wanted) != 0 {
                let modeFailure = "could not fix permissions on \(path): \(String(cString: strerror(errno)))"
                failure = failure.map { "\($0); \(modeFailure)" } ?? modeFailure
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
                    if faccessat(AT_FDCWD, dir, X_OK, AT_EACCESS) != 0 {
                        // Only a POSIX permission denial is fixed by handing
                        // the directory to mobile. A sandbox EPERM on access()
                        // is not an ownership problem and must never make a
                        // root-owned ancestor (for example MobileDevice) a
                        // candidate.
                        needs = errno == EACCES
                    }
                    if (st.st_flags & blockingFlags) != 0 { needs = true }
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
                if faccessat(AT_FDCWD, path, W_OK, AT_EACCESS) != 0 && errno == EACCES {
                    candidates.insert(path)
                }
                if (st.st_flags & blockingFlags) != 0 { candidates.insert(path) }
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
                    if faccessat(AT_FDCWD, path, W_OK | X_OK, AT_EACCESS) != 0 && errno == EACCES {
                        candidates.insert(path)
                    }
                    if (st.st_flags & blockingFlags) != 0 { candidates.insert(path) }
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
            if faccessat(AT_FDCWD, path, R_OK, AT_EACCESS) != 0 && errno == EACCES {
                candidates.insert(path)
            }
            if (st.st_flags & blockingFlags) != 0 {
                candidates.insert(path)
            }
            addAncestors(of: path, to: &candidates)
        }
        return resolve(candidates: candidates, wantWrite: false)
    }
}
