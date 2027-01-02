import Combine
import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import SQLite3
import UIKit

struct TrustdFileMeta: Sendable, Equatable {
    let uid: UInt32
    let gid: UInt32
    let mode: UInt16
    let flags: UInt32
}

struct TrustdStatus: Equatable, Sendable {
    var checked = false
    var exists = false
    var accessible = false
    var error: String?
    var byteCount: Int64 = 0
    var tableCount = 0
    var rowCount = 0
    var revocationRowCount = 0
    var metadataRowCount = 0
    var metadataValid = false
    var walExists = false
    var shmExists = false
    var journalExists = false
    var modeText = ""
    var ownerText = ""
    var validSanitized = false
    var sanitized = false
    var path = TrustdPaths.main

    // OCSP response cache (trustd/private/ocspcache.sqlite3)
    var ocspExists = false
    var ocspAccessible = false
    var ocspError: String?
    var ocspByteCount: Int64 = 0
    var ocspTableCount = 0
    var ocspRowCount = 0
    var ocspWalExists = false
    var ocspShmExists = false
    var ocspJournalExists = false
    var ocspModeText = ""
    var ocspOwnerText = ""
    var ocspSanitized = false
    var ocspPath = TrustdPaths.ocspMain

    var sidecarNames: [String] {
        var out: [String] = []
        if walExists { out.append("-wal") }
        if shmExists { out.append("-shm") }
        if journalExists { out.append("-journal") }
        return out
    }

    var ocspSidecarNames: [String] {
        var out: [String] = []
        if ocspWalExists { out.append("-wal") }
        if ocspShmExists { out.append("-shm") }
        if ocspJournalExists { out.append("-journal") }
        return out
    }
}

struct TrustdBackup: Identifiable, Sendable, Equatable {
    let url: URL
    let byteCount: Int64
    let verified: Bool

    var id: String { url.path }
    var name: String { url.deletingLastPathComponent().lastPathComponent }
    var label: String {
        ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }
}

enum TrustdPaths {
    static let directory = "/private/var/protected/trustd"
    static let privateDirectory = "/private/var/protected/trustd/private"
    static let main = "/private/var/protected/trustd/valid.sqlite3"
    static let ocspMain =
        "/private/var/protected/trustd/private/ocspcache.sqlite3"
    static let replaceFlag = "/private/var/protected/trustd/.valid_replace"
    static let sidecarSuffixes = ["-wal", "-shm", "-journal"]

    static func sidecarPath(_ suffix: String) -> String { main + suffix }
    static func ocspSidecarPath(_ suffix: String) -> String { ocspMain + suffix }
    static var crlitePaths: [String] {
        [main] + sidecarSuffixes.map { main + $0 }
    }
    static var ocspPaths: [String] {
        [ocspMain] + sidecarSuffixes.map { ocspMain + $0 }
    }
    static var allPaths: [String] { crlitePaths + ocspPaths }

    static func sidecarSuffix(for path: String) -> String? {
        if path.hasPrefix(main), sidecarSuffixes.contains(String(path.dropFirst(main.count))) {
            return String(path.dropFirst(main.count))
        }
        if path.hasPrefix(ocspMain), sidecarSuffixes.contains(String(path.dropFirst(ocspMain.count))) {
            return String(path.dropFirst(ocspMain.count))
        }
        return nil
    }

    static func canonical(_ raw: String) -> String {
        let clean = (raw as NSString).standardizingPath
        if clean == "/var" { return "/private/var" }
        if clean.hasPrefix("/var/") { return "/private" + clean }
        return clean
    }

    static func isAllowed(_ raw: String) -> Bool {
        let path = canonical(raw)
        return path == directory || path == privateDirectory ||
            path == replaceFlag || allPaths.contains(path)
    }
}

struct TrustdSnapshot {
    var mainData: Data
    var sidecars: [String: Data]
    var ocspData: Data?
    var ocspSidecars: [String: Data]
    var metas: [String: TrustdFileMeta]
    var parentMeta: TrustdFileMeta?
    var privateMeta: TrustdFileMeta?
}

enum TrustdEngine {
    static let maxBytes: Int64 = 256 * 1024 * 1024
    private static let blockingAPFSFlags: UInt32 =
        0x00000002 | 0x00000004 | 0x00000040 | 0x00000080 |
        0x00020000 | 0x00040000 | 0x00080000 | 0x00100000
    private static let opLock = NSRecursiveLock()

    static func serialized<T>(_ body: () -> T) -> T {
        opLock.lock()
        defer { opLock.unlock() }
        return body()
    }

    static func ensureSandboxAccess() -> Bool {
        guard vesper_build_supported() else { return false }
        // Consume every cached token (including the exact trustd paths) even
        // if another feature already made mis.db look writable through its
        // path window; otherwise trustd mutations could run with only the
        // older token set consumed.
        if vesper_consume_cached_tokens() { return true }
        if vesper_has_sandbox_access() { return true }
        let rc = vesper_sandbox_escape()
        return rc == 0 || vesper_has_sandbox_access()
    }

    static func meta(from st: stat) -> TrustdFileMeta {
        TrustdFileMeta(uid: UInt32(st.st_uid), gid: UInt32(st.st_gid),
                       mode: UInt16(st.st_mode), flags: UInt32(st.st_flags))
    }

