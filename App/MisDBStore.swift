import Darwin
import Foundation
import SQLite3
import UIKit

/// Status for one mis.db location. `bypassInstalled` only becomes true when
/// every trigger expected for that database's actual schema is present and
/// its stored SQL matches the expected definition.
struct MisDBStatus: Equatable, Sendable {
    var checked = false
    var exists = false
    var accessible = false
    var schemaVersion: String?
    var profileCount = 0
    var onlineAuthCount = 0
    var rejectedCount = 0
    var bannedUUIDCount = 0
    var bannedHashCount = 0
    var triggers: [String] = []
    var expectedTriggers: [String] = MisDBSQL.managedTriggers
    var validTriggers: [String] = []
    var error: String?
    var path: String = MisDBSQL.dbPath
    var label: String = "Primary"

    var managedTriggerCount: Int { validTriggers.count }

    var bypassInstalled: Bool {
        !expectedTriggers.isEmpty &&
            expectedTriggers.allSatisfy { validTriggers.contains($0) }
    }

    var totalTriggers: Int { triggers.count }
    var expectedTriggerCount: Int { expectedTriggers.count }
}

struct MisDBBackup: Identifiable, Sendable, Equatable {
    let url: URL
    let byteCount: Int
    var path: String = MisDBSQL.dbPath
    var locationLabel: String = "Primary"
    var verified: Bool = false

    var id: String { url.path }
    var name: String { url.deletingLastPathComponent().lastPathComponent }
    var label: String {
        byteCount < 1024 ? "\(byteCount) B"
            : String(format: "%.1f KB", Double(byteCount) / 1024)
    }
}

enum MisDBSQL {
    static let dbPath = MisDBTarget.primaryPath
    static let dbDirectory = (dbPath as NSString).deletingLastPathComponent

    static let managedTriggers: [String] = MisDBBypassPlanner.allTriggerNames

    static var livePaths: [String] { MisDBTarget.primary.sidecarPaths }

    /// Serializes every status/backup/install/remove/restore operation so a
    /// refresh cannot observe a half-applied window swap or stale state.
    private static let operationLock = NSRecursiveLock()
    private static var statusConsumeAttempted = false

    static func serialized<T>(_ body: () -> T) -> T {
        operationLock.lock()
        defer { operationLock.unlock() }
        return body()
    }

    // MARK: - Path window

    /// Executes `body` only when the required directory-vnode window opened
    /// (status 0 or 1). Returns (status, nil) on a failed enter without
    /// touching the body. Non-MobileDevice targets run directly.
    static func withWindowRequired<T>(target: MisDBTarget = .primary,
                                      _ body: () -> T) -> (status: Int32, value: T?) {
        guard target.usesMobileDeviceWindow else { return (0, body()) }
        let status = vesper_misdb_window_enter()
        defer { vesper_misdb_window_leave() }
        if status < 0 { return (status, nil) }
        return (status, body())
    }

    static func windowUnavailableMessage() -> String {
        let detail = vesper_misdb_window_error()
        return detail.isEmpty
            ? "The mis.db path window could not be opened; nothing was changed."
            : "The mis.db path window could not be opened (\(detail)); nothing was changed."
    }

    static func ensureLiveWritable(target: MisDBTarget = .primary, force: Bool = false) -> String? {
        let entered = withWindowRequired(target: target) {
            ensureLiveWritableBody(target: target, force: force)
        }
        if entered.status < 0 { return windowUnavailableMessage() }
        guard let value = entered.value else { return nil }
        return value
    }

    static func ensureLiveWritableBody(target: MisDBTarget, force: Bool) -> String? {
        let fm = FileManager.default
        let existing = target.sidecarPaths.filter { fm.fileExists(atPath: $0) }
        if existing.isEmpty && !force && !fm.fileExists(atPath: target.directory) {
            return nil
        }
        return FileTools.makeWritable(items: existing,
                                      parent: target.directory,
                                      forceItems: force,
                                      forceParent: force)
    }

    static func annotate(_ text: String, with note: String?) -> String {
        guard let note, !note.isEmpty else { return text }
        return "\(text) [ownership: \(note)]"
    }

    static func isReadonlyOrPermissionFailure(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("readonly") || lower.contains("read-only") ||
            lower.contains("permission denied") || lower.contains("operation not permitted") ||
            lower.contains("unable to open database")
    }

    static func ensureSandboxAccess() -> Bool {
        guard vesper_build_supported() else { return false }
        if vesper_has_sandbox_access() { return true }
        if vesper_consume_cached_tokens() { return true }
        let rc = vesper_sandbox_escape()
        return rc == 0 || vesper_has_sandbox_access()
    }