    /// Clears data-vault/restricted/immutable BSD flags that make protected
    /// trustd inodes refuse even lstat()/open(). Returns the original metadata
    /// for each changed path so backups and restore keep the real flags.
    static func clearBlockingFlags(paths: [String]) -> (metas: [String: TrustdFileMeta]?, error: String?) {
        // Skip paths that need no flag change: an absent sidecar or an
        // already-clean tombstone must not arm the kernel restart guard.
        var candidates: [String] = []
        for path in Set(paths) where TrustdPaths.isAllowed(path) {
            var st = stat()
            if lstat(path, &st) != 0 {
                let code = errno
                if code == EPERM || code == EACCES { candidates.append(path) }
            } else if (UInt32(st.st_flags) & blockingAPFSFlags) != 0 {
                candidates.append(path)
            }
        }
        let allowed = candidates
        guard !allowed.isEmpty else { return ([:], nil) }
        guard let raw = vesper_clear_apfs_blocking_flags(allowed) else {
            let error = vesper_flags_error()
            return (nil, error.isEmpty ? "unknown error" : error)
        }
        var metas: [String: TrustdFileMeta] = [:]
        for (path, info) in raw {
            guard TrustdPaths.isAllowed(path),
                  let uid = info["uid"]?.uint32Value,
                  let gid = info["gid"]?.uint32Value,
                  let mode = info["mode"]?.uint16Value,
                  let flags = info["flags"]?.uint32Value else { continue }
            metas[path] = TrustdFileMeta(uid: uid, gid: gid, mode: mode,
                                         flags: flags)
        }
        return (metas, nil)
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func hasSQLiteHeader(_ data: Data) -> Bool {
        data.count >= 16 && data.prefix(16) == Data("SQLite format 3\0".utf8)
    }

    // MARK: - SQLite / metadata helpers

    static let adminTable = "admin"
    static let minSchemaVersion: Int64 = 7
    static let minUpdateFormat: Int64 = 3
    static let defaultGeneration: Int64 = 7
    static let defaultUpdateSource = "valid.apple.com"
    static let requiredAdminKeys = ["version", "generation", "db_version",
                                    "db_format", "db_source"]

    struct SnapshotAssetInfo {
        let version: Int64?
        let format: Int64?
        let generation: Int64?
    }

    /// Apple ships the static fallback CRLite snapshot version in the system
    /// trust bundle. Reading it lets the tombstone keep a version/generation
    /// that trustd cannot consider older than the local asset (which would
    /// trigger a .valid_replace and restore every revocation row).
    static func systemSnapshotInfo() -> SnapshotAssetInfo {
        let path = "/System/Library/Security/Certificates.bundle/ValidUpdate.plist"
        var data: Data?
        if let direct = try? FileTools.readRegularNoFollow(path, maxBytes: 1_048_576) {
            data = direct
        } else if let fallback = try? Data(contentsOf: URL(fileURLWithPath: path)) {
            data = fallback
        }
        guard let data,
              let parsed = try? PropertyListSerialization.propertyList(
                from: data, format: nil),
              let dict = parsed as? [String: Any] else {
            return SnapshotAssetInfo(version: nil, format: nil, generation: nil)
        }
        func positiveInt(_ key: String) -> Int64? {
            guard let number = dict[key] as? NSNumber else { return nil }
            let value = number.int64Value
            return value > 0 ? value : nil
        }
        return SnapshotAssetInfo(version: positiveInt("Version"),
                                 format: positiveInt("Format"),
                                 generation: positiveInt("Generation"))
    }

    static func tableNames(_ db: OpaquePointer) -> (names: [String], error: String?) {
        let tables = MisDBSQL.queryStrings(
            db, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")
        if let error = tables.error { return ([], error) }
        return (tables.values, nil)
    }

    static func tableRowCount(_ db: OpaquePointer, table: String) -> (count: Int?, error: String?) {
        let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
        let result = MisDBSQL.queryInt(db, "SELECT COUNT(*) FROM \"\(escaped)\"")
        return (result.value, result.error)
    }

    static func adminInt(_ db: OpaquePointer, key: String) -> (exists: Bool, value: Int64, error: String?) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
                                 "SELECT ival FROM admin WHERE key=?",
                                 -1, &stmt, nil) == SQLITE_OK else {
            return (false, 0, MisDBSQL.lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        _ = key.withCString { pointer in
            sqlite3_bind_text(stmt, 1, pointer, -1,
                              unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
            return (true, sqlite3_column_int64(stmt, 0), nil)
        }
        if rc == SQLITE_DONE {
            return (false, 0, nil)
        }
        return (false, 0, MisDBSQL.lastError(db))
    }

    static func adminValueLength(_ db: OpaquePointer, key: String) -> (exists: Bool, length: Int64, error: String?) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
                                 "SELECT length(value) FROM admin WHERE key=?",
                                 -1, &stmt, nil) == SQLITE_OK else {
            return (false, 0, MisDBSQL.lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        _ = key.withCString { pointer in
            sqlite3_bind_text(stmt, 1, pointer, -1,
                              unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
            if sqlite3_column_type(stmt, 0) == SQLITE_NULL {
                return (true, 0, nil)
            }
            return (true, sqlite3_column_int64(stmt, 0), nil)
        }
        if rc == SQLITE_DONE {
            return (false, 0, nil)
        }
        return (false, 0, MisDBSQL.lastError(db))
    }

    static func setAdminInt(_ db: OpaquePointer, key: String, value: Int64) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
                                 "INSERT OR REPLACE INTO admin(key,ival,value) VALUES(?,?,NULL)",
                                 -1, &stmt, nil) == SQLITE_OK else {
            return MisDBSQL.lastError(db)
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = key.withCString { pointer in
            sqlite3_bind_text(stmt, 1, pointer, -1, transient)
        }
        sqlite3_bind_int64(stmt, 2, value)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            return MisDBSQL.lastError(db)
        }
        return nil
    }

    static func setAdminBlob(_ db: OpaquePointer, key: String, value: Data) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
                                 "INSERT OR REPLACE INTO admin(key,ival,value) VALUES(?,0,?)",
                                 -1, &stmt, nil) == SQLITE_OK else {
            return MisDBSQL.lastError(db)
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = key.withCString { pointer in
            sqlite3_bind_text(stmt, 1, pointer, -1, transient)
        }
        _ = value.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(value.count), transient)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            return MisDBSQL.lastError(db)
        }
        return nil
    }

    static func setAdminTextBlob(_ db: OpaquePointer, key: String, value: String) -> String? {
        setAdminBlob(db, key: key, value: Data(value.utf8))
    }

    static func setAdminTimeBlob(_ db: OpaquePointer, key: String, value: CFAbsoluteTime) -> String? {
        var time = value
        let data: Data = withUnsafeBytes(of: &time) { raw in
            guard let base = raw.baseAddress else { return Data() }
            return Data(bytes: base, count: raw.count)
        }
        return setAdminBlob(db, key: key, value: data)
    }

    static func adminBlobData(_ db: OpaquePointer, key: String) -> (exists: Bool, data: Data?, error: String?) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM admin WHERE key=?",
                                 -1, &stmt, nil) == SQLITE_OK else {
            return (false, nil, MisDBSQL.lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        _ = key.withCString { pointer in
            sqlite3_bind_text(stmt, 1, pointer, -1,
                              unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
            if sqlite3_column_type(stmt, 0) == SQLITE_NULL {
                return (true, nil, nil)
            }
            let length = sqlite3_column_bytes(stmt, 0)
            if length <= 0 { return (true, Data(), nil) }
            guard let bytes = sqlite3_column_blob(stmt, 0) else {
                return (true, Data(), nil)
            }
            return (true, Data(bytes: bytes, count: Int(length)), nil)
        }
        if rc == SQLITE_DONE {
            return (false, nil, nil)
        }
        return (false, nil, MisDBSQL.lastError(db))
    }

    static func deleteAdminKey(_ db: OpaquePointer, key: String) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM admin WHERE key=?",
                                 -1, &stmt, nil) == SQLITE_OK else {
            return MisDBSQL.lastError(db)
        }
        defer { sqlite3_finalize(stmt) }
        _ = key.withCString { pointer in
            sqlite3_bind_text(stmt, 1, pointer, -1,
                              unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            return MisDBSQL.lastError(db)
        }
        return nil
    }

    /// Returns nil when the admin table holds the metadata trustd needs to
    /// consider the database current instead of stale.
    static func adminMetadataProblem(_ db: OpaquePointer) -> String? {
        let version = adminInt(db, key: "version")
        if let error = version.error { return "version: \(error)" }
        guard version.exists, version.value > 0 else { return "version metadata is missing" }
        let generation = adminInt(db, key: "generation")
        if let error = generation.error { return "generation: \(error)" }
        guard generation.exists, generation.value > 0 else { return "generation metadata is missing" }
        let schema = adminInt(db, key: "db_version")
        if let error = schema.error { return "db_version: \(error)" }
        guard schema.exists, schema.value >= minSchemaVersion else {
            return "db_version metadata is missing or old"
        }
        let format = adminInt(db, key: "db_format")
        if let error = format.error { return "db_format: \(error)" }
        guard format.exists, format.value >= minUpdateFormat else {
            return "db_format metadata is missing or old"
        }
        let source = adminValueLength(db, key: "db_source")
        if let error = source.error { return "db_source: \(error)" }
        guard source.exists, source.length > 0 else { return "db_source metadata is missing" }
        return nil
    }

    static func ensureRevocationSchema(_ db: OpaquePointer) -> String? {
        let schema = """
        CREATE TABLE IF NOT EXISTS admin(key TEXT PRIMARY KEY NOT NULL, ival INTEGER NOT NULL, value BLOB);
        CREATE TABLE IF NOT EXISTS issuers(groupid INTEGER NOT NULL, issuer_hash BLOB PRIMARY KEY NOT NULL);
        CREATE INDEX IF NOT EXISTS issuer_idx ON issuers(issuer_hash);
        CREATE TABLE IF NOT EXISTS groups(groupid INTEGER PRIMARY KEY AUTOINCREMENT, flags INTEGER, format INTEGER, data BLOB, policies BLOB);
        CREATE TABLE IF NOT EXISTS serials(groupid INTEGER NOT NULL, serial BLOB NOT NULL, UNIQUE(groupid,serial));
        CREATE TABLE IF NOT EXISTS hashes(groupid INTEGER NOT NULL, sha256 BLOB NOT NULL, UNIQUE(groupid,sha256));
        CREATE TABLE IF NOT EXISTS dates(groupid INTEGER PRIMARY KEY NOT NULL, notbefore REAL, notafter REAL);
        DROP TRIGGER IF EXISTS group_del;
        CREATE TRIGGER group_del BEFORE DELETE ON groups FOR EACH ROW BEGIN DELETE FROM serials WHERE groupid=OLD.groupid; DELETE FROM hashes WHERE groupid=OLD.groupid; DELETE FROM issuers WHERE groupid=OLD.groupid; DELETE FROM dates WHERE groupid=OLD.groupid; END;
        """
        if let error = MisDBSQL.exec(db, schema) { return error }
        let hasPolicies = MisDBSQL.queryInt(
            db, "SELECT COUNT(*) FROM pragma_table_info('groups') WHERE name='policies'")
        if let error = hasPolicies.error { return error }
        if (hasPolicies.value ?? 0) == 0 {
            if let error = MisDBSQL.exec(db, "ALTER TABLE groups ADD COLUMN policies BLOB;") {
                return error
            }
        }
        return nil
    }

    static func ensureOCPPSchema(_ db: OpaquePointer) -> String? {
        let schema = """
        CREATE TABLE IF NOT EXISTS ocsp(issuerNameHash BLOB NOT NULL, issuerPubKeyHash BLOB NOT NULL, serialNum BLOB NOT NULL, hashAlgorithm BLOB NOT NULL, responseId INTEGER NOT NULL, certStatus INTEGER NOT NULL DEFAULT 255);
        CREATE INDEX IF NOT EXISTS iResponseId ON ocsp(responseId);
        CREATE INDEX IF NOT EXISTS iserialNum ON ocsp(serialNum);
        CREATE INDEX IF NOT EXISTS iSNumDAlg ON ocsp(serialNum,hashAlgorithm);
        CREATE TABLE IF NOT EXISTS responses(responseId INTEGER PRIMARY KEY, ocspResponse BLOB NOT NULL, responderURI BLOB, expires DOUBLE NOT NULL, lastUsed DOUBLE NOT NULL);
        CREATE INDEX IF NOT EXISTS iexpires ON responses(expires);
        CREATE TRIGGER IF NOT EXISTS tocspdel BEFORE DELETE ON responses FOR EACH ROW BEGIN DELETE FROM ocsp WHERE responseId=OLD.responseId; END;
        """
        if let error = MisDBSQL.exec(db, schema) { return error }
        let hasStatus = MisDBSQL.queryInt(
            db, "SELECT COUNT(*) FROM pragma_table_info('ocsp') WHERE name='certStatus'")
        if let error = hasStatus.error { return error }
        if (hasStatus.value ?? 0) == 0 {
            if let error = MisDBSQL.exec(
                db, "ALTER TABLE ocsp ADD COLUMN certStatus INTEGER NOT NULL DEFAULT 255;") {
                return error
            }
        }
        return nil
    }

    struct DatabaseInspection {
        var tableCount = 0
        var rowCount = 0
        var revocationRowCount = 0
        var metadataRowCount = 0
        var metadataValid = false
        var error: String? = nil
    }

    /// Opens a temporary copy of a live/backup SQLite pair and returns its
    /// row/schema metadata without changing ownership of the original file.
    static func inspectDatabase(mainData: Data,
                                sidecars: [String: Data],
                                checkAdminMetadata: Bool) -> DatabaseInspection {
        var out = DatabaseInspection()
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vesper-trustd-inspect-\(UUID().uuidString)", isDirectory: true)
        guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else {
            out.error = "could not create inspection folder"
            return out
        }
        defer { try? fm.removeItem(at: dir) }
        let copy = dir.appendingPathComponent("database.sqlite3").path
        guard fm.createFile(atPath: copy, contents: mainData,
                            attributes: [.posixPermissions: 0o600]) else {
            out.error = "could not write inspection copy"
            return out
        }
        for (suffix, data) in sidecars {
            guard TrustdPaths.sidecarSuffixes.contains(suffix) else { continue }
            guard fm.createFile(atPath: copy + suffix, contents: data,
                                attributes: [.posixPermissions: 0o600]) else {
                out.error = "could not copy sidecar \(suffix)"
                return out
            }
        }
        let hasSidecars = TrustdPaths.sidecarSuffixes.contains { sidecars[$0] != nil }
        let opened: (OpaquePointer?, String?)
        if hasSidecars {
            opened = MisDBSQL.openChecked(copy, readonly: true, busyMS: 1200)
        } else {
            let uri = "file:" + copy + "?immutable=1"
            var handle: OpaquePointer?
            let rc = sqlite3_open_v2(uri, &handle,
                                     SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX,
                                     nil)
            if rc == SQLITE_OK, let handle {
                opened = (handle, nil)
            } else {
                let message = MisDBSQL.lastError(handle)
                if let handle { sqlite3_close(handle) }
                opened = (nil, "could not open database: \(message)")
            }
        }
        guard let db = opened.0 else {
            out.error = opened.1 ?? "could not open database"
            return out
        }
        defer { sqlite3_close(db) }
        let check = MisDBSQL.queryStrings(db, "PRAGMA quick_check")
        guard check.error == nil, check.values == ["ok"] else {
            out.error = "quick_check failed: \(check.error ?? check.values.joined(separator: "; "))"
            return out
        }
        let tables = tableNames(db)
        guard tables.error == nil else {
            out.error = "schema read failed: \(tables.error ?? "unknown error")"
            return out
        }
        out.tableCount = tables.names.count
        var total = 0
        for table in tables.names {
            let count = tableRowCount(db, table: table)
            if let error = count.error {
                out.error = "could not count \(table): \(error)"
                return out
            }
            let rows = count.count ?? 0
            total += rows
            if table == adminTable {
                out.metadataRowCount = rows
            } else {
                out.revocationRowCount += rows
            }
        }
        out.rowCount = total
        if checkAdminMetadata && tables.names.contains(adminTable) {
            out.metadataValid = adminMetadataProblem(db) == nil
        }
        return out
    }

    static func readRegularData(_ path: String) -> (data: Data?, error: String?) {
        do {
            return (try FileTools.readRegularNoFollow(path, maxBytes: maxBytes), nil)
        } catch {
            if vesper_has_sandbox_access() {
                do {
                    return (try FileTools.readFile(path), nil)
                } catch let second {
                    return (nil, second.localizedDescription)
                }
            }
            return (nil, error.localizedDescription)
        }
    }

    /// Read-only status must never change ownership of a protected file.
    static func readStatusData(_ path: String) -> (data: Data?, error: String?) {
        do {
            return (try FileTools.readRegularNoFollow(path, maxBytes: maxBytes), nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    static func regularFileProblem(_ path: String,
                                   requireCanonicalPath: Bool = true,
                                   accessPath: String? = nil) -> String? {
        let clean = TrustdPaths.canonical(path)
        guard TrustdPaths.isAllowed(clean) else { return "path is not a trustd path" }
        let target = accessPath ?? clean
        var st = stat()
        guard lstat(target, &st) == 0 else {
            return "\(clean): stat failed: \(String(cString: strerror(errno)))"
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return "\(clean) is not a regular file" }
        guard st.st_nlink <= 8 else { return "unexpected link count" }
        guard st.st_size > 0, st.st_size <= maxBytes else { return "unexpected size" }
        if requireCanonicalPath {
            guard let resolved = target.withCString({ realpath($0, nil) }) else {
                return "cannot resolve path"
            }
            defer { free(resolved) }
            let seen = String(cString: resolved)
            if seen != clean {
                // While the trustd path window redirects /private/var/protected,
                // realpath() mirrors trustd paths under the stand-in directory.
                let root = "/private/var/protected/trustd"
                let suffix = String(clean.dropFirst(root.count))
                let mirrors = ["/private/var/mobile/trustd", "/private/var/tmp/trustd"]
                guard clean.hasPrefix(root + "/"),
                      vesper_trustd_window_active(),
                      mirrors.contains(where: { seen == $0 + suffix }) else {
                    return "resolves through a symlink"
                }
            }
        }
        return nil
    }

    // MARK: - Snapshot / status

    static func sameDirectoryStagePath(_ path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        // Do not include the protected basename here: a filename-specific
        // sandbox rule should not match the temporary sibling.
        return (parent as NSString).appendingPathComponent(
            ".vesper_stage_\(UUID().uuidString)")
    }

    static func snapshotLive(requireCanonicalPath: Bool = true) -> (snapshot: TrustdSnapshot?, error: String?) {
        // Reads of private/ocspcache.sqlite3 and its sidecars are subject to
        // the same sandbox path rules as writes. Enter the trustd window (or
        // reuse the enclosing operation's window through its depth counter)
        // before touching the protected tree so no read falls back to an
        // unredirected path and fails with EPERM.
        let window = vesper_trustd_window_enter()
        defer { vesper_trustd_window_leave() }
        if window < 0 {
            let detail = vesper_trustd_window_error()
            return (nil, detail.isEmpty
                ? "Could not open the trustd path window."
                : "Could not open the trustd path window (\(detail)).")
        }
        // Keep a process-lifetime zero-length read-write extension active.
        // Per-path tokens for trustd/private and ocspcache.sqlite3 are
        // refused, and a filename/storage-class rule can deny lstat even
        // after the BSD flags are cleared. The widened extension bypasses
        // those path rules; DAC and file flags still apply normally.
        _ = vesper_widen_sandbox_access()
        let fm = FileManager.default
        let main = TrustdPaths.main
        if let problem = regularFileProblem(main,
                                            requireCanonicalPath: requireCanonicalPath) {
            if fm.fileExists(atPath: main) {
                return (nil, problem)
            }
            return (nil, "valid.sqlite3 was not found at \(main).")
        }
        var st = stat()
        guard lstat(main, &st) == 0 else {
            return (nil, "stat failed: \(String(cString: strerror(errno)))")
        }
        var metas: [String: TrustdFileMeta] = [main: meta(from: st)]
        var clearedOcspMeta: [String: TrustdFileMeta] = [:]
        // Capture the parent's original metadata before any read fallback can
        // temporarily hand the protected directory to mobile.
        var parentMeta: TrustdFileMeta?
        var pst = stat()
        if lstat(TrustdPaths.directory, &pst) == 0,
           (pst.st_mode & S_IFMT) == S_IFDIR {
            parentMeta = meta(from: pst)
        }
        var privateMeta: TrustdFileMeta?
        var vst = stat()
        if lstat(TrustdPaths.privateDirectory, &vst) == 0 {
            if (vst.st_mode & S_IFMT) == S_IFDIR {
                privateMeta = meta(from: vst)
            } else {
                return (nil, "\(TrustdPaths.privateDirectory) is not a directory.")
            }
        }
        var relocated: [(original: String, staged: String, moved: Bool)] = []
        func failedRead(_ message: String) -> (snapshot: TrustdSnapshot?, error: String?) {
            // readRegularData can fall back to FileTools.readFile, which takes
            // temporary ownership. Put every captured metadata record (and the
            // directory metadata) back even when a later read/validation fails.
            let partial = TrustdSnapshot(mainData: Data(), sidecars: [:],
                                         ocspData: nil, ocspSidecars: [:],
                                         metas: metas, parentMeta: parentMeta,
                                         privateMeta: privateMeta)
            var out = message
            if let note = restoreMetaOnly(partial) {
                out += " Metadata restore warning: \(note)."
            }
            return (nil, out)
        }
        // Staging a protected OCSP file beside itself (same directory, same
        // APFS volume) gives the store a fresh path that bypasses
        // filename-specific sandbox denials without EXDEV. Prefer a hard link
        // so the real path never disappears; fall back to rename when linking
        // is denied, then put the original name back before returning.
        func restoreRelocated() -> String? {
            var errors: [String] = []
            for item in relocated.reversed() {
                if item.moved {
                    if rename(item.staged, item.original) != 0 {
                        let code = errno
                        errors.append("restore \(item.original) from \(item.staged): \(String(cString: strerror(code)))")
                    }
                } else if let error = discardParkedFile(item.staged) {
                    errors.append("remove staged \(item.staged): \(error)")
                }
            }
            if !errors.isEmpty { return errors.joined(separator: "; ") }
            relocated.removeAll()
            return nil
        }
        func failRead(_ message: String) -> (snapshot: TrustdSnapshot?, error: String?) {
            var out = message
            if let note = restoreRelocated() {
                out += " Relocation restore failed: \(note)."
            }
            return failedRead(out)
        }
        func livePath(_ original: String) -> String {
            for item in relocated where item.original == original {
                return item.staged
            }
            return original
        }
        func captureMeta(_ path: String, storeAs: String? = nil) -> String? {
            var fst = stat()
            guard lstat(path, &fst) == 0 else {
                if errno == ENOENT { return nil }
                return "\(path) stat failed: \(String(cString: strerror(errno)))"
            }
            guard (fst.st_mode & S_IFMT) == S_IFREG else {
                return "\(path) is not a regular file."
            }
            guard fst.st_nlink <= 8, fst.st_size >= 0, fst.st_size <= maxBytes else {
                return "\(path) has an unexpected size or link count."
            }
            let key = storeAs ?? path
            if clearedOcspMeta[key] == nil {
                metas[key] = meta(from: fst)
            }
            return nil
        }
        // Protected trustd inodes (notably private/ocspcache.sqlite3) can
        // carry UF_DATAVAULT/SF_RESTRICTED, which refuses even lstat()/open()
        // with EPERM. Clear those blocking flags through the APFS fsnode
        // before metadata capture; keep the original metadata for backup and
        // rollback from the moment the flags change.
        var blockedOcspPaths: [String] = []
        for path in TrustdPaths.ocspPaths + [TrustdPaths.privateDirectory, TrustdPaths.directory] {
            var ost = stat()
            if lstat(path, &ost) != 0 {
                let code = errno
                if code == EPERM || code == EACCES {
                    blockedOcspPaths.append(path)
                }
            } else if (UInt32(ost.st_flags) & blockingAPFSFlags) != 0 {
                blockedOcspPaths.append(path)
            }
        }
        if !blockedOcspPaths.isEmpty {
            let cleared = clearBlockingFlags(paths: blockedOcspPaths)
            if let originalMetas = cleared.metas {
                clearedOcspMeta = originalMetas
                for (path, original) in originalMetas {
                    if path == TrustdPaths.privateDirectory {
                        if privateMeta == nil { privateMeta = original }
                    } else if path == TrustdPaths.directory {
                        if parentMeta == nil { parentMeta = original }
                    } else {
                        metas[path] = original
                    }
                }
                // Flags are kernel-verified cleared. lstat can still be
                // denied by a filename-specific sandbox rule; keep the
                // cleared flags (restored via metas on failure) and let the
                // staging fallback below try to read through a fresh name.
            } else if let clearError = cleared.error,
                      clearError.contains("is not a file flag") ||
                        clearError.contains("have no blocking bit") ||
                        clearError.contains("no verified fsnode") ||
                        clearError.contains("unavailable") {
                // No flag write happened (or the denial is not a file flag,
                // for example a filename-specific sandbox rule). Continue to
                // the same-directory staging fallback below.
                vesper_note("trustd protected flag clear skipped: \(clearError)")
                clearedOcspMeta = [:]
            } else {
                return (nil, "Could not clear protected flags on \(blockedOcspPaths.joined(separator: ", ")): \(cleared.error ?? "unknown error")")
            }
        }
        // Relocate the OCSP store only when metadata access on the live path is
        // itself denied; a missing store stays missing.
        var needRelocate = false
        for path in TrustdPaths.ocspPaths {
            var ost = stat()
            if lstat(path, &ost) != 0 {
                let code = errno
                if code == EPERM || code == EACCES {
                    needRelocate = true
                    break
                }
            } else {
                let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                if fd >= 0 {
                    close(fd)
                } else {
                    let code = errno
                    if code == EPERM || code == EACCES {
                        needRelocate = true
                        break
                    }
                }
            }
        }
        // The path window changes vnode names, but a sandbox rule or a
        // missing per-file token can still deny ocspcache.sqlite3. Keep a
        // zero-length read-write extension active for this process as a
        // fallback before attempting to stage or replace the file.
        var widened = false
        if needRelocate {
            widened = vesper_widen_sandbox_access()
            if widened {
                vesper_note("trustd staging: widened sandbox access for this process")
            }
        }
        if needRelocate {
            for path in TrustdPaths.ocspPaths {
                let staged = sameDirectoryStagePath(path)
                if link(path, staged) == 0 {
                    relocated.append((original: path, staged: staged,
                                      moved: false))
                    continue
                }
                let linkCode = errno
                if linkCode == ENOENT { continue }
                if (linkCode == EPERM || linkCode == EACCES) && !widened {
                    widened = vesper_widen_sandbox_access()
                    if widened && link(path, staged) == 0 {
                        relocated.append((original: path, staged: staged,
                                          moved: false))
                        continue
                    }
                }
                if rename(path, staged) == 0 {
                    relocated.append((original: path, staged: staged,
                                      moved: true))
                    continue
                }
                let renameCode = errno
                if renameCode == ENOENT { continue }
                let note = restoreRelocated()
                var message = "Could not stage \(path) for reading: " +
                    "link: \(String(cString: strerror(linkCode))) (errno \(linkCode)); " +
                    "rename: \(String(cString: strerror(renameCode))) (errno \(renameCode))"
                if let note { message += " (restore: \(note))" }
                return failedRead(message)
            }
            if relocated.isEmpty {
                _ = restoreRelocated()
                return failedRead("\(TrustdPaths.ocspMain) is not accessible and no OCSP file could be staged")
            }
        }
        // Capture metadata for every existing store and sidecar before any
        // read can temporarily change ownership of the protected files.
        for suffix in TrustdPaths.sidecarSuffixes {
            if let error = captureMeta(TrustdPaths.sidecarPath(suffix)) {
                return failRead(error)
            }
        }
        if let error = captureMeta(livePath(TrustdPaths.ocspMain),
                                   storeAs: TrustdPaths.ocspMain) {
            return failRead(error)
        }
        for suffix in TrustdPaths.sidecarSuffixes {
            let original = TrustdPaths.ocspSidecarPath(suffix)
            if let error = captureMeta(livePath(original), storeAs: original) {
                return failRead(error)
            }
        }
        if metas[TrustdPaths.ocspMain] != nil {
            if let problem = regularFileProblem(
                TrustdPaths.ocspMain,
                requireCanonicalPath: requireCanonicalPath && relocated.isEmpty,
                accessPath: livePath(TrustdPaths.ocspMain)) {
                return failRead(problem)
            }
        }
        let mainRead = readRegularData(main)
        guard let mainData = mainRead.data else {
            return failRead("\(main) read: \(mainRead.error ?? "unknown error")")
        }
        guard hasSQLiteHeader(mainData) else {
            return failRead("valid.sqlite3 is not a SQLite database.")
        }
        var sidecars: [String: Data] = [:]
        for suffix in TrustdPaths.sidecarSuffixes {
            let path = TrustdPaths.sidecarPath(suffix)
            guard metas[path] != nil else { continue }
            let read = readRegularData(path)
            guard let data = read.data else {
                return failRead("\(path) read: \(read.error ?? "unknown error")")
            }
            sidecars[suffix] = data
        }
        var ocspData: Data?
        if metas[TrustdPaths.ocspMain] != nil {
            let read = readRegularData(livePath(TrustdPaths.ocspMain))
            guard let data = read.data else {
                return failRead("\(TrustdPaths.ocspMain) read: \(read.error ?? "unknown error")")
            }
            guard hasSQLiteHeader(data) else {
                return failRead("ocspcache.sqlite3 is not a SQLite database.")
            }
            ocspData = data
        }
        var ocspSidecars: [String: Data] = [:]
        for suffix in TrustdPaths.sidecarSuffixes {
            let path = TrustdPaths.ocspSidecarPath(suffix)
            guard metas[path] != nil else { continue }
            let read = readRegularData(livePath(path))
            guard let data = read.data else {
                return failRead("\(path) read: \(read.error ?? "unknown error")")
            }
            ocspSidecars[suffix] = data
        }
        let snapshot = TrustdSnapshot(mainData: mainData, sidecars: sidecars,
                                      ocspData: ocspData,
                                      ocspSidecars: ocspSidecars,
                                      metas: metas, parentMeta: parentMeta,
                                      privateMeta: privateMeta)
        if let note = restoreRelocated() {
            return failedRead("Could not restore relocated OCSP files: \(note).")
        }
        return (snapshot, nil)
    }

    static func status() -> TrustdStatus {
        serialized {
            let window = vesper_trustd_window_enter()
            defer { vesper_trustd_window_leave() }
            _ = window
            return statusUnlocked()
        }
    }

    static func statusUnlocked(requireCanonicalPath: Bool = true) -> TrustdStatus {
        var result = TrustdStatus()
        result.checked = true
        result.path = TrustdPaths.main
        result.ocspPath = TrustdPaths.ocspMain
        let fm = FileManager.default

        // CRLite database
        let main = TrustdPaths.main
        var st = stat()
        if lstat(main, &st) != 0 {
            let code = errno
            if code != ENOENT {
                result.error = "stat failed: \(String(cString: strerror(code)))"
            }
        } else {
            result.exists = true
            result.byteCount = Int64(st.st_size)
            result.modeText = String(format: "0%o", Int(st.st_mode & 0o7777))
            result.ownerText = "\(st.st_uid):\(st.st_gid)"
            result.walExists = fm.fileExists(atPath: TrustdPaths.sidecarPath("-wal"))
            result.shmExists = fm.fileExists(atPath: TrustdPaths.sidecarPath("-shm"))
            result.journalExists = fm.fileExists(atPath: TrustdPaths.sidecarPath("-journal"))
            if let problem = regularFileProblem(main,
                                                requireCanonicalPath: requireCanonicalPath) {
                result.error = problem
            } else {
                var mainData: Data?
                var sidecarData: [String: Data] = [:]
                var readFailure: String?
                let directMain = readStatusData(main)
                if let data = directMain.data {
                    mainData = data
                    for suffix in TrustdPaths.sidecarSuffixes {
                        let src = TrustdPaths.sidecarPath(suffix)
                        guard fm.fileExists(atPath: src) else { continue }
                        let side = readStatusData(src)
                        if let sideData = side.data {
                            sidecarData[suffix] = sideData
                        } else {
                            readFailure = "read \(suffix): \(side.error ?? "unknown error")"
                            break
                        }
                    }
                } else {
                    readFailure = directMain.error ?? "unknown error"
                }
                let expectedSidecars = TrustdPaths.sidecarSuffixes.filter {
                    fm.fileExists(atPath: TrustdPaths.sidecarPath($0))
                }.count
                if mainData == nil || sidecarData.count != expectedSidecars {
                    // A protected owner/mode may need temporary ownership just
                    // to read; snapshotLive captures and restores metadata.
                    if vesper_has_sandbox_access(),
                       let snap = snapshotLive(requireCanonicalPath: requireCanonicalPath).snapshot {
                        mainData = snap.mainData
                        sidecarData = snap.sidecars
                        readFailure = nil
                        if let metaNote = restoreMetaOnly(snap) {
                            result.error = "metadata restore warning: \(metaNote)"
                        }
                    } else {
                        mainData = nil
                    }
                }
                if let mainData, hasSQLiteHeader(mainData) {
                    let inspect = inspectDatabase(mainData: mainData,
                                                  sidecars: sidecarData,
                                                  checkAdminMetadata: true)
                    if let error = inspect.error {
                        result.error = error
                    } else {
                        result.tableCount = inspect.tableCount
                        result.rowCount = inspect.rowCount
                        result.revocationRowCount = inspect.revocationRowCount
                        result.metadataRowCount = inspect.metadataRowCount
                        result.metadataValid = inspect.metadataValid
                        result.accessible = true
                        let noWrite = (st.st_mode & 0o222) == 0
                        let noSidecars = !result.walExists && !result.shmExists && !result.journalExists
                        result.validSanitized = inspect.revocationRowCount == 0 &&
                            inspect.metadataValid && noWrite && noSidecars &&
                            st.st_uid == getuid()
                    }
                } else if result.error == nil {
                    result.error = "read: \(readFailure ?? "unknown error")"
                }
            }
        }

        // OCSP response cache
        let ocsp = TrustdPaths.ocspMain
        var ost = stat()
        var ocspStatOK = lstat(ocsp, &ost) == 0
        let ocspStatErrno = ocspStatOK ? 0 : errno
        var ocspMeta: TrustdFileMeta?
        var prefetchedOCSP: Data?
        var prefetchedOCSPSidecars: [String: Data] = [:]
        if !ocspStatOK && (ocspStatErrno == EPERM || ocspStatErrno == EACCES) &&
            vesper_has_sandbox_access() {
            // Protected data-vault flags can hide even lstat() on the OCSP
            // cache. snapshotLive() clears them temporarily; read through it
            // so status remains accurate after a restore put the flags back.
            let live = snapshotLive(requireCanonicalPath: requireCanonicalPath)
            if let snap = live.snapshot {
                if let data = snap.ocspData {
                    ocspMeta = snap.metas[ocsp] ??
                        TrustdFileMeta(uid: getuid(), gid: getgid(),
                                       mode: 0o100444, flags: 0)
                    prefetchedOCSP = data
                    prefetchedOCSPSidecars = snap.ocspSidecars
                    ocspStatOK = true
                }
                if let metaNote = restoreMetaOnly(snap), result.error == nil {
                    result.error = "metadata restore warning: \(metaNote)"
                }
            }
        }
        if !ocspStatOK {
            if ocspStatErrno != ENOENT {
                result.ocspError = "stat failed: \(String(cString: strerror(ocspStatErrno)))"
            }
            result.ocspExists = false
            result.ocspSanitized = true
        } else {
            result.ocspExists = true
            if let meta = ocspMeta {
                result.ocspByteCount = Int64(prefetchedOCSP?.count ?? 0)
                result.ocspModeText = String(format: "0%o", Int(meta.mode & 0o7777))
                result.ocspOwnerText = "\(meta.uid):\(meta.gid)"
                result.ocspWalExists = prefetchedOCSPSidecars["-wal"] != nil
                result.ocspShmExists = prefetchedOCSPSidecars["-shm"] != nil
                result.ocspJournalExists = prefetchedOCSPSidecars["-journal"] != nil
            } else {
                result.ocspByteCount = Int64(ost.st_size)
                result.ocspModeText = String(format: "0%o", Int(ost.st_mode & 0o7777))
                result.ocspOwnerText = "\(ost.st_uid):\(ost.st_gid)"
                result.ocspWalExists = fm.fileExists(atPath: TrustdPaths.ocspSidecarPath("-wal"))
                result.ocspShmExists = fm.fileExists(atPath: TrustdPaths.ocspSidecarPath("-shm"))
                result.ocspJournalExists = fm.fileExists(atPath: TrustdPaths.ocspSidecarPath("-journal"))
            }
            if ocspMeta == nil, let problem = regularFileProblem(ocsp,
                                                requireCanonicalPath: requireCanonicalPath) {
                result.ocspError = problem
            } else {
                var ocspData: Data? = prefetchedOCSP
                var ocspSidecarData: [String: Data] = prefetchedOCSPSidecars
                var readFailure: String?
                if ocspData == nil {
                    let direct = readStatusData(ocsp)
                    if let data = direct.data {
                        ocspData = data
                        for suffix in TrustdPaths.sidecarSuffixes {
                            let src = TrustdPaths.ocspSidecarPath(suffix)
                            guard fm.fileExists(atPath: src) else { continue }
                            let side = readStatusData(src)
                            if let sideData = side.data {
                                ocspSidecarData[suffix] = sideData
                            } else {
                                readFailure = "read ocsp \(suffix): \(side.error ?? "unknown error")"
                                break
                            }
                        }
                    } else {
                        readFailure = direct.error ?? "unknown error"
                    }
                }
                let expectedSidecars = prefetchedOCSP != nil
                    ? prefetchedOCSPSidecars.count
                    : TrustdPaths.sidecarSuffixes.filter {
                        fm.fileExists(atPath: TrustdPaths.ocspSidecarPath($0))
                    }.count
                if ocspData == nil || ocspSidecarData.count != expectedSidecars {
                    if vesper_has_sandbox_access(),
                       let snap = snapshotLive(requireCanonicalPath: requireCanonicalPath).snapshot {
                        ocspData = snap.ocspData
                        ocspSidecarData = snap.ocspSidecars
                        readFailure = nil
                        if let metaNote = restoreMetaOnly(snap), result.error == nil {
                            result.error = "metadata restore warning: \(metaNote)"
                        }
                    } else {
                        ocspData = nil
                    }
                }
                if let ocspData, hasSQLiteHeader(ocspData) {
                    let inspect = inspectDatabase(mainData: ocspData,
                                                  sidecars: ocspSidecarData,
                                                  checkAdminMetadata: false)
                    if let error = inspect.error {
                        result.ocspError = error
                    } else {
                        result.ocspTableCount = inspect.tableCount
                        result.ocspRowCount = inspect.rowCount
                        result.ocspAccessible = true
                        let rawMode = ocspMeta.map { Int($0.mode) } ?? Int(ost.st_mode)
                        let rawOwner = ocspMeta.map { $0.uid } ?? ost.st_uid
                        let noWrite = (rawMode & 0o222) == 0
                        let noSidecars = !result.ocspWalExists && !result.ocspShmExists &&
                            !result.ocspJournalExists
                        result.ocspSanitized = inspect.rowCount == 0 &&
                            inspect.tableCount >= 2 && noWrite && noSidecars &&
                            rawOwner == getuid()
                    }
                } else if result.ocspError == nil {
                    result.ocspError = "read: \(readFailure ?? "unknown error")"
                }
            }
        }
        result.sanitized = result.error == nil && result.ocspError == nil &&
            result.validSanitized &&
            (!result.ocspExists || result.ocspSanitized)
        return result
    }

    // MARK: - Backup manifests

    private static func metaDictionary(_ meta: TrustdFileMeta) -> [String: Any] {
        [
            "uid": Int(meta.uid),
            "gid": Int(meta.gid),
            "mode": Int(meta.mode),
            "flags": Int(meta.flags)
        ]
    }

    private static func metaFrom(_ dict: [String: Any], prefix: String) -> TrustdFileMeta? {
        guard let uid = (dict[prefix + "Uid"] as? NSNumber)?.uint32Value,
              let gid = (dict[prefix + "Gid"] as? NSNumber)?.uint32Value,
              let mode = (dict[prefix + "Mode"] as? NSNumber)?.uint16Value,
              let flags = (dict[prefix + "Flags"] as? NSNumber)?.uint32Value else { return nil }
        return TrustdFileMeta(uid: uid, gid: gid, mode: mode, flags: flags)
    }

    private static func entryDictionary(path: String, file: String, data: Data,
                                        meta: TrustdFileMeta) -> [String: Any] {
        var dict = metaDictionary(meta)
        dict["path"] = path
        dict["file"] = file
        dict["sha256"] = sha256Hex(data)
        dict["byteCount"] = data.count
        return dict
    }

    private static func entryMeta(_ entry: [String: Any]) -> TrustdFileMeta? {
        guard let uid = (entry["uid"] as? NSNumber)?.uint32Value,
              let gid = (entry["gid"] as? NSNumber)?.uint32Value,
              let mode = (entry["mode"] as? NSNumber)?.uint16Value,
              let flags = (entry["flags"] as? NSNumber)?.uint32Value else { return nil }
        return TrustdFileMeta(uid: uid, gid: gid, mode: mode, flags: flags)
    }

    private static func writeSnapshotBackup(_ snapshot: TrustdSnapshot) -> (backup: TrustdBackup?, dir: URL?, error: String?) {
        let fm = FileManager.default
        let root = FileTools.backupFolder(for: "Trustd")
        guard let dir = FileTools.uniqueDirectory(in: root, stamp: FileTools.stamp()) else {
            return (nil, nil, "could not create Trustd backup folder")
        }
        var entries: [[String: Any]] = []
        func writeFile(path: String, data: Data) -> String? {
            let name = (path as NSString).lastPathComponent
            let dest = dir.appendingPathComponent(name)
            do {
                try data.write(to: dest, options: .atomic)
            } catch {
                return "\(name): \(error.localizedDescription)"
            }
            guard (try? FileTools.readRegularNoFollow(dest.path, maxBytes: maxBytes)) == data else {
                return "\(name): backup read-back did not verify"
            }
            let meta = snapshot.metas[path] ?? TrustdFileMeta(uid: 0, gid: 0, mode: 0o644, flags: 0)
            entries.append(entryDictionary(path: path, file: name, data: data, meta: meta))
            return nil
        }
        if let error = writeFile(path: TrustdPaths.main, data: snapshot.mainData) {
            try? fm.removeItem(at: dir)
            return (nil, nil, error)
        }
        for suffix in TrustdPaths.sidecarSuffixes {
            guard let data = snapshot.sidecars[suffix] else { continue }
            let path = TrustdPaths.sidecarPath(suffix)
            if let error = writeFile(path: path, data: data) {
                try? fm.removeItem(at: dir)
                return (nil, nil, error)
            }
        }
        if let ocspData = snapshot.ocspData {
            if let error = writeFile(path: TrustdPaths.ocspMain, data: ocspData) {
                try? fm.removeItem(at: dir)
                return (nil, nil, error)
            }
        }
        for suffix in TrustdPaths.sidecarSuffixes {
            guard let data = snapshot.ocspSidecars[suffix] else { continue }
            let path = TrustdPaths.ocspSidecarPath(suffix)
            if let error = writeFile(path: path, data: data) {
                try? fm.removeItem(at: dir)
                return (nil, nil, error)
            }
        }
        var manifest: [String: Any] = [
            "format": 2,
            "ocspTracked": true,
            "createdAt": Date(),
            "parentPath": TrustdPaths.directory,
            "entries": entries
        ]
        if let parent = snapshot.parentMeta {
            manifest["parentUid"] = Int(parent.uid)
            manifest["parentGid"] = Int(parent.gid)
            manifest["parentMode"] = Int(parent.mode)
            manifest["parentFlags"] = Int(parent.flags)
        }
        if let privateDir = snapshot.privateMeta {
            manifest["privateUid"] = Int(privateDir.uid)
            manifest["privateGid"] = Int(privateDir.gid)
            manifest["privateMode"] = Int(privateDir.mode)
            manifest["privateFlags"] = Int(privateDir.flags)
        }
        guard PropertyListSerialization.propertyList(manifest, isValidFor: .xml),
              let data = try? PropertyListSerialization.data(fromPropertyList: manifest, format: .xml, options: 0) else {
            try? fm.removeItem(at: dir)
            return (nil, nil, "could not serialize backup manifest")
        }
        let manifestURL = dir.appendingPathComponent("manifest.plist")
        do {
            try data.write(to: manifestURL, options: .atomic)
        } catch {
            try? fm.removeItem(at: dir)
            return (nil, nil, "could not write manifest: \(error.localizedDescription)")
        }
        guard let readBack = try? FileTools.readRegularNoFollow(manifestURL.path, maxBytes: 1_048_576),
              let parsed = try? PropertyListSerialization.propertyList(from: readBack, format: nil),
              let check = parsed as? [String: Any],
              let checkEntries = check["entries"] as? [[String: Any]],
              checkEntries.count == entries.count else {
            try? fm.removeItem(at: dir)
            return (nil, nil, "backup manifest verification failed")
        }
        let mainURL = dir.appendingPathComponent("valid.sqlite3")
        let backup = TrustdBackup(url: mainURL, byteCount: Int64(snapshot.mainData.count), verified: true)
        return (backup, dir, nil)
    }

    static func backupLiveDetailed() -> (backup: TrustdBackup?, error: String?) {
        serialized {
            _ = ensureSandboxAccess()
            // Keep the trustd window open through the metadata restore that
            // follows the read-only snapshot; restoring ownership needs the
            // redirected path too.
            let window = vesper_trustd_window_enter()
            defer { vesper_trustd_window_leave() }
            if window < 0 {
                let detail = vesper_trustd_window_error()
                return (nil, detail.isEmpty
                    ? "Could not open the trustd path window."
                    : "Could not open the trustd path window (\(detail)).")
            }
            let live = snapshotLive()
            guard let snapshot = live.snapshot else {
                return (nil, live.error ?? "trustd cache could not be read")
            }
            let written = writeSnapshotBackup(snapshot)
            let metaNote = restoreMetaOnly(snapshot)
            if let error = written.error {
                return (nil, metaNote.map { "\(error); metadata restore: \($0)" } ?? error)
            }
            return (written.backup, metaNote.map { "file metadata was not restored: \($0)" })
        }
    }

    static func listBackups() -> [TrustdBackup] {
        serialized {
            let fm = FileManager.default
            let root = FileTools.backupFolder(for: "Trustd")
            guard let dirs = try? fm.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ) else { return [] }
            return dirs
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .compactMap { dir -> TrustdBackup? in
                    let main = dir.appendingPathComponent("valid.sqlite3")
                    var st = stat()
                    guard lstat(main.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
                    var verified = false
                    if let manifest = readManifest(in: dir),
                       manifest.entries.contains(where: { $0.path == TrustdPaths.main }) {
                        verified = manifest.entries.allSatisfy { entry in
                            let url = dir.appendingPathComponent(entry.file)
                            guard let data = try? FileTools.readRegularNoFollow(
                                url.path, maxBytes: maxBytes) else { return false }
                            return sha256Hex(data) == entry.sha256
                        }
                    }
                    return TrustdBackup(url: main, byteCount: Int64(st.st_size), verified: verified)
                }
                .sorted { $0.name > $1.name }
        }
    }

    private struct ManifestEntry {
        let path: String
        let file: String
        let sha256: String
        let meta: TrustdFileMeta
    }

    private static func validRegularMeta(_ meta: TrustdFileMeta) -> Bool {
        let m = mode_t(meta.mode)
        return (m & S_IFMT) == S_IFREG && (m & 0o6000) == 0
    }

    private static func validDirectoryMeta(_ meta: TrustdFileMeta) -> Bool {
        let m = mode_t(meta.mode)
        return (m & S_IFMT) == S_IFDIR && (m & 0o6000) == 0 && (m & 0o0022) == 0
    }

    private static func validPrivateDirectoryMeta(_ meta: TrustdFileMeta) -> Bool {
        let m = mode_t(meta.mode)
        // trustd creates /private/var/protected/trustd/private with 0777.
        return (m & S_IFMT) == S_IFDIR && (m & 0o6000) == 0
    }

    private struct BackupManifest {
        let entries: [ManifestEntry]
        let parentMeta: TrustdFileMeta?
        let privateMeta: TrustdFileMeta?
        /// Old format-1 backups captured only the CRLite store. Their lack of
        /// OCSP entries must not be read as "the OCSP cache was absent".
        let tracksOCSP: Bool
    }

    private static func readManifest(in dir: URL) -> BackupManifest? {
        let url = dir.appendingPathComponent("manifest.plist")
        guard let data = try? FileTools.readRegularNoFollow(url.path, maxBytes: 1_048_576),
              let parsed = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = parsed as? [String: Any],
              let rawEntries = dict["entries"] as? [[String: Any]] else { return nil }
        var entries: [ManifestEntry] = []
        var seen = Set<String>()
        for raw in rawEntries {
            guard let rawPath = raw["path"] as? String,
                  let file = raw["file"] as? String,
                  let sha = raw["sha256"] as? String,
                  let meta = entryMeta(raw),
                  validRegularMeta(meta) else {
                return nil
            }
            let path = TrustdPaths.canonical(rawPath)
            guard TrustdPaths.allPaths.contains(path),
                  file == (path as NSString).lastPathComponent,
                  file != "." && file != ".." && !file.contains("/"),
                  seen.insert(path).inserted else {
                return nil
            }
            entries.append(ManifestEntry(path: path, file: file, sha256: sha, meta: meta))
        }
        guard !entries.isEmpty else { return nil }
        var parentMeta: TrustdFileMeta?
        let parentKeys = ["parentUid", "parentGid", "parentMode", "parentFlags"]
        let present = parentKeys.filter { dict[$0] != nil }
        if !present.isEmpty {
            guard present.count == parentKeys.count,
                  let uid = (dict["parentUid"] as? NSNumber)?.uint32Value,
                  let gid = (dict["parentGid"] as? NSNumber)?.uint32Value,
                  let mode = (dict["parentMode"] as? NSNumber)?.uint16Value,
                  let flags = (dict["parentFlags"] as? NSNumber)?.uint32Value,
                  validDirectoryMeta(TrustdFileMeta(uid: uid, gid: gid, mode: mode, flags: flags)) else {
                return nil
            }
            parentMeta = TrustdFileMeta(uid: uid, gid: gid, mode: mode, flags: flags)
        }
        var privateMeta: TrustdFileMeta?
        let privateKeys = ["privateUid", "privateGid", "privateMode", "privateFlags"]
        let privatePresent = privateKeys.filter { dict[$0] != nil }
        if !privatePresent.isEmpty {
            guard privatePresent.count == privateKeys.count,
                  let uid = (dict["privateUid"] as? NSNumber)?.uint32Value,
                  let gid = (dict["privateGid"] as? NSNumber)?.uint32Value,
                  let mode = (dict["privateMode"] as? NSNumber)?.uint16Value,
                  let flags = (dict["privateFlags"] as? NSNumber)?.uint32Value,
                  validPrivateDirectoryMeta(TrustdFileMeta(uid: uid, gid: gid, mode: mode, flags: flags)) else {
                return nil
            }
            privateMeta = TrustdFileMeta(uid: uid, gid: gid, mode: mode, flags: flags)
        }
        let format = (dict["format"] as? NSNumber)?.intValue ?? 1
        let tracksOCSP = format >= 2 ||
            (dict["ocspTracked"] as? Bool) == true
        return BackupManifest(entries: entries, parentMeta: parentMeta,
                              privateMeta: privateMeta,
                              tracksOCSP: tracksOCSP)
    }

    // MARK: - Sanitized database builder

    /// Builds the CRLite tombstone: every revocation table is emptied, but
    /// the admin metadata trustd uses to decide the database is current is
    /// preserved/repaired. Without that metadata trustd treats the database
    /// as stale generation 4 and may restore the system CRLite snapshot or
    /// force a replacement on the next launch.
    static func buildSanitizedData(from snapshot: TrustdSnapshot) -> (data: Data?, error: String?) {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vesper-trustd-build-\(UUID().uuidString)", isDirectory: true)
        guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else {
            return (nil, "could not create temporary build folder")
        }
        defer { try? fm.removeItem(at: dir) }
        let tmp = dir.appendingPathComponent("valid.sqlite3").path
        guard fm.createFile(atPath: tmp, contents: snapshot.mainData,
                            attributes: [.posixPermissions: 0o600]) else {
            return (nil, "could not write temporary database")
        }
        for (suffix, data) in snapshot.sidecars {
            guard TrustdPaths.sidecarSuffixes.contains(suffix) else { continue }
            _ = fm.createFile(atPath: tmp + suffix, contents: data,
                              attributes: [.posixPermissions: 0o600])
        }
        let opened = MisDBSQL.openChecked(tmp, readonly: false, createIfMissing: true, busyMS: 3000)
        guard let db = opened.0 else {
            return (nil, "open failed: \(opened.1 ?? "unknown error")")
        }
        var closed = false
        defer { if !closed { sqlite3_close(db) } }
        let integrity = MisDBSQL.queryStrings(db, "PRAGMA integrity_check")
        guard integrity.error == nil, integrity.values == ["ok"] else {
            return (nil, "integrity_check failed: \(integrity.error ?? integrity.values.joined(separator: "; "))")
        }
        _ = MisDBSQL.exec(db, "PRAGMA foreign_keys=OFF;")
        let initialTables = tableNames(db)
        guard initialTables.error == nil else {
            return (nil, "schema read failed: \(initialTables.error ?? "unknown error")")
        }
        if !initialTables.names.contains(adminTable) {
            if let err = MisDBSQL.exec(db,
                "CREATE TABLE IF NOT EXISTS admin(key TEXT PRIMARY KEY NOT NULL, ival INTEGER NOT NULL, value BLOB);") {
                return (nil, "could not create admin metadata table: \(err)")
            }
        }
        let tables = tableNames(db)
        guard tables.error == nil else {
            return (nil, "schema read failed: \(tables.error ?? "unknown error")")
        }
        // Empty every table except admin. This removes issuers, groups,
        // serials, hashes, dates and any future revocation payload tables
        // without discarding the original schema.
        for table in tables.names where table != adminTable {
            let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
            if let err = MisDBSQL.exec(db, "DELETE FROM \"\(escaped)\";") {
                return (nil, "could not clear \(table): \(err)")
            }
        }

        let asset = systemSnapshotInfo()
        let versionWanted = max(Int64(1), asset.version ?? 1)
        let versionNow = adminInt(db, key: "version")
        if let err = versionNow.error { return (nil, "could not read version metadata: \(err)") }
        if !versionNow.exists || versionNow.value <= 0 || versionNow.value < versionWanted {
            if let err = setAdminInt(db, key: "version", value: versionWanted) {
                return (nil, "could not set version metadata: \(err)")
            }
        }
        let generationWanted = max(defaultGeneration, asset.generation ?? 0)
        let generationNow = adminInt(db, key: "generation")
        if let err = generationNow.error { return (nil, "could not read generation metadata: \(err)") }
        if !generationNow.exists || generationNow.value <= 0 || generationNow.value < generationWanted {
            if let err = setAdminInt(db, key: "generation", value: generationWanted) {
                return (nil, "could not set generation metadata: \(err)")
            }
        }
        let schemaNow = adminInt(db, key: "db_version")
        if let err = schemaNow.error { return (nil, "could not read db_version metadata: \(err)") }
        if !schemaNow.exists || schemaNow.value < minSchemaVersion {
            // Older databases need the same additive schema migration trustd
            // applies before it can use a current-version database.
            if let err = ensureRevocationSchema(db) {
                return (nil, "could not upgrade revocation schema: \(err)")
            }
            if let err = setAdminInt(db, key: "db_version", value: minSchemaVersion) {
                return (nil, "could not set db_version metadata: \(err)")
            }
        }
        let formatNow = adminInt(db, key: "db_format")
        if let err = formatNow.error { return (nil, "could not read db_format metadata: \(err)") }
        if !formatNow.exists || formatNow.value < minUpdateFormat {
            if let err = setAdminInt(db, key: "db_format", value: minUpdateFormat) {
                return (nil, "could not set db_format metadata: \(err)")
            }
        }
        let sourceNow = adminBlobData(db, key: "db_source")
        if let err = sourceNow.error { return (nil, "could not read db_source metadata: \(err)") }
        var sourceValid = false
        if sourceNow.exists, let data = sourceNow.data, !data.isEmpty,
           let text = String(data: data, encoding: .utf8),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sourceValid = true
        }
        if !sourceValid {
            if let err = setAdminTextBlob(db, key: "db_source", value: defaultUpdateSource) {
                return (nil, "could not set db_source metadata: \(err)")
            }
        }
        let intervalNow = adminInt(db, key: "interval")
        if let err = intervalNow.error { return (nil, "could not read interval metadata: \(err)") }
        if !intervalNow.exists || intervalNow.value <= 0 {
            if let err = setAdminInt(db, key: "interval", value: 10_800) {
                return (nil, "could not set interval metadata: \(err)")
            }
        }
        // Delay the next update check instead of triggering one immediately
        // after the clear; trustd clamps this to its preferred interval.
        let checkAgain = CFAbsoluteTimeGetCurrent() + 7 * 24 * 60 * 60
        if let err = setAdminTimeBlob(db, key: "check_again", value: checkAgain) {
            return (nil, "could not set check_again metadata: \(err)")
        }
        // The old digest describes the revoked rows that are being removed.
        // Leaving it behind can make a later update verification fail.
        if let err = deleteAdminKey(db, key: "db_hash") {
            return (nil, "could not remove stale db_hash metadata: \(err)")
        }
        if let problem = adminMetadataProblem(db) {
            return (nil, "admin metadata is incomplete: \(problem)")
        }
        if let err = MisDBSQL.exec(db, "VACUUM;") {
            return (nil, "VACUUM failed: \(err)")
        }
        let wal = MisDBSQL.queryText(db, "PRAGMA journal_mode=WAL;")
        guard wal.error == nil, wal.value?.lowercased() == "wal" else {
            return (nil, "could not set WAL mode: \(wal.error ?? "unexpected mode \(wal.value ?? "nil")")")
        }
        var logFrames: Int32 = 0
        var ckptFrames: Int32 = 0
        let ckptRC = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, &logFrames, &ckptFrames)
        guard ckptRC == SQLITE_OK else {
            return (nil, "WAL checkpoint failed: \(MisDBSQL.lastError(db)) (\(ckptRC))")
        }
        let closeRC = sqlite3_close(db)
        closed = closeRC == SQLITE_OK
        guard closeRC == SQLITE_OK else {
            return (nil, "could not close sanitized copy (SQLite \(closeRC))")
        }
        for suffix in TrustdPaths.sidecarSuffixes {
            let side = tmp + suffix
            if fm.fileExists(atPath: side) {
                do {
                    try fm.removeItem(atPath: side)
                } catch {
                    return (nil, "could not remove temporary \(suffix): \(error.localizedDescription)")
                }
            }
        }
        // Verify the standalone main file (no sidecars) opens cleanly, has no
        // revocation rows, and keeps valid admin metadata. immutable=1 makes
        // the read independent of WAL sidecars and directory write permission,
        // matching trustd's read-only open of the installed 0444 tombstone.
        let verifyURI = "file:" + tmp + "?immutable=1"
        var verifyHandle: OpaquePointer?
        let openRC = sqlite3_open_v2(verifyURI, &verifyHandle,
                                     SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX, nil)
        guard openRC == SQLITE_OK, let verifyDB = verifyHandle else {
            let msg = MisDBSQL.lastError(verifyHandle)
            if let verifyHandle { sqlite3_close(verifyHandle) }
            return (nil, "sanitized copy did not reopen: \(msg)")
        }
        defer { sqlite3_close(verifyDB) }
        let verifyCheck = MisDBSQL.queryStrings(verifyDB, "PRAGMA integrity_check")
        guard verifyCheck.error == nil, verifyCheck.values == ["ok"] else {
            return (nil, "sanitized copy integrity check failed: \(verifyCheck.error ?? verifyCheck.values.joined(separator: "; "))")
        }
        let verifyTables = tableNames(verifyDB)
        guard verifyTables.error == nil else {
            return (nil, "sanitized copy schema read failed: \(verifyTables.error ?? "unknown error")")
        }
        guard verifyTables.names.contains(adminTable) else {
            return (nil, "sanitized copy is missing admin metadata")
        }
        for table in verifyTables.names where table != adminTable {
            let count = tableRowCount(verifyDB, table: table)
            if let err = count.error {
                return (nil, "sanitized copy count failed for \(table): \(err)")
            }
            if let rows = count.count, rows != 0 {
                return (nil, "sanitized copy still has \(rows) row(s) in \(table)")
            }
            if count.count == nil {
                return (nil, "sanitized copy count returned no row for \(table)")
            }
        }
        if let problem = adminMetadataProblem(verifyDB) {
            return (nil, "sanitized copy metadata failed verification: \(problem)")
        }
        guard let data = try? FileTools.readRegularNoFollow(tmp, maxBytes: maxBytes),
              hasSQLiteHeader(data) else {
            return (nil, "could not read sanitized database")
        }
        return (data, nil)
    }

    /// Builds the OCSP cache tombstone (same schema, zero rows). trustd keeps
    /// revoked OCSP responses past expiry, so this store must be cleared too.
    /// Returns (nil, nil) when no OCSP cache existed.
    static func buildSanitizedOCSPData(from snapshot: TrustdSnapshot) -> (data: Data?, error: String?) {
        guard let original = snapshot.ocspData else { return (nil, nil) }
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vesper-trustd-ocsp-\(UUID().uuidString)", isDirectory: true)
        guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else {
            return (nil, "could not create temporary build folder")
        }
        defer { try? fm.removeItem(at: dir) }
        let tmp = dir.appendingPathComponent("ocspcache.sqlite3").path
        guard fm.createFile(atPath: tmp, contents: original,
                            attributes: [.posixPermissions: 0o600]) else {
            return (nil, "could not write temporary OCSP database")
        }
        for (suffix, data) in snapshot.ocspSidecars {
            guard TrustdPaths.sidecarSuffixes.contains(suffix) else { continue }
            _ = fm.createFile(atPath: tmp + suffix, contents: data,
                              attributes: [.posixPermissions: 0o600])
        }
        let opened = MisDBSQL.openChecked(tmp, readonly: false, createIfMissing: true, busyMS: 3000)
        guard let db = opened.0 else {
            return (nil, "OCSP open failed: \(opened.1 ?? "unknown error")")
        }
        var closed = false
        defer { if !closed { sqlite3_close(db) } }
        let integrity = MisDBSQL.queryStrings(db, "PRAGMA integrity_check")
        guard integrity.error == nil, integrity.values == ["ok"] else {
            return (nil, "OCSP integrity_check failed: \(integrity.error ?? integrity.values.joined(separator: "; "))")
        }
        _ = MisDBSQL.exec(db, "PRAGMA foreign_keys=OFF;")
        if let err = ensureOCPPSchema(db) {
            return (nil, "could not verify OCSP schema: \(err)")
        }
        let tables = tableNames(db)
        guard tables.error == nil else {
            return (nil, "OCSP schema read failed: \(tables.error ?? "unknown error")")
        }
        for table in tables.names {
            let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
            if let err = MisDBSQL.exec(db, "DELETE FROM \"\(escaped)\";") {
                return (nil, "could not clear OCSP table \(table): \(err)")
            }
        }
        if let err = MisDBSQL.exec(db, "VACUUM;") {
            return (nil, "OCSP VACUUM failed: \(err)")
        }
        let wal = MisDBSQL.queryText(db, "PRAGMA journal_mode=WAL;")
        guard wal.error == nil, wal.value?.lowercased() == "wal" else {
            return (nil, "could not set OCSP WAL mode: \(wal.error ?? "unexpected mode \(wal.value ?? "nil")")")
        }
        var logFrames: Int32 = 0
        var ckptFrames: Int32 = 0
        let ckptRC = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, &logFrames, &ckptFrames)
        guard ckptRC == SQLITE_OK else {
            return (nil, "OCSP WAL checkpoint failed: \(MisDBSQL.lastError(db)) (\(ckptRC))")
        }
        let closeRC = sqlite3_close(db)
        closed = closeRC == SQLITE_OK
        guard closeRC == SQLITE_OK else {
            return (nil, "could not close sanitized OCSP copy (SQLite \(closeRC))")
        }
        for suffix in TrustdPaths.sidecarSuffixes {
            let side = tmp + suffix
            if fm.fileExists(atPath: side) {
                try? fm.removeItem(atPath: side)
            }
        }
        let verifyURI = "file:" + tmp + "?immutable=1"
        var verifyHandle: OpaquePointer?
        let openRC = sqlite3_open_v2(verifyURI, &verifyHandle,
                                     SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX, nil)
        guard openRC == SQLITE_OK, let verifyDB = verifyHandle else {
            let msg = MisDBSQL.lastError(verifyHandle)
            if let verifyHandle { sqlite3_close(verifyHandle) }
            return (nil, "sanitized OCSP copy did not reopen: \(msg)")
        }
        defer { sqlite3_close(verifyDB) }
        let verifyCheck = MisDBSQL.queryStrings(verifyDB, "PRAGMA integrity_check")
        guard verifyCheck.error == nil, verifyCheck.values == ["ok"] else {
            return (nil, "sanitized OCSP integrity check failed: \(verifyCheck.error ?? verifyCheck.values.joined(separator: "; "))")
        }
        let verifyTables = tableNames(verifyDB)
        guard verifyTables.error == nil, verifyTables.names.count >= 2 else {
            return (nil, "sanitized OCSP schema verification failed")
        }
        for table in verifyTables.names {
            let count = tableRowCount(verifyDB, table: table)
            if let err = count.error {
                return (nil, "sanitized OCSP count failed for \(table): \(err)")
            }
            if let rows = count.count, rows != 0 {
                return (nil, "sanitized OCSP copy still has \(rows) row(s) in \(table)")
            }
            if count.count == nil {
                return (nil, "sanitized OCSP count returned no row for \(table)")
            }
        }
        guard let data = try? FileTools.readRegularNoFollow(tmp, maxBytes: maxBytes),
              hasSQLiteHeader(data) else {
            return (nil, "could not read sanitized OCSP database")
        }
        return (data, nil)
    }

    // MARK: - Metadata / ownership restore

    static func applyMeta(_ path: String, _ meta: TrustdFileMeta) -> String? {
        var st = stat()
        if lstat(path, &st) != 0 {
            let code = errno
            if code == EPERM || code == EACCES {
                // The desired flags may be the only thing left to restore; try
                // the kernel write before declaring the path missing.
                if !vesper_set_apfs_flags(path, meta.flags) {
                    let msg = vesper_flags_error()
                    return msg.isEmpty ? "\(path) is missing" : "\(path): \(msg)"
                }
                if lstat(path, &st) != 0 {
                    if errno == EPERM || errno == EACCES {
                        // Blocking flags restored; further metadata operations
                        // would be denied by design.
                        return nil
                    }
                    return "\(path) is missing"
                }
            } else {
                return "\(path) is missing"
            }
        }
        let wantedMode = mode_t(meta.mode & 0o7777)
        if (st.st_mode & 0o7777) != wantedMode {
            if chmod(path, wantedMode) != 0 {
                return "chmod \(path): \(String(cString: strerror(errno)))"
            }
        }
        if st.st_uid != uid_t(meta.uid) || st.st_gid != gid_t(meta.gid) {
            guard vesper_has_sandbox_access() else {
                return "sandbox access is not live to restore \(path) ownership"
            }
            let rc = vesper_restore_ownership([path], uid_t(meta.uid), gid_t(meta.gid))
            let bridgeError = vesper_ownership_error()
            guard lstat(path, &st) == 0 else { return "\(path) disappeared after ownership restore" }
            if rc < 0 || st.st_uid != uid_t(meta.uid) || st.st_gid != gid_t(meta.gid) {
                return bridgeError.isEmpty ? "ownership restore failed for \(path)" : bridgeError
            }
        }
        // Apply flags last: once data-vault flags are restored, lstat() and
        // other metadata operations on the inode may be denied again.
        var needFlags = true
        if lstat(path, &st) == 0 && st.st_flags == meta.flags {
            needFlags = false
        }
        if needFlags {
            var lchflagsFailed = true
            if lstat(path, &st) == 0 {
                lchflagsFailed = lchflags(path, meta.flags) != 0
            }
            if lchflagsFailed {
                if !vesper_set_apfs_flags(path, meta.flags) {
                    let msg = vesper_flags_error()
                    return "flags \(path): \(msg.isEmpty ? "APFS flag restore failed" : msg)"
                }
            }
        }
        return nil
    }

    static func restoreParentMeta(_ meta: TrustdFileMeta?) -> String? {
        guard let meta else { return nil }
        return applyMeta(TrustdPaths.directory, meta)
    }

    static func restorePrivateMeta(_ meta: TrustdFileMeta?) -> String? {
        guard let meta else { return nil }
        return applyMeta(TrustdPaths.privateDirectory, meta)
    }

    /// Put ownership, mode and flags back after a read-only snapshot that may
    /// have had to take temporary ownership of an unreadable protected file.
    static func restoreMetaOnly(_ snapshot: TrustdSnapshot) -> String? {
        var errors: [String] = []
        for (path, meta) in snapshot.metas {
            if let err = applyMeta(path, meta) { errors.append(err) }
        }
        if let err = restorePrivateMeta(snapshot.privateMeta) { errors.append(err) }
        if let err = restoreParentMeta(snapshot.parentMeta) { errors.append(err) }
        return errors.isEmpty ? nil : errors.joined(separator: "; ")
    }

    // MARK: - Rollback helper

    /// Move an existing entry aside to a hidden sibling in the same directory
    /// when lstat on its protected path is denied, or unlink it directly if
    /// rename is not available. Keeping the hidden name in the same directory
    /// avoids EXDEV and any filename-specific sandbox denial. The caller owns
    /// the returned parked path and must remove or restore it after the
    /// replacement succeeds or fails.
    static func parkBlockedFile(_ path: String) -> (path: String?, error: String?) {
        let aside = sameDirectoryStagePath(path)
        if rename(path, aside) == 0 {
            return (aside, nil)
        }
        let renameCode = errno
        if unlink(path) == 0 || errno == ENOENT {
            return (nil, nil)
        }
        let unlinkCode = errno
        return (nil, "move aside failed: \(String(cString: strerror(renameCode))); unlink failed: \(String(cString: strerror(unlinkCode)))")
    }

    static func discardParkedFile(_ path: String) -> String? {
        if unlink(path) == 0 || errno == ENOENT { return nil }
        var st = stat()
        if lstat(path, &st) != 0 {
            let code = errno
            if code == ENOENT { return nil }
            return "remove \(path): \(String(cString: strerror(code)))"
        }
        return FileTools.removeItem(atPath: path)
    }

    static func removePathEvenIfStatBlocked(_ path: String) -> String? {
        var st = stat()
        if lstat(path, &st) == 0 {
            return FileTools.removeItem(atPath: path)
        }
        let code = errno
        if code == ENOENT { return nil }
        // The entry exists but even lstat is denied. Move it out of the
        // protected directory, then unlink the accessible copy.
        let parked = parkBlockedFile(path)
        if let aside = parked.path {
            if let error = discardParkedFile(aside) {
                return "remove parked \(path): \(error)"
            }
            return nil
        }
        if let error = parked.error { return "\(path): \(error)" }
        return nil
    }

    /// Install a fresh inode instead of overwriting the existing one.
    /// trustd's live valid.sqlite3 carries protected APFS flags (for example
    /// UF_DATAVAULT) that make open(O_WRONLY) fail with EPERM even after the
    /// file is mobile-owned and mode 0600. Unlinking it and creating a new
    /// ordinary file in the now-writable trustd directory bypasses those
    /// inode flags, matching the reference tombstone workflow.
    static func replaceFile(path: String, data: Data, mode: mode_t) -> String? {
        var st = stat()
        if lstat(path, &st) == 0 {
            if let err = FileTools.removeItem(atPath: path) {
                return err
            }
            return FileTools.overwriteInPlace(path: path, data: data,
                                              createIfMissing: true,
                                              mode: mode)
        }
        if errno == ENOENT {
            return FileTools.overwriteInPlace(path: path, data: data,
                                              createIfMissing: true,
                                              mode: mode)
        }
        // lstat is blocked (for example on the protected OCSP inode). Build
        // the replacement under a hidden sibling name in the same directory,
        // then install it by rename so the protected name is never opened or
        // written directly.
        let staged = sameDirectoryStagePath(path)
        if let err = FileTools.overwriteInPlace(path: staged, data: data,
                                                createIfMissing: true,
                                                mode: mode) {
            _ = discardParkedFile(staged)
            return "stage replacement: \(err)"
        }
        if chmod(staged, mode) != 0 {
            let code = errno
            _ = discardParkedFile(staged)
            return "chmod staged replacement: \(String(cString: strerror(code)))"
        }
        if rename(staged, path) == 0 {
            return nil
        }
        let directCode = errno
        let moved = parkBlockedFile(path)
        if let moveError = moved.error {
            _ = discardParkedFile(staged)
            return "replace \(path): \(String(cString: strerror(directCode))); \(moveError)"
        }
        if rename(staged, path) != 0 {
            let installCode = errno
            _ = discardParkedFile(staged)
            if let parked = moved.path, rename(parked, path) != 0 {
                let restoreCode = errno
                return "install replacement: \(String(cString: strerror(installCode))); could not restore original: \(String(cString: strerror(restoreCode)))"
            }
            return "install replacement: \(String(cString: strerror(installCode)))"
        }
        if let parked = moved.path { _ = discardParkedFile(parked) }
        return nil
    }

    static func restoreSnapshotFiles(_ snapshot: TrustdSnapshot) -> String? {
        // Restored snapshot metadata can include protected data-vault flags;
        // clear them before attempting replacement so rollback can still
        // unlink/rename the inodes.
        let blockCandidates = Array(snapshot.metas.keys) +
            [TrustdPaths.ocspMain] + TrustdPaths.ocspPaths
        if !blockCandidates.isEmpty {
            _ = clearBlockingFlags(paths: blockCandidates)
        }
        var writableItems = TrustdPaths.allPaths.filter { path in
            var st = stat()
            return lstat(path, &st) == 0
        }
        for dir in [TrustdPaths.directory, TrustdPaths.privateDirectory] {
            var st = stat()
            if lstat(dir, &st) == 0 { writableItems.append(dir) }
        }
        _ = FileTools.makeWritable(items: writableItems, parent: TrustdPaths.directory,
                                   forceItems: true, forceParent: true)
        var errors: [String] = []
        func restoreData(path: String, data: Data, suffix: String) {
            var st = stat()
            let statRC = lstat(path, &st)
            if statRC == 0 {
                // When the original inode still holds exactly the snapshot
                // bytes (for example clear failed at unlink), leave it in
                // place: rollback only needs to restore metadata and must not
                // repeat an unlink that the sandbox may still deny.
                if let current = try? FileTools.readRegularNoFollow(path, maxBytes: maxBytes),
                   current == data {
                    return
                }
                if let err = FileTools.overwriteInPlace(path: path, data: data,
                                                        createIfMissing: false, mode: 0o644) {
                    if let replaceErr = replaceFile(path: path, data: data, mode: 0o644) {
                        errors.append("\(suffix): \(err); replacement failed: \(replaceErr)")
                    }
                }
            } else if errno == ENOENT {
                if let err = FileTools.overwriteInPlace(path: path, data: data,
                                                        createIfMissing: true, mode: 0o644) {
                    errors.append("\(suffix): \(err)")
                }
            } else if let err = replaceFile(path: path, data: data, mode: 0o644) {
                errors.append("\(suffix): \(err)")
            }
        }
        func removeIfPresent(path: String, label: String) {
            if let err = removePathEvenIfStatBlocked(path) {
                errors.append("\(label) remove: \(err)")
            }
        }
        restoreData(path: TrustdPaths.main, data: snapshot.mainData,
                    suffix: "valid.sqlite3")
        for suffix in TrustdPaths.sidecarSuffixes {
            let path = TrustdPaths.sidecarPath(suffix)
            if let data = snapshot.sidecars[suffix] {
                restoreData(path: path, data: data, suffix: suffix)
            } else {
                removeIfPresent(path: path, label: "valid \(suffix)")
            }
        }
        if let ocspData = snapshot.ocspData {
            restoreData(path: TrustdPaths.ocspMain, data: ocspData,
                        suffix: "ocspcache.sqlite3")
            for suffix in TrustdPaths.sidecarSuffixes {
                let path = TrustdPaths.ocspSidecarPath(suffix)
                if let data = snapshot.ocspSidecars[suffix] {
                    restoreData(path: path, data: data, suffix: "ocsp \(suffix)")
                } else {
                    removeIfPresent(path: path, label: "ocsp \(suffix)")
                }
            }
        } else {
            removeIfPresent(path: TrustdPaths.ocspMain, label: "ocspcache.sqlite3")
            for suffix in TrustdPaths.sidecarSuffixes {
                removeIfPresent(path: TrustdPaths.ocspSidecarPath(suffix),
                                label: "ocsp \(suffix)")
            }
        }
        for (path, meta) in snapshot.metas {
            if let err = applyMeta(path, meta) {
                errors.append(err)
            }
        }
        // Restore the child directory first: restoring a restrictive mode on
        // trustd before private can block traversal to private.
        if let err = restorePrivateMeta(snapshot.privateMeta) {
            errors.append(err)
        }
        if let err = restoreParentMeta(snapshot.parentMeta) {
            errors.append(err)
        }
        return errors.isEmpty ? nil : errors.joined(separator: "; ")
    }

    // MARK: - Clear

    static func clear() -> (ok: Bool, message: String) {
        serialized {
            _ = ensureSandboxAccess()
            let window = vesper_trustd_window_enter()
            defer { vesper_trustd_window_leave() }
            if window < 0 {
                let detail = vesper_trustd_window_error()
                let message = detail.isEmpty
                    ? "Could not open the trustd path window; nothing was changed."
                    : "Could not open the trustd path window (\(detail)); nothing was changed."
                return (false, message)
            }
            let live = snapshotLive()
            guard let snapshot = live.snapshot else {
                var message = live.error ?? "trustd cache was not found or could not be read."
                vesper_note("trustd snapshot failed: \(message)")
                if message.contains("not permitted") || message.contains("flags:") || message.contains("protected flags") || message.contains("errno") {
                    message += " [sandbox: \(vesper_sandbox_probe_summary())]"
                }
                return (false, message)
            }
            let built = buildSanitizedData(from: snapshot)
            guard let sanitized = built.data else {
                let metaNote = restoreMetaOnly(snapshot)
                var message = "Could not build a sanitized trustd database (\(built.error ?? "unknown error")); no live database was changed."
                if let metaNote { message += " Metadata restore warning: \(metaNote)." }
                return (false, message)
            }
            let builtOCSP = buildSanitizedOCSPData(from: snapshot)
            let sanitizedOCSP: Data?
            if snapshot.ocspData != nil {
                guard let data = builtOCSP.data else {
                    let metaNote = restoreMetaOnly(snapshot)
                    var message = "Could not build a sanitized OCSP cache (\(builtOCSP.error ?? "unknown error")); no live file was changed."
                    if let metaNote { message += " Metadata restore warning: \(metaNote)." }
                    return (false, message)
                }
                sanitizedOCSP = data
            } else {
                sanitizedOCSP = nil
            }
            let backupResult = writeSnapshotBackup(snapshot)
            guard let backup = backupResult.backup, let backupDir = backupResult.dir else {
                let metaNote = restoreMetaOnly(snapshot)
                var message = "Could not create a verified trustd backup (\(backupResult.error ?? "unknown error")); no live database was changed."
                if let metaNote { message += " Metadata restore warning: \(metaNote)." }
                return (false, message)
            }
            var writableItems = TrustdPaths.allPaths.filter { path in
                var st = stat()
                return lstat(path, &st) == 0
            }
            for dir in [TrustdPaths.directory, TrustdPaths.privateDirectory] {
                var st = stat()
                if lstat(dir, &st) == 0 { writableItems.append(dir) }
            }
            let ownNote = FileTools.makeWritable(items: writableItems,
                                                 parent: TrustdPaths.directory,
                                                 forceItems: true, forceParent: true)
            var failure: String?
            if let err = replaceFile(path: TrustdPaths.main, data: sanitized,
                                     mode: 0o444) {
                failure = "write valid.sqlite3: \(err)"
            } else if chmod(TrustdPaths.main, 0o444) != 0 {
                failure = "chmod valid.sqlite3: \(String(cString: strerror(errno)))"
            } else {
                for suffix in TrustdPaths.sidecarSuffixes {
                    let path = TrustdPaths.sidecarPath(suffix)
                    if let err = removePathEvenIfStatBlocked(path) {
                        failure = "remove valid \(suffix): \(err)"
                        break
                    }
                }
            }
            if failure == nil {
                if let sanitizedOCSP {
                    if let err = replaceFile(path: TrustdPaths.ocspMain,
                                             data: sanitizedOCSP, mode: 0o444) {
                        failure = "write ocspcache.sqlite3: \(err)"
                    } else {
                        // A new file created inside the data-vault private/
                        // directory can inherit UF_DATAVAULT/SF_RESTRICTED.
                        // Clear them on the fresh mobile-owned tombstone so
                        // the post-write verification and the app can read it.
                        let clearedTombstone = clearBlockingFlags(
                            paths: [TrustdPaths.ocspMain] + TrustdPaths.sidecarSuffixes.map { TrustdPaths.ocspSidecarPath($0) })
                        if clearedTombstone.metas == nil {
                            failure = "clear protected flags on ocspcache.sqlite3 tombstone: \(clearedTombstone.error ?? "unknown error")"
                        } else if chmod(TrustdPaths.ocspMain, 0o444) != 0 {
                            failure = "chmod ocspcache.sqlite3: \(String(cString: strerror(errno)))"
                        }
                    }
                }
                if failure == nil {
                    for suffix in TrustdPaths.sidecarSuffixes {
                        let path = TrustdPaths.ocspSidecarPath(suffix)
                        if let err = removePathEvenIfStatBlocked(path) {
                            failure = "remove ocsp \(suffix): \(err)"
                            break
                        }
                    }
                }
            }
            if failure == nil {
                // A stale replacement semaphore would make trustd discard the
                // tombstone and copy the local/network CRLite database back.
                if let err = removePathEvenIfStatBlocked(TrustdPaths.replaceFlag) {
                    failure = "remove .valid_replace: \(err)"
                }
            }
            var metaWarnings: [String] = []
            if failure == nil {
                // Keep each tombstone owned by mobile at mode 0444 so trustd
                // (which must not own it) cannot write or chmod rows back in,
                // then restore the trustd directories' original owner/mode.
                if chmod(TrustdPaths.main, 0o444) != 0 {
                    metaWarnings.append("chmod valid.sqlite3 0444: \(String(cString: strerror(errno)))")
                }
                var checkStat = stat()
                if lstat(TrustdPaths.main, &checkStat) != 0 || checkStat.st_uid != getuid() {
                    metaWarnings.append("valid.sqlite3 is not owned by mobile after tombstone")
                }
                if sanitizedOCSP != nil {
                    if chmod(TrustdPaths.ocspMain, 0o444) != 0 {
                        metaWarnings.append("chmod ocspcache.sqlite3 0444: \(String(cString: strerror(errno)))")
                    }
                    if lstat(TrustdPaths.ocspMain, &checkStat) != 0 || checkStat.st_uid != getuid() {
                        metaWarnings.append("ocspcache.sqlite3 is not owned by mobile after tombstone")
                    }
                }
                // Verify while the trustd directories are still mobile-owned:
                // restoring their original owner/mode first can block traversal
                // for the post-write read-back.
                let check = statusUnlocked(requireCanonicalPath: false)
                var verifyProblem: String?
                if !check.accessible || check.error != nil || !check.validSanitized ||
                    !check.metadataValid || check.revocationRowCount != 0 || !check.sanitized {
                    verifyProblem = check.error ??
                        "CRLite rows \(check.rowCount) (revocation \(check.revocationRowCount), metadata valid \(check.metadataValid)), mode \(check.modeText)"
                } else if sanitizedOCSP != nil {
                    if !check.ocspExists || !check.ocspAccessible ||
                        !check.ocspSanitized || check.ocspRowCount != 0 {
                        verifyProblem = check.ocspError ??
                            "OCSP rows \(check.ocspRowCount), mode \(check.ocspModeText)"
                    }
                }
                if let verifyProblem {
                    vesper_note("trustd clear verification failed: \(verifyProblem); CRLite error=\(check.error ?? "none"), OCSP error=\(check.ocspError ?? "none"), ocspExists=\(check.ocspExists), ocspAccessible=\(check.ocspAccessible), ocspSanitized=\(check.ocspSanitized), CRLite accessible=\(check.accessible), sanitized=\(check.sanitized)")
                    failure = "verification failed (\(verifyProblem))"
                }
                var metaErrors: [String] = []
                if let privateError = restorePrivateMeta(snapshot.privateMeta) {
                    metaErrors.append("private: \(privateError)")
                }
                if let parentError = restoreParentMeta(snapshot.parentMeta) {
                    metaErrors.append("trustd: \(parentError)")
                }
                if !metaErrors.isEmpty {
                    let combined = "directory metadata: " + metaErrors.joined(separator: "; ")
                    if failure != nil {
                        failure = (failure ?? "") + "; " + combined
                    } else {
                        failure = combined
                    }
                }
            }
            if let failure {
                vesper_note("trustd clear failed: \(failure)")
                let rollback = restoreSnapshotFiles(snapshot)
                if rollback == nil {
                    try? FileManager.default.removeItem(at: backupDir)
                }
                var message = "Could not clear trustd cache: \(failure)."
                if let rollback {
                    message += " Rollback incomplete: \(rollback). Backup kept: Documents/ModBackups/Trustd/\(backup.name)."
                } else {
                    message += " Original files were restored."
                }
                if let ownNote, !ownNote.isEmpty { message += " [ownership: \(ownNote)]" }
                if failure.contains("not permitted") || failure.contains("flags:") || failure.contains("protected flags") || failure.contains("errno") {
                    message += " [sandbox: \(vesper_sandbox_probe_summary())]"
                }
                return (false, message)
            }
            let ocspText = sanitizedOCSP != nil
                ? "and ocspcache.sqlite3 (same schema, zero rows, mobile-owned 0444 tombstone, sidecars removed)"
                : "(OCSP cache not present)"
            var message = "Cleared trustd valid.sqlite3 (revocation rows zero, admin metadata preserved, mobile-owned 0444 tombstone, sidecars removed) \(ocspText). Reboot or restart trustd before testing. Backup: Documents/ModBackups/Trustd/\(backup.name)."
            if !metaWarnings.isEmpty {
                message += " Warning: file metadata was not fully restored (\(metaWarnings.joined(separator: "; ")))."
            }
            if let ownNote, !ownNote.isEmpty { message += " [ownership: \(ownNote)]" }
            PendingChange.post(subsystem: "Trustd", kind: .reboot)
            return (true, message)
        }
    }

    // MARK: - Restore

    static func restore(from backupURL: URL) -> (ok: Bool, message: String) {
        serialized {
            _ = ensureSandboxAccess()
            let fm = FileManager.default
            let root = TrustdPaths.canonical(FileTools.backupFolder(for: "Trustd").path)
            guard let rootPtr = root.withCString({ realpath($0, nil) }) else {
                return (false, "The Vesper Trustd backup folder is not accessible.")
            }
            let rootResolved = String(cString: rootPtr)
            free(rootPtr)
            let dir = backupURL.deletingLastPathComponent()
            guard let dirPtr = dir.path.withCString({ realpath($0, nil) }) else {
                return (false, "Backup folder is not accessible.")
            }
            let dirResolved = String(cString: dirPtr)
            free(dirPtr)
            guard let sourcePtr = backupURL.path.withCString({ realpath($0, nil) }) else {
                return (false, "Backup database is not accessible.")
            }
            let sourceResolved = String(cString: sourcePtr)
            free(sourcePtr)
            guard (dirResolved as NSString).deletingLastPathComponent == rootResolved,
                  sourceResolved == (dirResolved as NSString).appendingPathComponent("valid.sqlite3"),
                  backupURL.lastPathComponent == "valid.sqlite3" else {
                return (false, "Backup path is outside the Vesper Trustd backup folder.")
            }
            guard let manifest = readManifest(in: dir) else {
                return (false, "Backup manifest is missing or invalid; refusing to restore.")
            }
            guard manifest.entries.contains(where: { $0.path == TrustdPaths.main }) else {
                return (false, "Backup does not contain a main valid.sqlite3 entry.")
            }
            var mainData: Data?
            var sidecars: [String: Data] = [:]
            var ocspData: Data?
            var ocspSidecars: [String: Data] = [:]
            var metas: [String: TrustdFileMeta] = [:]
            for entry in manifest.entries {
                let fileURL = dir.appendingPathComponent(entry.file)
                guard let filePtr = fileURL.path.withCString({ realpath($0, nil) }) else {
                    return (false, "\(entry.file) is missing or not accessible.")
                }
                let resolved = String(cString: filePtr)
                free(filePtr)
                guard resolved.hasPrefix(dirResolved + "/") else {
                    return (false, "\(entry.file) resolves outside the backup folder.")
                }
                guard let data = try? FileTools.readRegularNoFollow(resolved, maxBytes: maxBytes),
                      sha256Hex(data) == entry.sha256 else {
                    return (false, "Backup integrity check failed for \(entry.file).")
                }
                metas[entry.path] = entry.meta
                if entry.path == TrustdPaths.main {
                    guard hasSQLiteHeader(data) else {
                        return (false, "Backup valid.sqlite3 is not a SQLite database.")
                    }
                    mainData = data
                } else if entry.path == TrustdPaths.ocspMain {
                    guard hasSQLiteHeader(data) else {
                        return (false, "Backup ocspcache.sqlite3 is not a SQLite database.")
                    }
                    ocspData = data
                } else if let suffix = TrustdPaths.sidecarSuffixes.first(where: { TrustdPaths.sidecarPath($0) == entry.path }) {
                    sidecars[suffix] = data
                } else if let suffix = TrustdPaths.sidecarSuffixes.first(where: { TrustdPaths.ocspSidecarPath($0) == entry.path }) {
                    ocspSidecars[suffix] = data
                } else {
                    return (false, "Backup contains an unsupported trustd path.")
                }
            }
            guard let mainData else {
                return (false, "Backup main database is missing.")
            }
            var pst = stat()
            var parentMeta = manifest.parentMeta
            if parentMeta == nil, lstat(TrustdPaths.directory, &pst) == 0 {
                parentMeta = meta(from: pst)
            }
            var vst = stat()
            var privateMeta = manifest.privateMeta
            if privateMeta == nil, lstat(TrustdPaths.privateDirectory, &vst) == 0,
               (vst.st_mode & S_IFMT) == S_IFDIR {
                privateMeta = meta(from: vst)
            }
            let backupSnapshot = TrustdSnapshot(mainData: mainData, sidecars: sidecars,
                                                ocspData: ocspData,
                                                ocspSidecars: ocspSidecars,
                                                metas: metas, parentMeta: parentMeta,
                                                privateMeta: privateMeta)
            // Validate the backup databases before touching live state.
            let checkBuilt = buildSanitizedData(from: backupSnapshot)
            guard checkBuilt.data != nil else {
                return (false, "Backup database failed validation (\(checkBuilt.error ?? "unknown error")); nothing was changed.")
            }
            if ocspData != nil {
                let checkOCSP = buildSanitizedOCSPData(from: backupSnapshot)
                guard checkOCSP.data != nil else {
                    return (false, "Backup OCSP cache failed validation (\(checkOCSP.error ?? "unknown error")); nothing was changed.")
                }
            }
            // Safety backup of current live state. Open the trustd window
            // before the snapshot so both stores and their sidecars are read
            // through the redirected path.
            let window = vesper_trustd_window_enter()
            defer { vesper_trustd_window_leave() }
            if window < 0 {
                let detail = vesper_trustd_window_error()
                let message = detail.isEmpty
                    ? "Could not open the trustd path window; nothing was changed."
                    : "Could not open the trustd path window (\(detail)); nothing was changed."
                return (false, message)
            }
            let currentLive = snapshotLive()
            guard let current = currentLive.snapshot else {
                return (false, "Could not read current trustd cache (\(currentLive.error ?? "unknown error")); restore cancelled.")
            }
            let safety = writeSnapshotBackup(current)
            guard let safetyBackup = safety.backup, let safetyDir = safety.dir else {
                let metaNote = restoreMetaOnly(current)
                var message = "Could not create a safety backup (\(safety.error ?? "unknown error")); restore cancelled."
                if let metaNote { message += " Metadata restore warning: \(metaNote)." }
                return (false, message)
            }
            var writableItems = TrustdPaths.allPaths.filter { path in
                var st = stat()
                return lstat(path, &st) == 0
            }
            for dirPath in [TrustdPaths.directory, TrustdPaths.privateDirectory] {
                var st = stat()
                if lstat(dirPath, &st) == 0 { writableItems.append(dirPath) }
            }
            let ownNote = FileTools.makeWritable(items: writableItems,
                                                 parent: TrustdPaths.directory,
                                                 forceItems: true, forceParent: true)
            var failure: String?
            if let err = replaceFile(path: TrustdPaths.main, data: mainData,
                                     mode: 0o644) {
                failure = "write valid.sqlite3: \(err)"
            } else {
                for suffix in TrustdPaths.sidecarSuffixes {
                    let path = TrustdPaths.sidecarPath(suffix)
                    if let data = sidecars[suffix] {
                        if let err = replaceFile(path: path, data: data, mode: 0o644) {
                            failure = "write valid \(suffix): \(err)"
                            break
                        }
                    } else if let err = removePathEvenIfStatBlocked(path) {
                        failure = "remove valid \(suffix): \(err)"
                        break
                    }
                }
            }
            if failure == nil, let ocspData {
                var vst = stat()
                if lstat(TrustdPaths.privateDirectory, &vst) != 0 {
                    do {
                        try fm.createDirectory(atPath: TrustdPaths.privateDirectory,
                                               withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o777])
                    } catch {
                        failure = "create trustd/private: \(error.localizedDescription)"
                    }
                }
                if failure == nil {
                    if let err = replaceFile(path: TrustdPaths.ocspMain,
                                             data: ocspData, mode: 0o644) {
                        failure = "write ocspcache.sqlite3: \(err)"
                    } else {
                        for suffix in TrustdPaths.sidecarSuffixes {
                            let path = TrustdPaths.ocspSidecarPath(suffix)
                            if let data = ocspSidecars[suffix] {
                                if let err = replaceFile(path: path, data: data, mode: 0o644) {
                                    failure = "write ocsp \(suffix): \(err)"
                                    break
                                }
                            } else if let err = removePathEvenIfStatBlocked(path) {
                                failure = "remove ocsp \(suffix): \(err)"
                                break
                            }
                        }
                    }
                }
            }
            if failure == nil && ocspData == nil && manifest.tracksOCSP {
                if let err = removePathEvenIfStatBlocked(TrustdPaths.ocspMain) {
                    failure = "remove live ocspcache.sqlite3: \(err)"
                }
                if failure == nil {
                    for suffix in TrustdPaths.sidecarSuffixes {
                        let path = TrustdPaths.ocspSidecarPath(suffix)
                        if let err = removePathEvenIfStatBlocked(path) {
                            failure = "remove live ocsp \(suffix): \(err)"
                            break
                        }
                    }
                }
            }
            if failure == nil, ocspData != nil {
                // Restored files inside private/ can inherit data-vault flags
                // from the directory; clear them before the read-back check.
                // The original flags are reapplied with the metadata below.
                let clearedRestored = clearBlockingFlags(paths: TrustdPaths.ocspPaths)
                if clearedRestored.metas == nil {
                    failure = "clear protected flags on restored OCSP cache: \(clearedRestored.error ?? "unknown error")"
                }
            }
            if failure == nil {
                // Verify live bytes before changing ownership away.
                let readBack = readRegularData(TrustdPaths.main)
                if readBack.data != mainData {
                    failure = "valid.sqlite3 read-back verification failed"
                } else if let ocspData {
                    let ocspBack = readRegularData(TrustdPaths.ocspMain)
                    if ocspBack.data != ocspData {
                        failure = "ocspcache.sqlite3 read-back verification failed"
                    }
                }
            }
            if failure == nil {
                var metaErrors: [String] = []
                // Apply ownership/mode with blocking flags deferred so the
                // directory restores and rollback paths stay usable.
                for (path, meta) in metas {
                    let safeMeta = TrustdFileMeta(uid: meta.uid, gid: meta.gid,
                                                  mode: meta.mode,
                                                  flags: meta.flags & ~blockingAPFSFlags)
                    if let err = applyMeta(path, safeMeta) { metaErrors.append(err) }
                }
                let safePrivate = privateMeta.map {
                    TrustdFileMeta(uid: $0.uid, gid: $0.gid, mode: $0.mode,
                                   flags: $0.flags & ~blockingAPFSFlags)
                }
                let safeParent = parentMeta.map {
                    TrustdFileMeta(uid: $0.uid, gid: $0.gid, mode: $0.mode,
                                   flags: $0.flags & ~blockingAPFSFlags)
                }
                if let err = restorePrivateMeta(safePrivate) { metaErrors.append(err) }
                if let err = restoreParentMeta(safeParent) { metaErrors.append(err) }
                if metaErrors.isEmpty {
                    // Restore protected flags last, after every fallible
                    // ownership/directory step has succeeded.
                    for (path, meta) in metas {
                        if let err = applyMeta(path, meta) { metaErrors.append(err) }
                    }
                    if privateMeta != nil,
                       let err = restorePrivateMeta(privateMeta) { metaErrors.append(err) }
                    if parentMeta != nil,
                       let err = restoreParentMeta(parentMeta) { metaErrors.append(err) }
                }
                if !metaErrors.isEmpty {
                    failure = "metadata restore: " + metaErrors.joined(separator: "; ")
                }
            }
            if let failure {
                vesper_note("trustd restore failed: \(failure)")
                let rollback = restoreSnapshotFiles(current)
                if rollback == nil {
                    try? fm.removeItem(at: safetyDir)
                }
                var message = "Restore failed: \(failure)."
                if let rollback {
                    message += " Rollback incomplete: \(rollback). Safety backup kept: Documents/ModBackups/Trustd/\(safetyBackup.name)."
                } else {
                    message += " Previous live files were restored."
                }
                if let ownNote, !ownNote.isEmpty { message += " [ownership: \(ownNote)]" }
                return (false, message)
            }
            let restoredOCSP = ocspData != nil
                ? " and ocspcache.sqlite3"
                : (manifest.tracksOCSP ? " (OCSP cache was absent in this backup and has been removed)" : " (legacy backup; live OCSP cache left unchanged)")
            var message = "Restored trustd valid.sqlite3\(restoredOCSP) from backup \(dir.lastPathComponent). Reboot or restart trustd before testing."
            if let ownNote, !ownNote.isEmpty { message += " [ownership: \(ownNote)]" }
            PendingChange.post(subsystem: "Trustd", kind: .reboot)
            return (true, message)
        }
    }

}