    private static func fileSystemType(_ fs: inout statfs) -> String {
        var name = fs.f_fstypename
        let capacity = MemoryLayout.size(ofValue: name)
        return withUnsafePointer(to: &name) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: capacity) {
                String(cString: $0)
            }
        }
    }

    static func livePermissionSummary(target: MisDBTarget = .primary) -> String {
        var parts: [String] = [
            "uid=\(getuid()) euid=\(geteuid())",
            "sandbox[\(vesper_sandbox_probe_summary())]",
            "window=\(vesper_misdb_window_state())",
            "token-cache=\(vesper_tokens_cached_for_boot() ? "present" : "empty")"
        ]
        let windowError = vesper_misdb_window_error()
        if !windowError.isEmpty { parts.append("window-error=\(windowError)") }
        func describe(_ path: String, isDirectory: Bool) -> String {
            var st = stat()
            errno = 0
            guard lstat(path, &st) == 0 else {
                let code = errno
                return "\(path): missing (lstat errno \(code) \(String(cString: strerror(code))))"
            }
            let mode = String(st.st_mode & 0o7777, radix: 8)
            let flags = String(st.st_flags, radix: 16)

            errno = 0
            let accessOK = faccessat(AT_FDCWD, path, isDirectory ? (W_OK | X_OK) : W_OK, AT_EACCESS) == 0
            let accessCode = errno
            let write = accessOK
                ? "writable"
                : "not-writable(errno \(accessCode) \(String(cString: strerror(accessCode))))"

            let probeText: String
            if isDirectory {
                errno = 0
                let dfd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                if dfd >= 0 {
                    close(dfd)
                    probeText = accessOK ? "dir=open-ok,writable" : "dir=open-ok,not-writable"
                } else {
                    let code = errno
                    probeText = "dir=errno \(code) \(String(cString: strerror(code)))"
                }
            } else {
                errno = 0
                let fd = Darwin.open(path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW)
                if fd >= 0 {
                    close(fd)
                    probeText = "open-wronly=ok"
                } else {
                    let code = errno
                    probeText = "open-wronly=errno \(code) \(String(cString: strerror(code)))"
                }
            }

            var xattrText = "xattr=?"
            errno = 0
            let namesSize = listxattr(path, nil, 0, XATTR_NOFOLLOW)
            if namesSize >= 0 {
                let aclSize = getxattr(path, "com.apple.system.Security", nil, 0, 0, XATTR_NOFOLLOW)
                let aclCode = errno
                let acl = aclSize >= 0 ? "acl=\(aclSize)B" : "acl=errno \(aclCode)"
                xattrText = "xattr=\(namesSize)B \(acl)"
            } else {
                xattrText = "xattr=errno \(errno)"
            }

            var fsText = "fs=?"
            var fs = statfs()
            if statfs(path, &fs) == 0 {
                fsText = "fs=\(fileSystemType(&fs)) flags=0x\(String(fs.f_flags, radix: 16))"
            } else {
                fsText = "fs=errno \(errno)"
            }

            var realText = "realpath=?"
            if let resolved = path.withCString({ realpath($0, nil) }) {
                realText = "realpath=\(String(cString: resolved))"
                free(resolved)
            } else {
                realText = "realpath=errno \(errno)"
            }

            return "\(path): \(st.st_uid):\(st.st_gid) mode 0\(mode) flags 0x\(flags) \(write) \(probeText) \(xattrText) \(fsText) \(realText)"
        }
        parts.append(describe(target.directory, isDirectory: true))
        parts.append(contentsOf: target.sidecarPaths.map { describe($0, isDirectory: false) })
        return parts.joined(separator: "; ")
    }

    // MARK: - Low-level SQLite helpers

    static func lastError(_ db: OpaquePointer?) -> String {
        guard let db, let text = sqlite3_errmsg(db) else { return "SQLite error" }
        return String(cString: text)
    }

    static func primaryErrorCode(_ db: OpaquePointer?) -> Int32 {
        guard let db else { return SQLITE_ERROR }
        return sqlite3_extended_errcode(db) & 0xFF
    }

    static func isBusyError(_ db: OpaquePointer?) -> Bool {
        let code = primaryErrorCode(db)
        return code == SQLITE_BUSY || code == SQLITE_LOCKED
    }

    /// Opens a database. `createIfMissing` is false by default so a missing
    /// live database is never silently recreated as an empty file.
    static func openChecked(_ path: String, readonly: Bool, createIfMissing: Bool = false,
                            busyMS: Int32 = 4000) -> (OpaquePointer?, String?) {
        var db: OpaquePointer?
        var flags: Int32 = readonly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        if !readonly && createIfMissing { flags |= SQLITE_OPEN_CREATE }
        let rc = sqlite3_open_v2(path, &db, flags | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let db else {
            let message = lastError(db)
            if let db { sqlite3_close(db) }
            return (nil, message)
        }
        sqlite3_busy_timeout(db, busyMS)
        if !readonly && sqlite3_db_readonly(db, "main") != 0 {
            sqlite3_close(db)
            return (nil, "SQLite opened the database read-only (write permission denied)")
        }
        return (db, nil)
    }

    static func open(_ path: String, readonly: Bool, createIfMissing: Bool = false,
                     busyMS: Int32 = 4000) -> (OpaquePointer?, String?) {
        openChecked(path, readonly: readonly, createIfMissing: createIfMissing, busyMS: busyMS)
    }

    static func exec(_ db: OpaquePointer, _ sql: String) -> String? {
        var errorPointer: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errorPointer)
        guard rc == SQLITE_OK else {
            var message = lastError(db)
            if let errorPointer {
                message = String(cString: errorPointer)
                sqlite3_free(UnsafeMutableRawPointer(errorPointer))
            }
            return message
        }
        return nil
    }

    static func scalar(_ db: OpaquePointer, _ sql: String) -> Int? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    static func textScalar(_ db: OpaquePointer, _ sql: String) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        guard let raw = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: raw)
    }

    static func stringList(_ db: OpaquePointer, _ sql: String) -> [String] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let raw = sqlite3_column_text(stmt, 0) {
                out.append(String(cString: raw))
            }
        }
        return out
    }

    static func queryInt(_ db: OpaquePointer, _ sql: String) -> (value: Int?, error: String?) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return (nil, lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return (nil, nil) }
        guard rc == SQLITE_ROW else { return (nil, lastError(db)) }
        return (Int(sqlite3_column_int64(stmt, 0)), nil)
    }

    static func queryText(_ db: OpaquePointer, _ sql: String) -> (value: String?, error: String?) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return (nil, lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return (nil, nil) }
        guard rc == SQLITE_ROW else { return (nil, lastError(db)) }
        guard let raw = sqlite3_column_text(stmt, 0) else { return (nil, nil) }
        return (String(cString: raw), nil)
    }

    static func queryStrings(_ db: OpaquePointer, _ sql: String) -> (values: [String], error: String?) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return ([], lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                if let raw = sqlite3_column_text(stmt, 0) {
                    out.append(String(cString: raw))
                }
            } else if rc == SQLITE_DONE {
                return (out, nil)
            } else {
                return (out, lastError(db))
            }
        }
    }

    static func triggerDefinitions(_ db: OpaquePointer) -> (defs: [String: String], error: String?) {
        var stmt: OpaquePointer?
        let sql = "SELECT name, sql FROM sqlite_master WHERE type = 'trigger'"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return ([:], lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        var out: [String: String] = [:]
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                guard let n = sqlite3_column_text(stmt, 0) else { continue }
                let name = String(cString: n)
                let body = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                out[name] = body
            } else if rc == SQLITE_DONE {
                return (out, nil)
            } else {
                return (out, lastError(db))
            }
        }
    }

    static func validTriggerNames(defs: [String: String], expected: [MisDBTrigger]) -> [String] {
        expected.compactMap { trigger in
            guard let stored = defs[trigger.name] else { return nil }
            let same = MisDBBypassPlanner.normalize(stored) == MisDBBypassPlanner.normalize(trigger.sql)
            return same ? trigger.name : nil
        }
    }

    enum CheckpointMode: String {
        case passive = "PASSIVE"
        case full = "FULL"
        case restart = "RESTART"
        case truncate = "TRUNCATE"
    }

    static func checkpoint(_ db: OpaquePointer, mode: CheckpointMode) -> String? {
        var stmt: OpaquePointer?
        let sql = "PRAGMA wal_checkpoint(\(mode.rawValue))"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return lastError(db)
        }
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
            let busy = sqlite3_column_int(stmt, 0)
            return busy == 0 ? nil : "WAL checkpoint busy (\(busy) writer(s) still active)"
        }
        return rc == SQLITE_DONE ? nil : lastError(db)
    }

    static func removeDatabaseFiles(at path: String) {
        let fm = FileManager.default
        for suffix in ["-wal", "-shm", "-journal", ""] {
            try? fm.removeItem(atPath: path + suffix)
        }
    }

    // MARK: - Ownership fallback

    static func ownershipFallback(for target: MisDBTarget, force: Bool) -> String? {
        let fm = FileManager.default
        let existing = target.sidecarPaths.filter { fm.fileExists(atPath: $0) }
        return FileTools.makeWritable(items: existing, parent: target.directory,
                                      forceItems: force, forceParent: true)
    }

    // MARK: - Status

    static func status(target: MisDBTarget = .primary) -> MisDBStatus {
        serialized { statusUnlocked(target: target) }
    }

    static func statuses() -> [MisDBStatus] {
        serialized {
            let infos = MisDBLocations.existingTargets()
            return infos.map { info -> MisDBStatus in
                statusUnlocked(target: info.target)
            }
        }
    }

    static func statusUnlocked(target: MisDBTarget) -> MisDBStatus {
        var st = MisDBStatus()
        st.checked = true
        st.path = target.path
        st.label = target.label
        let fm = FileManager.default
        if vesper_has_sandbox_access() {
            statusConsumeAttempted = false
        } else if !statusConsumeAttempted {
            statusConsumeAttempted = true
            _ = vesper_consume_cached_tokens()
        }

        if fm.fileExists(atPath: target.path) {
            st.exists = true
            let direct = statusDirect(path: target.path, target: target, verifyIntegrity: false)
            if direct.accessible { return direct }
            if let snapshot = statusFromSnapshot(target: target), snapshot.accessible {
                return snapshot
            }
            guard target.usesMobileDeviceWindow else {
                var failed = direct
                failed.error = direct.error ?? "Could not open mis.db."
                return failed
            }
            guard vesper_has_sandbox_access() else {
                st.error = direct.error ?? "Access is not prepared."
                return st
            }
            let inWindow = withWindowRequired(target: target) { () -> MisDBStatus in
                let opened = statusDirect(path: target.path, target: target, verifyIntegrity: false)
                if opened.accessible { return opened }
                if let snap = statusFromSnapshot(target: target), snap.accessible { return snap }
                return opened
            }
            if inWindow.status < 0 {
                st.error = windowUnavailableMessage()
                return st
            }
            if let value = inWindow.value {
                return value
            }
            var failed = direct
            failed.error = direct.error ?? "Could not open mis.db."
            return failed
        }

        guard target.usesMobileDeviceWindow, vesper_has_sandbox_access() else {
            return st
        }
        let inWindow = withWindowRequired(target: target) { () -> MisDBStatus in
            guard fm.fileExists(atPath: target.path) else { return st }
            let opened = statusDirect(path: target.path, target: target, verifyIntegrity: false)
            if opened.accessible { return opened }
            if let snap = statusFromSnapshot(target: target), snap.accessible { return snap }
            return opened
        }
        if inWindow.status < 0 {
            st.error = windowUnavailableMessage()
            return st
        }
        return inWindow.value ?? st
    }

    private static func statusDirect(path: String, target: MisDBTarget, verifyIntegrity: Bool) -> MisDBStatus {
        var st = MisDBStatus()
        st.checked = true
        st.exists = true
        st.path = target.path
        st.label = target.label
        let opened = openChecked(path, readonly: true, busyMS: 700)
        guard let db = opened.0 else {
            st.error = opened.1 ?? "Could not open mis.db."
            return st
        }
        defer { sqlite3_close(db) }
        if verifyIntegrity {
            let (check, checkErr) = queryStrings(db, "PRAGMA quick_check")
            guard checkErr == nil, check == ["ok"] else {
                st.error = "Snapshot integrity check failed (\(checkErr ?? check.joined(separator: "; ")))."
                return st
            }
        }
        let inspected = MisDBInspector.introspectChecked(db)
        if let err = inspected.error {
            st.error = "Could not inspect mis.db schema: \(err)."
            return st
        }
        let schema = inspected.schema
        guard schema.recognizable else {
            st.error = "mis.db opened but has no recognisable schema."
            return st
        }
        st.schemaVersion = schema.schemaVersion
        let profilesRes = queryInt(db, "SELECT COUNT(*) FROM profiles")
        if let err = profilesRes.error {
            st.error = "Could not query profiles: \(err)."
            return st
        }
        let authRes = queryInt(db, "SELECT COUNT(*) FROM online_auth")
        if let err = authRes.error {
            st.error = "Could not query online_auth: \(err)."
            return st
        }
        st.profileCount = profilesRes.value ?? 0
        st.onlineAuthCount = authRes.value ?? 0
        guard schema.hasAuthGuard else {
            st.expectedTriggers = []
            st.validTriggers = []
            st.error = "Unsupported mis.db schema: online_auth has no recognized authorization columns."
            return st
        }

        let authCols = schema.tables["online_auth"] ?? []
        let hasRejected = authCols.contains("is_rejected")
        let hasWhole = authCols.contains("is_rejected_by_whole_profile")
        if hasRejected && hasWhole {
            st.rejectedCount = scalar(db, "SELECT COUNT(*) FROM online_auth WHERE is_rejected != 0 OR is_rejected_by_whole_profile != 0") ?? 0
        } else if hasRejected {
            st.rejectedCount = scalar(db, "SELECT COUNT(*) FROM online_auth WHERE is_rejected != 0") ?? 0
        } else if hasWhole {
            st.rejectedCount = scalar(db, "SELECT COUNT(*) FROM online_auth WHERE is_rejected_by_whole_profile != 0") ?? 0
        }
        if schema.hasTable("banned_profile_uuids") {
            st.bannedUUIDCount = scalar(db, "SELECT COUNT(*) FROM banned_profile_uuids") ?? 0
        }
        if schema.hasTable("banned_cdhashes") {
            st.bannedHashCount = scalar(db, "SELECT COUNT(*) FROM banned_cdhashes") ?? 0
        }

        let defsResult = triggerDefinitions(db)
        if let err = defsResult.error {
            st.error = "Could not read triggers: \(err)."
            return st
        }
        let defs = defsResult.defs
        st.triggers = defs.keys.sorted()
        let expected = MisDBBypassPlanner.triggers(for: schema)
        st.expectedTriggers = expected.map { $0.name }
        st.validTriggers = validTriggerNames(defs: defs, expected: expected)
        st.accessible = true
        return st
    }

    private static func copySmallFile(_ source: String, to destination: String) -> Bool {
        guard let data = try? FileTools.readRegularNoFollow(source, maxBytes: MisDBInspector.maxDatabaseBytes) else {
            return false
        }
        return FileManager.default.createFile(atPath: destination, contents: data, attributes: [.posixPermissions: 0o600])
    }

    /// Read-only inspection copy used only when the live file cannot be opened
    /// directly. Never treated as a backup.
    private static func statusFromSnapshot(target: MisDBTarget) -> MisDBStatus? {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vesper-misdb-status-\(UUID().uuidString)", isDirectory: true)
        guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { return nil }
        defer { try? fm.removeItem(at: dir) }
        let copy = dir.appendingPathComponent("mis.db").path
        // Sidecars first, and every existing sidecar must copy successfully;
        // a partial copy could misreport triggers or counts as authoritative.
        for suffix in ["-wal", "-shm", "-journal"] {
            let src = target.path + suffix
            if fm.fileExists(atPath: src) {
                guard copySmallFile(src, to: copy + suffix) else { return nil }
            }
        }
        guard copySmallFile(target.path, to: copy) else { return nil }
        return statusDirect(path: copy, target: target, verifyIntegrity: true)
    }

    // MARK: - Install / remove triggers

    static func installBypass(cleanRejections: Bool, target: MisDBTarget = .primary) -> (ok: Bool, message: String) {
        serialized { installBypassUnlocked(cleanRejections: cleanRejections, target: target) }
    }

    private struct SQLiteOpResult {
        let ok: Bool
        let message: String
        let isBusy: Bool
        let isPermission: Bool
    }

    private static func installBypassUnlocked(cleanRejections: Bool, target: MisDBTarget) -> (ok: Bool, message: String) {
        _ = ensureSandboxAccess()
        let entered = withWindowRequired(target: target) { () -> (ok: Bool, message: String) in
            installBody(cleanRejections: cleanRejections, target: target)
        }
        guard let result = entered.value else {
            return (false, windowUnavailableMessage())
        }
        return result
    }

    private static func installBody(cleanRejections: Bool, target: MisDBTarget) -> (ok: Bool, message: String) {
        guard FileManager.default.fileExists(atPath: target.path) else {
            return (false, "mis.db was not found at \(target.path).")
        }
        if let fileError = MisDBInspector.isRegularSafeFile(target.path) {
            return (false, "Refusing to modify mis.db: \(fileError).")
        }
        let writableNote = ensureLiveWritableBody(target: target, force: false)

        // Always take a verified backup before any mutation.
        let backupResult = backupLiveDetailedBody(target: target)
        guard let backup = backupResult.backup else {
            let reason = backupResult.error ?? "unknown error"
            return (false, "Could not create a verified mis.db backup on \(target.label) (\(reason)); nothing was changed.")
        }

        var lastError: String?
        var lastPermissionFailure = false
        for attempt in 0..<3 {
            if attempt > 0 {
                _ = ensureSandboxAccess()
                _ = ensureLiveWritableBody(target: target, force: true)
                Thread.sleep(forTimeInterval: 0.2)
            }
            let opened = openChecked(target.path, readonly: false,
                                     createIfMissing: false, busyMS: 4000)
            guard let db = opened.0 else {
                lastError = opened.1 ?? "Could not open mis.db."
                lastPermissionFailure = isReadonlyOrPermissionFailure(lastError ?? "")
                continue
            }
            defer { sqlite3_close(db) }

            let result = installOn(db: db, cleanRejections: cleanRejections, target: target, backup: backup)
            if result.ok { return (true, result.message) }
            lastError = result.message
            lastPermissionFailure = result.isPermission
            if !result.isPermission && !result.isBusy { break }
        }
        var message = "Could not install mis.db triggers on \(target.label): \(lastError ?? "unknown error")."
        if lastPermissionFailure { message += " \(livePermissionSummary(target: target))." }
        message = annotate(message, with: writableNote)
        message += " Backup: Documents/ModBackups/MisDB/\(backup.name)."
        return (false, message)
    }

    private static func rollback(_ db: OpaquePointer) -> String? {
        if sqlite3_get_autocommit(db) == 0 {
            return exec(db, "ROLLBACK")
        }
        return nil
    }

    private static func beginImmediate(_ db: OpaquePointer) -> (error: String?, isBusy: Bool, isPermission: Bool) {
        var lastBusy = false
        var lastPerm = false
        var lastErr: String?
        for attempt in 0..<5 {
            if let error = exec(db, "BEGIN IMMEDIATE") {
                lastBusy = isBusyError(db)
                lastPerm = primaryErrorCode(db) == SQLITE_READONLY || primaryErrorCode(db) == SQLITE_PERM || isReadonlyOrPermissionFailure(error)
                lastErr = error
                if lastBusy && attempt < 4 {
                    Thread.sleep(forTimeInterval: 0.2)
                    continue
                }
                return (error, lastBusy, lastPerm)
            }
            return (nil, false, false)
        }
        return (lastErr ?? lastError(db), lastBusy, lastPerm)
    }

    private static func installOn(db: OpaquePointer, cleanRejections: Bool, target: MisDBTarget,
                                  backup: MisDBBackup) -> SQLiteOpResult {
        let inspected = MisDBInspector.introspectChecked(db)
        if let err = inspected.error {
            return SQLiteOpResult(ok: false, message: "Could not inspect mis.db schema: \(err).",
                                  isBusy: isBusyError(db), isPermission: isReadonlyOrPermissionFailure(err))
        }
        let schema = inspected.schema
        guard schema.recognizable else {
            return SQLiteOpResult(ok: false, message: "mis.db opened but has no recognisable schema.", isBusy: false, isPermission: false)
        }
        guard schema.hasAuthGuard else {
            return SQLiteOpResult(ok: false, message: "Unsupported mis.db schema: online_auth has no recognized authorization columns.", isBusy: false, isPermission: false)
        }
        guard schema.usableSchema else {
            return SQLiteOpResult(ok: false, message: "Unsupported mis.db schema version \(schema.schemaVersion ?? "missing").", isBusy: false, isPermission: false)
        }
        let triggers = MisDBBypassPlanner.triggers(for: schema)
        guard !triggers.isEmpty else {
            return SQLiteOpResult(ok: false, message: "No trigger could be generated for this schema.", isBusy: false, isPermission: false)
        }

        let begin = beginImmediate(db)
        if let error = begin.error {
            return SQLiteOpResult(ok: false, message: "Could not start transaction: \(error).",
                                  isBusy: begin.isBusy, isPermission: begin.isPermission)
        }

        func failAndRollback(_ text: String) -> SQLiteOpResult {
            let busy = isBusyError(db)
            let code = primaryErrorCode(db)
            let perm = code == SQLITE_READONLY || code == SQLITE_PERM || isReadonlyOrPermissionFailure(text)
            let rb = rollback(db)
            return SQLiteOpResult(ok: false, message: "\(text)\(rb.map { " (rollback: \($0))" } ?? "").",
                                  isBusy: busy, isPermission: perm)
        }

        var clearedText = ""
        if cleanRejections {
            let bannedUUIDs = schema.hasTable("banned_profile_uuids")
                ? (scalar(db, "SELECT COUNT(*) FROM banned_profile_uuids") ?? 0) : 0
            let bannedHashes = schema.hasTable("banned_cdhashes")
                ? (scalar(db, "SELECT COUNT(*) FROM banned_cdhashes") ?? 0) : 0
            let authCols = schema.tables["online_auth"] ?? []
            let hasRejected = authCols.contains("is_rejected")
            let hasWhole = authCols.contains("is_rejected_by_whole_profile")
            var rejected = 0
            if hasRejected && hasWhole {
                rejected = scalar(db, "SELECT COUNT(*) FROM online_auth WHERE is_rejected != 0 OR is_rejected_by_whole_profile != 0") ?? 0
            } else if hasRejected {
                rejected = scalar(db, "SELECT COUNT(*) FROM online_auth WHERE is_rejected != 0") ?? 0
            } else if hasWhole {
                rejected = scalar(db, "SELECT COUNT(*) FROM online_auth WHERE is_rejected_by_whole_profile != 0") ?? 0
            }
            clearedText = "Cleared \(rejected) rejected auth row(s) and \(bannedUUIDs + bannedHashes) ban row(s); reset auth timers. "
        }

        // Drop every known trigger name, including stale definitions.
        if let error = exec(db, MisDBBypassPlanner.dropSQL(names: managedTriggers)) {
            return failAndRollback("Could not drop old triggers: \(error)")
        }
        if cleanRejections {
            let cleanup = MisDBBypassPlanner.cleanupSQL(for: schema)
            if !cleanup.isEmpty, let error = exec(db, cleanup) {
                return failAndRollback("Could not clear bans/rejections: \(error)")
            }
        }
        // Normalize existing rows in the same transaction so profiles already
        // on disk and existing online-auth state are protected immediately.
        let profileCols = schema.tables["profiles"] ?? []
        var profilesToFix = 0
        if schema.hasColumns("profiles", ["uuid", "team_id", "expires", "is_for_all_devices"]) {
            let localCond = profileCols.contains("is_local") ? " OR is_local IS NOT 0" : ""
            profilesToFix = scalar(db, "SELECT COUNT(*) FROM profiles WHERE expires IS NOT 9223372036854775807 OR is_for_all_devices IS NOT 1\(localCond)") ?? 0
        }
        let authCols = schema.tables["online_auth"] ?? []
        let forcedAuth = MisDBBypassPlanner.forcedAuth.filter { authCols.contains($0.column) }
        var authToFix = 0
        if !forcedAuth.isEmpty {
            let conds = forcedAuth.map { "\($0.column) IS NOT \($0.value)" }.joined(separator: " OR ")
            authToFix = scalar(db, "SELECT COUNT(*) FROM online_auth WHERE \(conds)") ?? 0
        }
        var autoTrustedTeams = 0
        if schema.hasColumns("trusted_team_ids", ["team_id"]),
           schema.hasColumns("profiles", ["team_id"]) {
            autoTrustedTeams = scalar(db, "SELECT COUNT(*) FROM trusted_team_ids WHERE team_id IN (SELECT team_id FROM profiles WHERE team_id IS NOT NULL)") ?? 0
        }
        let normalize = MisDBBypassPlanner.normalizeSQL(for: schema)
        if !normalize.isEmpty, let error = exec(db, normalize) {
            return failAndRollback("Could not normalize existing mis.db rows: \(error)")
        }
        if profilesToFix > 0 { clearedText += "Normalized \(profilesToFix) existing profile(s). " }
        if authToFix > 0 { clearedText += "Reset \(authToFix) existing online-auth row(s). " }
        if autoTrustedTeams > 0 { clearedText += "Removed \(autoTrustedTeams) auto-trusted team row(s). " }
        for check in MisDBBypassPlanner.normalizedVerificationSQL(for: schema, cleanRejections: cleanRejections) {
            let remaining = scalar(db, check.sql) ?? -1
            if remaining != 0 {
                return failAndRollback("Verification failed after normalization (\(check.label): \(remaining) remaining)")
            }
        }
        for trigger in triggers {
            if let error = exec(db, trigger.sql) {
                return failAndRollback("Could not create \(trigger.name): \(error)")
            }
        }
        let defsResult = triggerDefinitions(db)
        if let err = defsResult.error {
            return failAndRollback("Could not verify triggers: \(err)")
        }
        let valid = validTriggerNames(defs: defsResult.defs, expected: triggers)
        guard valid.count == triggers.count else {
            let missing = triggers.map { $0.name }.filter { !valid.contains($0) }
            return failAndRollback("Trigger verification failed (invalid: \(missing.joined(separator: ", ")))")
        }
        if let error = exec(db, "COMMIT") {
            return failAndRollback("Could not commit trigger install: \(error)")
        }
        PendingChange.post(subsystem: "Mis.db", kind: .appRelaunch)
        return SQLiteOpResult(ok: true,
                              message: "Mis.db triggers installed (\(triggers.count) triggers on \(target.label)). \(clearedText)Backup: Documents/ModBackups/MisDB/\(backup.name).",
                              isBusy: false, isPermission: false)
    }

    static func removeBypass(target: MisDBTarget = .primary) -> (ok: Bool, message: String) {
        serialized { removeBypassUnlocked(target: target) }
    }

    private static func removeBypassUnlocked(target: MisDBTarget) -> (ok: Bool, message: String) {
        _ = ensureSandboxAccess()
        let entered = withWindowRequired(target: target) { () -> (ok: Bool, message: String) in
            removeBody(target: target)
        }
        guard let result = entered.value else {
            return (false, windowUnavailableMessage())
        }
        return result
    }

    private static func removeBody(target: MisDBTarget) -> (ok: Bool, message: String) {
        guard FileManager.default.fileExists(atPath: target.path) else {
            return (false, "mis.db was not found at \(target.path).")
        }
        if let fileError = MisDBInspector.isRegularSafeFile(target.path) {
            return (false, "Refusing to modify mis.db: \(fileError).")
        }
        let writableNote = ensureLiveWritableBody(target: target, force: false)

        // Check whether any managed triggers are present before creating a backup
        // so a no-op remove does not leave orphan backups on disk.
        if let ro = openChecked(target.path, readonly: true, createIfMissing: false, busyMS: 1500).0 {
            let defsCheck = triggerDefinitions(ro)
            sqlite3_close(ro)
            if defsCheck.error == nil {
                let present = managedTriggers.filter { defsCheck.defs[$0] != nil }
                if present.isEmpty {
                    return (false, "None of the Vesper triggers are installed on \(target.label).")
                }
            }
        }

        let backupResult = backupLiveDetailedBody(target: target)
        guard let backup = backupResult.backup else {
            return (false, "Could not create a verified mis.db backup on \(target.label) (\(backupResult.error ?? "unknown error")); nothing was changed.")
        }

        var lastError: String?
        var lastPermissionFailure = false
        for attempt in 0..<3 {
            if attempt > 0 {
                _ = ensureSandboxAccess()
                _ = ensureLiveWritableBody(target: target, force: true)
                Thread.sleep(forTimeInterval: 0.2)
            }
            let opened = openChecked(target.path, readonly: false,
                                     createIfMissing: false, busyMS: 4000)
            guard let db = opened.0 else {
                lastError = opened.1 ?? "Could not open mis.db."
                lastPermissionFailure = isReadonlyOrPermissionFailure(lastError ?? "")
                continue
            }
            defer { sqlite3_close(db) }
            let begin = beginImmediate(db)
            if let error = begin.error {
                lastError = "Could not start transaction: \(error)."
                lastPermissionFailure = begin.isPermission
                if !begin.isBusy && !begin.isPermission { break }
                continue
            }
            let before = triggerDefinitions(db)
            if let err = before.error {
                let busy = isBusyError(db)
                let perm = isReadonlyOrPermissionFailure(err)
                let rb = rollback(db)
                lastError = "Could not read installed triggers: \(err)\(rb.map { " (rollback: \($0))" } ?? "")."
                lastPermissionFailure = perm
                if !busy && !perm { break }
                continue
            }
            let installed = managedTriggers.filter { before.defs[$0] != nil }
            if installed.isEmpty {
                _ = rollback(db)
                return (false, "None of the Vesper triggers are installed on \(target.label).")
            }
            if let error = exec(db, MisDBBypassPlanner.dropSQL(names: managedTriggers)) {
                let busy = isBusyError(db)
                let code = primaryErrorCode(db)
                let perm = code == SQLITE_READONLY || code == SQLITE_PERM || isReadonlyOrPermissionFailure(error)
                let rb = rollback(db)
                lastError = "Could not drop triggers: \(error)\(rb.map { " (rollback: \($0))" } ?? "")."
                lastPermissionFailure = perm
                if !busy && !perm { break }
                continue
            }
            let after = triggerDefinitions(db)
            if let err = after.error {
                let busy = isBusyError(db)
                let perm = isReadonlyOrPermissionFailure(err)
                let rb = rollback(db)
                lastError = "Could not verify trigger removal: \(err)\(rb.map { " (rollback: \($0))" } ?? "")."
                lastPermissionFailure = perm
                if !busy && !perm { break }
                continue
            }
            let remaining = managedTriggers.filter { after.defs[$0] != nil }
            guard remaining.isEmpty else {
                let rb = rollback(db)
                lastError = "Trigger verification failed; still present: \(remaining.joined(separator: ", "))\(rb.map { " (rollback: \($0))" } ?? "")."
                break
            }
            if let error = exec(db, "COMMIT") {
                let busy = isBusyError(db)
                let code = primaryErrorCode(db)
                let perm = code == SQLITE_READONLY || code == SQLITE_PERM || isReadonlyOrPermissionFailure(error)
                let rb = rollback(db)
                lastError = "Could not commit trigger removal: \(error)\(rb.map { " (rollback: \($0))" } ?? "")."
                lastPermissionFailure = perm
                if !busy && !perm { break }
                continue
            }
            PendingChange.post(subsystem: "Mis.db", kind: .appRelaunch)
            return (true, "Removed \(installed.count) trigger(s) on \(target.label). Backup: Documents/ModBackups/MisDB/\(backup.name).")
        }
        var message = "Could not remove mis.db triggers on \(target.label): \(lastError ?? "unknown error")."
        if lastPermissionFailure { message += " \(livePermissionSummary(target: target))." }
        message = annotate(message, with: writableNote)
        message += " Backup: Documents/ModBackups/MisDB/\(backup.name)."
        return (false, message)
    }

    // MARK: - All-location operations

    static func existingTargets() -> [MisDBTarget] {
        MisDBLocations.existingTargets().filter { $0.exists }.map { $0.target }
    }

    static func installAll(cleanRejections: Bool) -> (ok: Bool, message: String) {
        serialized {
            let targets = existingTargets()
            guard !targets.isEmpty else {
                return (false, "No mis.db was found at any known location.")
            }
            if targets.count == 1, targets[0] == .primary {
                return installBypassUnlocked(cleanRejections: cleanRejections, target: .primary)
            }
            var messages: [String] = []
            var allOK = true
            var succeeded = 0
            for target in targets {
                let result = installBypassUnlocked(cleanRejections: cleanRejections, target: target)
                if result.ok { succeeded += 1 } else { allOK = false }
                messages.append("[\(target.label)] \(result.message)")
            }
            let header = allOK
                ? "Hardened \(succeeded) mis.db location(s)."
                : "Hardened \(succeeded) of \(targets.count) mis.db location(s); see failures below."
            return (allOK, ([header] + messages).joined(separator: "\n"))
        }
    }

    static func removeAll() -> (ok: Bool, message: String) {
        serialized {
            let targets = existingTargets()
            guard !targets.isEmpty else {
                return (false, "No mis.db was found at any known location.")
            }
            if targets.count == 1, targets[0] == .primary {
                return removeBypassUnlocked(target: .primary)
            }
            var messages: [String] = []
            var allOK = true
            var removedAny = false
            for target in targets {
                let result = removeBypassUnlocked(target: target)
                if result.ok { removedAny = true } else { allOK = false }
                messages.append("[\(target.label)] \(result.message)")
            }
            let header = allOK
                ? "Removed bypass triggers from \(targets.count) location(s)."
                : (removedAny ? "Removed some triggers; see results below." : "No bypass triggers were removed.")
            return (allOK && removedAny, ([header] + messages).joined(separator: "\n"))
        }
    }
}