@MainActor
final class TrustdStore: ObservableObject {
    @Published private(set) var status = TrustdStatus()
    @Published private(set) var backups: [TrustdBackup] = []
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false
    @Published private(set) var restartPrompt = false

    private var generation = 0
    private var clearBusyOnReload = false

    var exists: Bool { status.exists }

    func refresh() {
        reload(clearBusy: false)
    }

    private func reload(clearBusy: Bool) {
        generation += 1
        let gen = generation
        if clearBusy { clearBusyOnReload = true }
        DispatchQueue.global(qos: .userInitiated).async {
            let nextStatus = TrustdEngine.status()
            let nextBackups = TrustdEngine.listBackups()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == gen else { return }
                self.status = nextStatus
                self.backups = nextBackups
                if self.clearBusyOnReload {
                    self.clearBusyOnReload = false
                    self.isBusy = false
                }
            }
        }
    }

    func clear() {
        guard !isBusy else { return }
        beginOperation(requiresRestart: true) {
            TrustdEngine.clear()
        }
    }

    func backupNow() {
        guard !isBusy else { return }
        beginOperation {
            let result = TrustdEngine.backupLiveDetailed()
            if let backup = result.backup {
                var message = "Saved a verified trustd backup to Documents/ModBackups/Trustd/\(backup.name)."
                if let warning = result.error, !warning.isEmpty {
                    message += " Warning: \(warning)."
                }
                return (true, message)
            }
            return (false, "Could not back up trustd: \(result.error ?? "unknown error").")
        }
    }

    func restore(from backupURL: URL) {
        guard !isBusy else { return }
        beginOperation(requiresRestart: true) {
            TrustdEngine.restore(from: backupURL)
        }
    }

    func dismissRestartPrompt() {
        restartPrompt = false
    }

    private func beginOperation(requiresRestart: Bool = false,
                                _ work: @escaping () -> (ok: Bool, message: String)) {
        generation += 1
        clearBusyOnReload = false
        isBusy = true
        banner = nil
        restartPrompt = false
        DispatchQueue.global(qos: .userInitiated).async {
            let result = work()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.banner = result.message
                self.bannerIsError = !result.ok
                self.restartPrompt = result.ok && requiresRestart
                UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
                // Keep busy until the new status/backups have been applied so
                // buttons cannot act on the pre-operation state.
                self.reload(clearBusy: true)
            }
        }
    }
}
