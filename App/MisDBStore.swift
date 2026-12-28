import Darwin
import Foundation
import SQLite3
import UIKit

/// Live view of `/private/var/MobileDevice/ProvisioningProfiles/mis.db`.
///
/// On iOS 26+ revocation, expiry and online-auth decisions moved from the
/// MobileIdentityData plists into this SQLite database. Installing the
/// trigger set below keeps `online_auth` rows trusted, blocks ban inserts and
/// stops expired profiles from being removed.
///
/// Trigger logic adapted from khanhduytran0's MissedRevoke gist (iOS 26+),
/// with the guarded delete trigger described in LiveSimBooter's
/// provisioning-cleanup notes so profile replacement no longer hits a foreign
/// key failure.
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
    var error: String?

    var managedTriggerCount: Int {
        let set = Set(triggers)
        return MisDBSQL.managedTriggers.filter { set.contains($0) }.count
    }

    var bypassInstalled: Bool {
        managedTriggerCount == MisDBSQL.managedTriggers.count
    }
}

struct MisDBBackup: Identifiable, Sendable {
    let url: URL
    let byteCount: Int

    var id: String { url.path }
    var name: String { url.deletingLastPathComponent().lastPathComponent }
    var label: String {
        byteCount < 1024 ? "\(byteCount) B"
            : String(format: "%.1f KB", Double(byteCount) / 1024)
    }
}

enum MisDBSQL {
    static let dbPath = "/private/var/MobileDevice/ProvisioningProfiles/mis.db"
    static let dbDirectory = (dbPath as NSString).deletingLastPathComponent

    static var livePaths: [String] {
        [dbPath, dbPath + "-wal", dbPath + "-shm", dbPath + "-journal"]
    }

    /// Run `body` with the mis.db directory-vnode path window open. Nested
    /// calls reuse the outer window; the original directory name is restored
    /// when the outermost call leaves.
    static func withWindow<T>(_ body: () -> T) -> T {
        let entered = withWindowStatus(body)
        return entered.value
    }

    /// Like withWindow, but exposes the enter result: 1 = window open,
    /// 0 = direct writes are fine, -1 = the window could not be opened.
    static func withWindowStatus<T>(_ body: () -> T) -> (status: Int32, value: T) {
        let status = vesper_misdb_window_enter()
        defer { vesper_misdb_window_leave() }
        return (status, body())
    }

    static func windowUnavailableMessage() -> String {
        let detail = vesper_misdb_window_error()
        return detail.isEmpty
            ? "The mis.db path window could not be opened; nothing was changed."
            : "The mis.db path window could not be opened (\(detail)); nothing was changed."
    }

    /// The database and any WAL/SHM/journal sidecars are usually root-owned or
    /// sit in a root-owned directory. SQLite needs write access to the live
    /// database, its sidecars and the containing directory (to create or
    /// remove WAL/SHM files). Only requests ownership when access() shows a
    /// blocker; `force` is used after an open/write returned a permission error.
    static func ensureLiveWritable(force: Bool = false) -> String? {
        let entered = withWindowStatus { ensureLiveWritableBody(force: force) }
        if entered.status < 0 { return windowUnavailableMessage() }
        return entered.value
    }

    private static func ensureLiveWritableBody(force: Bool) -> String? {
        let fm = FileManager.default
        let existing = livePaths.filter { fm.fileExists(atPath: $0) }
        // Even with no visible sidecars, the folder may need ownership (to
        // create WAL/SHM files or to make mis.db itself reachable).
        if existing.isEmpty && !force && !fm.fileExists(atPath: dbDirectory) {
            return nil
        }
        return FileTools.makeWritable(items: existing,
                                      parent: dbDirectory,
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

    /// Re-run the Terminus sandbox bypass (with its panic/cooldown guards)
    /// when the process sandbox still blocks protected paths. Safe to call
    /// from background work; returns true if access is live afterwards.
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

    /// uid/gid/mode/flags/errno/writability, real write/open probes, xattr/ACL,
    /// filesystem type and sandbox probe state for the live DB, its sidecars and
    /// folder. Included in write failures so the exact blocker is visible without
    /// a log.
    static func livePermissionSummary() -> String {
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
            let accessOK = access(path, W_OK) == 0
            let accessCode = errno
            let write = accessOK
                ? "writable"
                : "not-writable(errno \(accessCode) \(String(cString: strerror(accessCode))))"

            var probeText: String
            if isDirectory {
                let probe = path + "/.vesper_sbx_probe"
                errno = 0
                var fd = Darwin.open(probe, O_WRONLY | O_CREAT | O_EXCL, 0600)
                if fd < 0 && errno == EEXIST {
                    errno = 0
                    fd = Darwin.open(probe, O_WRONLY | O_CLOEXEC)
                }
                if fd >= 0 {
                    close(fd)
                    errno = 0
                    if unlink(probe) == 0 {
                        probeText = "probe=writable"
                    } else {
                        let code = errno
                        probeText = "probe=writable unlink=errno \(code) \(String(cString: strerror(code)))"
                    }
                } else {
                    let code = errno
                    probeText = "probe=errno \(code) \(String(cString: strerror(code)))"
                }
            } else {
                errno = 0
                let fd = Darwin.open(path, O_WRONLY)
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
            let namesSize = listxattr(path, nil, 0, 0)
            if namesSize >= 0 {
                let aclSize = getxattr(path, "com.apple.system.Security", nil, 0, 0, 0)
                let aclCode = errno
                let acl = aclSize >= 0
                    ? "acl=\(aclSize)B"
                    : "acl=errno \(aclCode)"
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
        parts.append(describe(dbDirectory, isDirectory: true))
        parts.append(contentsOf: livePaths.map { describe($0, isDirectory: false) })
        return parts.joined(separator: "; ")
    }

    static let managedTriggers: [String] = [
        "trigger_block_insert_banned_uuids",
        "trigger_block_insert_banned_cdhashes",
        "override_online_auth",
        "trigger_update_bypass_ppq",
        "trigger_block_delete_online_auth",
        "trigger_block_delete_trusted_team_ids",
        "trigger_bypass_expire_profiles",
        "trigger_block_delete_profiles"
    ]

    static let dropSQL: String = managedTriggers
        .map { "DROP TRIGGER IF EXISTS \($0);" }
        .joined(separator: "\n")

    /// Trigger set. The delete blocker is guarded by parent existence so a
    /// cascade from a profile replacement can finish, while a direct
    /// online-auth-agent revoke delete is still rejected.
    static let installSQL: String = #"""
    CREATE TRIGGER IF NOT EXISTS trigger_block_insert_banned_uuids
    BEFORE INSERT ON banned_profile_uuids
    BEGIN
        SELECT RAISE(IGNORE);
    END;
    CREATE TRIGGER IF NOT EXISTS trigger_block_insert_banned_cdhashes
    BEFORE INSERT ON banned_cdhashes
    BEGIN
        SELECT RAISE(IGNORE);
    END;
    CREATE TRIGGER IF NOT EXISTS override_online_auth
    AFTER INSERT ON online_auth
    BEGIN
        UPDATE online_auth
        SET
            grace_period = 2147483647,
            last_success_monotonic_time = 9223372036854775807,
            last_success_reset_count = 0,
            is_rejected = 0,
            is_rejected_by_whole_profile = 0
        WHERE uuid = NEW.uuid;
        SELECT RAISE(FAIL, "Trolled online_auth insert")
        WHERE NEW.is_rejected = 1 OR NEW.is_rejected_by_whole_profile = 1;
    END;
    CREATE TRIGGER IF NOT EXISTS trigger_update_bypass_ppq
    BEFORE UPDATE ON online_auth
    BEGIN
        UPDATE online_auth
        SET
            grace_period = 2147483647,
            last_success_monotonic_time = 9223372036854775807,
            last_success_reset_count = 0,
            is_rejected = 0,
            is_rejected_by_whole_profile = 0
        WHERE uuid = NEW.uuid;
        SELECT RAISE(FAIL, "Trolled online_auth update")
        WHERE NEW.is_rejected = 1 OR NEW.is_rejected_by_whole_profile = 1;
        SELECT RAISE(IGNORE);
    END;
    CREATE TRIGGER IF NOT EXISTS trigger_block_delete_online_auth
    BEFORE DELETE ON online_auth
    WHEN EXISTS (SELECT 1 FROM profiles WHERE uuid = OLD.uuid)
    BEGIN
        SELECT RAISE(FAIL, "Trolled online_auth delete");
    END;
    CREATE TRIGGER IF NOT EXISTS trigger_block_delete_trusted_team_ids
    BEFORE DELETE ON trusted_team_ids
    BEGIN
        INSERT OR IGNORE INTO trusted_team_ids (team_id, signature) VALUES (OLD.team_id, NULL);
        SELECT RAISE(IGNORE);
    END;
    CREATE TRIGGER IF NOT EXISTS trigger_bypass_expire_profiles
    BEFORE INSERT ON profiles
    BEGIN
        INSERT OR IGNORE INTO trusted_team_ids (team_id, signature)
            SELECT NEW.team_id, NULL
            WHERE NEW.is_for_all_devices = 0;
        INSERT OR IGNORE INTO profiles (uuid, team_id, install_time, name, expires, is_for_all_devices, is_apple_internal, is_local, is_beta, cms_blob, is_der)
            VALUES (NEW.uuid, NEW.team_id, NEW.install_time, NEW.name, 9223372036854775807, 1, NEW.is_apple_internal, 0, NEW.is_beta, NEW.cms_blob, NEW.is_der);
        SELECT RAISE(IGNORE);
    END;
    CREATE TRIGGER IF NOT EXISTS trigger_block_delete_profiles
    BEFORE DELETE ON profiles
    BEGIN
        SELECT RAISE(IGNORE);
    END;
    """#

    static let cleanupSQL: String = #"""
    DELETE FROM banned_profile_uuids;
    DELETE FROM banned_cdhashes;
    DELETE FROM online_auth WHERE is_rejected != 0 OR is_rejected_by_whole_profile != 0;
    UPDATE online_auth
    SET
        grace_period = 2147483647,
        last_success_monotonic_time = 9223372036854775807,
        last_success_reset_count = 0,
        is_rejected = 0,
        is_rejected_by_whole_profile = 0;
    """#

    // MARK: - SQLite plumbing

    static func lastError(_ db: OpaquePointer?) -> String {
        guard let db, let text = sqlite3_errmsg(db) else { return "SQLite error" }
        return String(cString: text)
    }

    static func open(_ path: String, readonly: Bool, busyMS: Int32 = 4000) -> (OpaquePointer?, String?) {
        var db: OpaquePointer?
        let base: Int32 = readonly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        let rc = sqlite3_open_v2(path, &db, base | SQLITE_OPEN_FULLMUTEX, nil)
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

    /// Request APFS ownership for the live database, its sidecars and parent
    /// directory. Used after an open, query or backup permission failure.
    static func ownershipFallback(for sourcePath: String, force: Bool) -> String? {
        let fm = FileManager.default
        let parent = (sourcePath as NSString).deletingLastPathComponent
        let sidecars = [sourcePath, sourcePath + "-wal", sourcePath + "-shm",
                        sourcePath + "-journal"].filter { fm.fileExists(atPath: $0) }
        return FileTools.makeWritable(items: sidecars, parent: parent,
                                      forceItems: force,
                                      forceParent: true)
    }

    private static func removeDatabaseFiles(at path: String) {
        let fm = FileManager.default
        for suffix in ["-wal", "-shm", "-journal", ""] {
            try? fm.removeItem(atPath: path + suffix)
        }
    }

    /// Copy a database with SQLite's online backup API. Works on a live WAL
    /// database held open by misagent / online-auth-agent. The source is
    /// opened read-only so backups work when the live file is not writable.
    /// Opening or reading a WAL database can still need directory/-shm access
    /// and locks; permission and busy failures request ownership and retry.
    /// `removeDestination` is false when restoring into an existing live
    /// database (the backup API overwrites its contents in place).
    static func backupDatabase(from sourcePath: String, to destinationPath: String,
                               removeDestination: Bool = true) -> String? {
        let entered = withWindowStatus {
            backupDatabaseBody(from: sourcePath, to: destinationPath,
                               removeDestination: removeDestination)
        }
        if entered.status < 0, entered.value != nil {
            return "\(entered.value ?? ""); \(windowUnavailableMessage())"
        }
        return entered.value
    }

    private static func backupDatabaseBody(from sourcePath: String, to destinationPath: String,
                               removeDestination: Bool) -> String? {
        let fm = FileManager.default
        var ownNote: String?
        var sourceForceTried = false
        var destForceTried = false
        var sourceReadonly = true
        var lastMessage = "Backup failed."

        for attempt in 0..<4 {
            if removeDestination {
                removeDatabaseFiles(at: destinationPath)
            }

            var (source, sourceErr) = open(sourcePath, readonly: sourceReadonly, busyMS: 5000)
            if source == nil, ensureSandboxAccess(), !sourceForceTried {
                sourceForceTried = true
                let note = ownershipFallback(for: sourcePath, force: true)
                if let note { ownNote = note }
                (source, sourceErr) = open(sourcePath, readonly: true, busyMS: 5000)
                if source == nil {
                    // Some WAL states need a read-write open to create -shm;
                    // the ownership change above makes that safe.
                    sourceReadonly = false
                    (source, sourceErr) = open(sourcePath, readonly: false, busyMS: 5000)
                }
            }
            guard let source else {
                return annotate(sourceErr ?? "Could not open source database.", with: ownNote)
            }

            let (destination, destErr) = open(destinationPath, readonly: false, busyMS: 5000)
            guard let destination else {
                var message = annotate(destErr ?? "Could not open destination database.", with: ownNote)
                sqlite3_close(source)
                if !destForceTried && ensureSandboxAccess() && destinationPath == dbPath {
                    destForceTried = true
                    let note = ensureLiveWritable(force: true)
                    if let note { ownNote = note }
                    usleep(150_000)
                    continue
                }
                if destinationPath == dbPath {
                    message += " \(livePermissionSummary())"
                }
                return message
            }

            guard let backup = sqlite3_backup_init(destination, "main", source, "main") else {
                let message = lastError(destination)
                let code = sqlite3_errcode(destination)
                sqlite3_close(destination)
                sqlite3_close(source)
                if (code == SQLITE_BUSY || code == SQLITE_LOCKED) && attempt < 3 {
                    usleep(250_000)
                    continue
                }
                let retryDestination = destinationPath == dbPath &&
                    !destForceTried && isReadonlyOrPermissionFailure(message)
                if retryDestination && ensureSandboxAccess() {
                    destForceTried = true
                    let note = ensureLiveWritable(force: true)
                    if let note { ownNote = note }
                    usleep(150_000)
                    continue
                }
                if !sourceForceTried && ensureSandboxAccess() {
                    sourceForceTried = true
                    let note = ownershipFallback(for: sourcePath, force: true)
                    if let note { ownNote = note }
                    continue
                }
                return annotate(message, with: ownNote)
            }

            var step = sqlite3_backup_step(backup, -1)
            var busyRetries = 0
            while step == SQLITE_BUSY || step == SQLITE_LOCKED {
                if busyRetries >= 8 { break }
                busyRetries += 1
                usleep(200_000)
                step = sqlite3_backup_step(backup, -1)
            }
            let finish = sqlite3_backup_finish(backup)
            let destCode = sqlite3_errcode(destination)
            if step == SQLITE_DONE && finish == SQLITE_OK {
                if !removeDestination {
                    // Best effort: fold WAL pages into the main file so a
                    // later check sees restored data while agents hold it open.
                    _ = exec(destination, "PRAGMA wal_checkpoint(TRUNCATE);")
                } else {
                    // Keep backup copies as a single self-contained file.
                    _ = exec(destination, "PRAGMA journal_mode=DELETE;")
                }
                sqlite3_close(destination)
                sqlite3_close(source)
                return nil
            }

            lastMessage = step != SQLITE_DONE
                ? "Backup step failed (code \(step)): \(lastError(destination))"
                : "Backup finish failed (code \(finish)): \(lastError(destination))"
            let busy = step == SQLITE_BUSY || step == SQLITE_LOCKED ||
                destCode == SQLITE_BUSY || destCode == SQLITE_LOCKED
            sqlite3_close(destination)
            sqlite3_close(source)
            if busy && attempt < 3 {
                usleep(300_000)
                continue
            }
            if destinationPath == dbPath && !destForceTried &&
                (isReadonlyOrPermissionFailure(lastMessage) || destCode == SQLITE_READONLY) &&
                ensureSandboxAccess() {
                destForceTried = true
                let note = ensureLiveWritable(force: true)
                if let note { ownNote = note }
                usleep(150_000)
                continue
            }
            if !sourceForceTried && ensureSandboxAccess() {
                sourceForceTried = true
                let note = ownershipFallback(for: sourcePath, force: true)
                if let note { ownNote = note }
                continue
            }
            return annotate(lastMessage, with: ownNote)
        }
        return annotate(lastMessage, with: ownNote)
    }

    /// Confirm a file is a healthy mis.db before trusting it as a restore source.
    static func verifyDatabase(_ path: String) -> String? {
        let (db, openErr) = open(path, readonly: true, busyMS: 1500)
        guard let db else { return openErr ?? "Could not open database." }
        defer { sqlite3_close(db) }
        let check = textScalar(db, "PRAGMA quick_check")
        guard let check, check.lowercased() == "ok" else {
            let reason = check ?? lastError(db)
            return "quick_check did not pass (\(reason))."
        }
        let tables = scalar(db, "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('profiles','online_auth')") ?? 0
        guard tables == 2 else { return "not a mis.db schema (missing profiles/online_auth)." }
        return nil
    }

    // MARK: - Read

    private static func statusFrom(_ db: OpaquePointer) -> (status: MisDBStatus, error: String?) {
        var st = MisDBStatus()
        st.checked = true
        st.exists = true
        st.accessible = true

        let schema = queryText(db, "SELECT value FROM settings WHERE name='databaseSchemaVersion' LIMIT 1")
        if let error = schema.error { return (st, error) }
        st.schemaVersion = schema.value
        let profiles = queryInt(db, "SELECT COUNT(*) FROM profiles")
        if let error = profiles.error { return (st, error) }
        st.profileCount = profiles.value ?? 0
        let auth = queryInt(db, "SELECT COUNT(*) FROM online_auth")
        if let error = auth.error { return (st, error) }
        st.onlineAuthCount = auth.value ?? 0
        let rejected = queryInt(db, "SELECT COUNT(*) FROM online_auth WHERE is_rejected != 0 OR is_rejected_by_whole_profile != 0")
        if let error = rejected.error { return (st, error) }
        st.rejectedCount = rejected.value ?? 0
        let bannedUUIDs = queryInt(db, "SELECT COUNT(*) FROM banned_profile_uuids")
        if let error = bannedUUIDs.error { return (st, error) }
        st.bannedUUIDCount = bannedUUIDs.value ?? 0
        let bannedHashes = queryInt(db, "SELECT COUNT(*) FROM banned_cdhashes")
        if let error = bannedHashes.error { return (st, error) }
        st.bannedHashCount = bannedHashes.value ?? 0
        let triggers = queryStrings(db, "SELECT name FROM sqlite_master WHERE type='trigger' ORDER BY name")
        if let error = triggers.error { return (st, error) }
        st.triggers = triggers.values
        if st.schemaVersion == nil && st.triggers.isEmpty && st.profileCount == 0 {
            st.error = "mis.db opened but has no recognisable schema."
        }
        return (st, nil)
    }

    static func status() -> MisDBStatus {
        var st = MisDBStatus()
        st.checked = true
        guard FileManager.default.fileExists(atPath: dbPath) else { return st }
        st.exists = true
        // Try a direct read-only open and query first; when the tokens already
        // cover reads this avoids bringing up a kernel session just to show
        // status.
        let direct = open(dbPath, readonly: true, busyMS: 700)
        if let db = direct.0 {
            let first = statusFrom(db)
            sqlite3_close(db)
            if let readError = first.error {
                if vesper_has_sandbox_access() {
                    // A WAL/sidecar sandbox failure can surface only at query
                    // time; retry the whole open+query inside the path window.
                    return withWindow { statusBody() }
                }
                var out = first.status
                out.error = readError
                return out
            }
            return first.status
        }
        if vesper_has_sandbox_access() {
            return withWindow { statusBody() }
        }
        st.error = direct.1 ?? "Could not open mis.db."
        return st
    }

    /// Copy mis.db and its WAL/journal sidecars into a private temporary
    /// folder and read that copy. Lets status display work without changing
    /// ownership of the live files. Returns nil when the copy cannot be made
    /// or read, in which case the caller falls back to the existing path.
    private static func statusFromSnapshot() -> MisDBStatus? {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vesper-misdb-status-\(UUID().uuidString)", isDirectory: true)
        guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else {
            return nil
        }
        defer { try? fm.removeItem(at: dir) }
        let copy = dir.appendingPathComponent("mis.db")
        for suffix in ["-wal", "-journal"] {
            let src = dbPath + suffix
            if fm.fileExists(atPath: src) {
                do { try fm.copyItem(atPath: src, toPath: copy.path + suffix) }
                catch { return nil }
            }
        }
        do { try fm.copyItem(atPath: dbPath, toPath: copy.path) }
        catch { return nil }
        let (snapshotDB, _) = open(copy.path, readonly: true, busyMS: 500)
        guard let db = snapshotDB else { return nil }
        let result = statusFrom(db)
        sqlite3_close(db)
        if result.error != nil { return nil }
        return result.status
    }

    /// Open and read mis.db. Must run inside `withWindow` so any ownership
    /// fallback and the retried open/query all execute while a path window
    /// (when one is needed) is open.
    private static func statusBody() -> MisDBStatus {
        var st = MisDBStatus()
        st.checked = true
        st.exists = true
        var ownNote: String?

        var (dbOpt, openErr) = open(dbPath, readonly: true, busyMS: 700)
        if dbOpt == nil {
            // Prefer reading a private snapshot over mutating ownership just
            // to display status. Fall back to ownership only if copying fails.
            if let snapshot = statusFromSnapshot() { return snapshot }
            ownNote = ensureLiveWritable(force: false)
            (dbOpt, openErr) = open(dbPath, readonly: true, busyMS: 700)
            if dbOpt == nil {
                (dbOpt, openErr) = open(dbPath, readonly: false, busyMS: 700)
            }
        }
        guard let db = dbOpt else {
            st.error = annotate(openErr ?? "Could not open mis.db.", with: ownNote)
            return st
        }
        let first = statusFrom(db)
        sqlite3_close(db)
        if let readError = first.error {
            // A readonly connection can open a root-owned WAL database yet fail
            // on the first query; try a non-mutating snapshot before forcing
            // ownership/dir access and retrying once.
            if let snapshot = statusFromSnapshot() { return snapshot }
            let forceNote = ensureLiveWritable(force: true)
            if let forceNote { ownNote = forceNote }
            var (db2, err2) = open(dbPath, readonly: true, busyMS: 700)
            if db2 == nil { (db2, err2) = open(dbPath, readonly: false, busyMS: 700) }
            guard let db2 else {
                var out = first.status
                out.error = annotate(readError, with: ownNote)
                return out
            }
            let second = statusFrom(db2)
            sqlite3_close(db2)
            if let secondError = second.error {
                var out = second.status
                out.error = annotate(secondError, with: ownNote)
                return out
            }
            return second.status
        }
        return first.status
    }

    // MARK: - Write

    private struct WriteAttemptResult {
        let ok: Bool
        let message: String
        let retryable: Bool
    }

    private static func installOn(_ db: OpaquePointer, cleanRejections: Bool,
                                  backupName: String) -> WriteAttemptResult {
        _ = exec(db, "PRAGMA foreign_keys = ON;")
        if let error = exec(db, "BEGIN IMMEDIATE;") {
            return WriteAttemptResult(ok: false,
                message: "Could not lock mis.db (\(error)). Nothing was changed.",
                retryable: isReadonlyOrPermissionFailure(error))
        }

        func fail(_ reason: String) -> WriteAttemptResult {
            _ = exec(db, "ROLLBACK;")
            return WriteAttemptResult(ok: false,
                message: reason + " Backup: Documents/ModBackups/MisDB/\(backupName).",
                retryable: isReadonlyOrPermissionFailure(reason))
        }

        if let error = exec(db, dropSQL) {
            return fail("Could not reset existing triggers: \(error).")
        }

        var cleared = ""
        if cleanRejections {
            let rejected = scalar(db, "SELECT COUNT(*) FROM online_auth WHERE is_rejected != 0 OR is_rejected_by_whole_profile != 0") ?? 0
            let banned = (scalar(db, "SELECT COUNT(*) FROM banned_profile_uuids") ?? 0)
                + (scalar(db, "SELECT COUNT(*) FROM banned_cdhashes") ?? 0)
            if let error = exec(db, cleanupSQL) {
                return fail("Could not clear existing rejections: \(error).")
            }
            cleared = " Cleared \(rejected) rejected auth row(s) and \(banned) ban row(s); reset auth timers."
        }

        if let error = exec(db, installSQL) {
            return fail("Could not create the trigger set: \(error).")
        }

        // Prove all eight triggers exist before committing.
        let created = Set(stringList(db, "SELECT name FROM sqlite_master WHERE type='trigger'"))
        let missing = managedTriggers.filter { !created.contains($0) }
        guard missing.isEmpty else {
            return fail("Trigger verification failed; missing: \(missing.joined(separator: ", ")).")
        }

        if let error = exec(db, "COMMIT;") {
            _ = exec(db, "ROLLBACK;")
            return WriteAttemptResult(ok: false,
                message: "Commit failed: \(error). Backup: Documents/ModBackups/MisDB/\(backupName).",
                retryable: isReadonlyOrPermissionFailure(error))
        }
        return WriteAttemptResult(ok: true,
            message: "Mis.db bypass installed (8 triggers).\(cleared) Backup: Documents/ModBackups/MisDB/\(backupName).",
            retryable: false)
    }

    static func installBypass(cleanRejections: Bool) -> (ok: Bool, message: String) {
        guard FileManager.default.fileExists(atPath: dbPath) else {
            return (false, "mis.db was not found at \(dbPath).")
        }
        _ = ensureSandboxAccess()
        let entered = withWindowStatus {
            installBypassBody(cleanRejections: cleanRejections)
        }
        if entered.status < 0, !entered.value.ok {
            return (false, "\(entered.value.message) \(windowUnavailableMessage())")
        }
        return entered.value
    }

    private static func installBypassBody(cleanRejections: Bool) -> (ok: Bool, message: String) {
        // Make mis.db (and its WAL/SHM/dir) writable before SQLite opens it.
        _ = ensureSandboxAccess()
        var ownNote = ensureLiveWritable(force: false)
        // Always take a verified backup before changing the live database.
        let backedUp = backupLiveDetailed()
        guard let backup = backedUp.backup else {
            let detail = backedUp.error ?? "unknown error"
            return (false, "Could not create a verified mis.db backup (\(detail)); nothing was changed.")
        }
        let backupName = backup.name

        // SQLite silently falls back to a read-only connection when O_RDWR is
        // denied, which only surfaces later as "attempt to write a readonly
        // database" at CREATE TRIGGER. open() rejects that connection now,
        // and any read-only/permission error triggers a forced ownership
        // retry (including files/sidecars recreated by a daemon).
        for attempt in 0..<3 {
            let (dbOpt, openErr) = open(dbPath, readonly: false, busyMS: 5000)
            guard let db = dbOpt else {
                if attempt < 2, ensureSandboxAccess() {
                    let forced = ensureLiveWritable(force: true)
                    if let forced { ownNote = forced }
                    usleep(200_000)
                    continue
                }
                let detail = "\(openErr ?? "unknown error"). \(livePermissionSummary())"
                return (false, annotate("Could not open mis.db for writing: \(detail)", with: ownNote))
            }
            let result = installOn(db, cleanRejections: cleanRejections,
                                   backupName: backupName)
            sqlite3_close(db)
            if result.ok { return (true, result.message) }
            if result.retryable && attempt < 2 && ensureSandboxAccess() {
                let forced = ensureLiveWritable(force: true)
                if let forced { ownNote = forced }
                usleep(200_000)
                continue
            }
            let suffix = result.retryable ? " \(livePermissionSummary())" : ""
            return (false, annotate(result.message + suffix, with: ownNote))
        }
        return (false, annotate(
            "Could not write mis.db after retrying ownership and permissions. \(livePermissionSummary())",
            with: ownNote))
    }

    private static func removeOn(_ db: OpaquePointer) -> WriteAttemptResult {
        let before = Set(stringList(db, "SELECT name FROM sqlite_master WHERE type='trigger'"))
        let present = managedTriggers.filter { before.contains($0) }
        guard !present.isEmpty else {
            return WriteAttemptResult(ok: false,
                message: "None of the Vesper bypass triggers are installed.",
                retryable: false)
        }
        if let error = exec(db, "BEGIN IMMEDIATE;") {
            return WriteAttemptResult(ok: false,
                message: "Could not lock mis.db: \(error).",
                retryable: isReadonlyOrPermissionFailure(error))
        }
        if let error = exec(db, dropSQL) {
            _ = exec(db, "ROLLBACK;")
            return WriteAttemptResult(ok: false,
                message: "Could not drop triggers: \(error).",
                retryable: isReadonlyOrPermissionFailure(error))
        }
        if let error = exec(db, "COMMIT;") {
            _ = exec(db, "ROLLBACK;")
            return WriteAttemptResult(ok: false,
                message: "Commit failed: \(error).",
                retryable: isReadonlyOrPermissionFailure(error))
        }
        return WriteAttemptResult(ok: true,
            message: "Removed \(present.count) bypass trigger(s). The last backup is kept in Documents/ModBackups/MisDB.",
            retryable: false)
    }

    static func removeBypass() -> (ok: Bool, message: String) {
        guard FileManager.default.fileExists(atPath: dbPath) else {
            return (false, "mis.db was not found at \(dbPath).")
        }
        _ = ensureSandboxAccess()
        let entered = withWindowStatus { removeBypassBody() }
        if entered.status < 0, !entered.value.ok {
            return (false, "\(entered.value.message) \(windowUnavailableMessage())")
        }
        return entered.value
    }

    private static func removeBypassBody() -> (ok: Bool, message: String) {
        _ = ensureSandboxAccess()
        var ownNote = ensureLiveWritable(force: false)
        for attempt in 0..<3 {
            let (dbOpt, openErr) = open(dbPath, readonly: false, busyMS: 5000)
            guard let db = dbOpt else {
                if attempt < 2, ensureSandboxAccess() {
                    let forced = ensureLiveWritable(force: true)
                    if let forced { ownNote = forced }
                    usleep(200_000)
                    continue
                }
                let detail = "\(openErr ?? "unknown error"). \(livePermissionSummary())"
                return (false, annotate("Could not open mis.db for writing: \(detail)", with: ownNote))
            }
            let result = removeOn(db)
            sqlite3_close(db)
            if result.ok { return (true, result.message) }
            if result.retryable && attempt < 2 && ensureSandboxAccess() {
                let forced = ensureLiveWritable(force: true)
                if let forced { ownNote = forced }
                usleep(200_000)
                continue
            }
            let suffix = result.retryable ? " \(livePermissionSummary())" : ""
            return (false, annotate(result.message + suffix, with: ownNote))
        }
        return (false, annotate(
            "Could not write mis.db after retrying ownership and permissions. \(livePermissionSummary())",
            with: ownNote))
    }

    /// Last-resort snapshot: copy mis.db plus its WAL/journal sidecars and
    /// verify the copy by opening it through SQLite. Replaying the WAL on the
    /// verified copy yields a consistent database even if the online backup
    /// API is blocked by locks or a read-only WAL connection.
    static func rawSnapshotBackup(to dir: URL) -> String? {
        let entered = withWindowStatus { rawSnapshotBackupBody(to: dir) }
        if entered.status < 0 {
            return entered.value.map { "\($0); \(windowUnavailableMessage())" }
                ?? windowUnavailableMessage()
        }
        return entered.value
    }

    private static func rawSnapshotBackupBody(to dir: URL) -> String? {
        let fm = FileManager.default
        let destination = dir.appendingPathComponent("mis.db")
        if ensureSandboxAccess() {
            _ = FileTools.makeReadable([dbPath, dbPath + "-wal", dbPath + "-journal"])
        }
        var lastVerification = "copy failed"
        for attempt in 0..<2 {
            removeDatabaseFiles(at: destination.path)
            do {
                if fm.fileExists(atPath: dbPath + "-wal") {
                    try fm.copyItem(atPath: dbPath + "-wal", toPath: destination.path + "-wal")
                }
                if fm.fileExists(atPath: dbPath + "-journal") {
                    try fm.copyItem(atPath: dbPath + "-journal", toPath: destination.path + "-journal")
                }
                try fm.copyItem(atPath: dbPath, toPath: destination.path)
            } catch {
                return "raw snapshot copy failed: \(error.localizedDescription)"
            }
            if let verifyError = verifyDatabase(destination.path) {
                lastVerification = verifyError
                if attempt == 0 { usleep(200_000) }
            } else {
                try? fm.removeItem(atPath: destination.path + "-shm")
                return nil
            }
        }
        return "raw snapshot did not verify: \(lastVerification)"
    }

    static func backupLiveDetailed() -> (backup: MisDBBackup?, error: String?) {
        guard FileManager.default.fileExists(atPath: dbPath) else {
            return (nil, "mis.db was not found at \(dbPath).")
        }
        _ = ensureSandboxAccess()
        let entered = withWindowStatus { backupLiveDetailedBody() }
        if entered.status < 0 {
            let earlier = entered.value.error.map { "\($0); " } ?? ""
            return (nil, "\(earlier)\(windowUnavailableMessage())")
        }
        return entered.value
    }

    private static func backupLiveDetailedBody() -> (backup: MisDBBackup?, error: String?) {
        let fm = FileManager.default
        let parent = FileTools.backupFolder(for: "MisDB")
        guard let dir = FileTools.uniqueDirectory(in: parent, stamp: FileTools.stamp()) else {
            return (nil, "Could not create a backup folder in Documents/ModBackups/MisDB.")
        }
        let destination = dir.appendingPathComponent("mis.db")

        var ownNote: String?
        if ensureSandboxAccess() {
            ownNote = ensureLiveWritable(force: false)
        }
        var onlineError = backupDatabase(from: dbPath, to: destination.path)
        if onlineError != nil, ensureSandboxAccess() {
            let forced = ensureLiveWritable(force: true)
            if let forced { ownNote = forced }
            for suffix in ["-wal", "-shm", "-journal", ""] {
                try? fm.removeItem(atPath: destination.path + suffix)
            }
            onlineError = backupDatabase(from: dbPath, to: destination.path)
        }

        if let onlineError {
            let rawError = rawSnapshotBackup(to: dir)
            if let rawError {
                try? fm.removeItem(at: dir)
                let online = annotate(onlineError, with: ownNote)
                return (nil, "online backup failed (\(online)); \(rawError)")
            }
        } else if let verifyError = verifyDatabase(destination.path) {
            let rawError = rawSnapshotBackup(to: dir)
            if let rawError {
                try? fm.removeItem(at: dir)
                return (nil, "backup verification failed (\(verifyError)); \(rawError)")
            }
        }

        let size = (FileTools.readData(destination.path) ?? Data()).count
        return (MisDBBackup(url: destination, byteCount: size), nil)
    }

    static func backupLive() -> MisDBBackup? {
        backupLiveDetailed().backup
    }

    static func restore(from backupURL: URL) -> (ok: Bool, message: String) {
        let source = backupURL.path
        guard FileManager.default.fileExists(atPath: source) else {
            return (false, "The backup database is missing.")
        }
        if let error = verifyDatabase(source) {
            return (false, "Backup rejected: \(error)")
        }
        _ = ensureSandboxAccess()
        let entered = withWindowStatus { restoreBody(from: backupURL) }
        if entered.status < 0, !entered.value.ok {
            return (false, "\(entered.value.message) \(windowUnavailableMessage())")
        }
        return entered.value
    }

    private static func restoreBody(from backupURL: URL) -> (ok: Bool, message: String) {
        let source = backupURL.path
        let ownNote = ensureLiveWritable(force: false)
        // Keep a verified safety copy of the live database before replacing
        // it; if that copy cannot be made, do not touch the live file.
        let safety = backupLiveDetailed()
        guard let safetyBackup = safety.backup else {
            return (false, annotate(
                "Restore cancelled: could not back up the current mis.db first (\(safety.error ?? "unknown error")).",
                with: ownNote))
        }
        if let error = backupDatabase(from: source, to: dbPath,
                                      removeDestination: false) {
            let rollback = backupDatabase(from: safetyBackup.url.path, to: dbPath,
                                          removeDestination: false)
            let rollbackNote = rollback == nil
                ? " The previous database was restored from the safety backup."
                : " Rolling back from the safety backup also failed (\(rollback ?? "unknown")); restore it manually from \(safetyBackup.url.path)."
            return (false, annotate("Restore failed: \(error). \(livePermissionSummary()).\(rollbackNote)",
                                    with: ownNote))
        }
        if let error = verifyDatabase(dbPath) {
            let rollback = backupDatabase(from: safetyBackup.url.path, to: dbPath,
                                          removeDestination: false)
            let rollbackVerified = rollback == nil && verifyDatabase(dbPath) == nil
            let rollbackNote = rollbackVerified
                ? " The previous database was restored from the safety backup."
                : " Rolling back from the safety backup failed; restore it manually from \(safetyBackup.url.path)."
            return (false, annotate("Restore wrote mis.db but verification failed: \(error).\(rollbackNote)",
                                    with: ownNote))
        }
        return (true, "Restored mis.db from \(backupURL.deletingLastPathComponent().lastPathComponent). Reboot or relaunch affected apps to be safe.")
    }

    static func listBackups() -> [MisDBBackup] {
        let fm = FileManager.default
        let root = FileTools.backupFolder(for: "MisDB")
        guard let dirs = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        return dirs
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .compactMap { dir -> MisDBBackup? in
                let db = dir.appendingPathComponent("mis.db")
                guard fm.fileExists(atPath: db.path) else { return nil }
                let size = (FileTools.readData(db.path) ?? Data()).count
                return MisDBBackup(url: db, byteCount: size)
            }
            .sorted { $0.name > $1.name }
    }
}

@MainActor
final class MisDBStore: ObservableObject {
    @Published private(set) var status = MisDBStatus()
    @Published private(set) var backups: [MisDBBackup] = []
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false

    func refresh() {
        guard !isBusy else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let nextStatus = MisDBSQL.status()
            let nextBackups = MisDBSQL.listBackups()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isBusy else { return }
                self.status = nextStatus
                self.backups = nextBackups
            }
        }
    }

    func backupNow() {
        guard !isBusy else { return }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = MisDBSQL.backupLiveDetailed()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                if let backup = result.backup {
                    self.banner = "Saved a verified copy of mis.db to Documents/ModBackups/MisDB/\(backup.name)."
                    self.bannerIsError = false
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                } else {
                    self.banner = "Could not back up mis.db: \(result.error ?? "unknown error"). Nothing was changed."
                    self.bannerIsError = true
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
                self.refresh()
            }
        }
    }

    func installBypass(cleanRejections: Bool) {
        guard !isBusy else { return }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = MisDBSQL.installBypass(cleanRejections: cleanRejections)
            DispatchQueue.main.async { [weak self] in
                self?.apply(result)
            }
        }
    }

    func removeBypass() {
        guard !isBusy else { return }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = MisDBSQL.removeBypass()
            DispatchQueue.main.async { [weak self] in
                self?.apply(result)
            }
        }
    }

    func restore(from backupURL: URL) {
        guard !isBusy else { return }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = MisDBSQL.restore(from: backupURL)
            DispatchQueue.main.async { [weak self] in
                self?.apply(result)
            }
        }
    }

    private func apply(_ result: (ok: Bool, message: String)) {
        isBusy = false
        banner = result.message
        bannerIsError = !result.ok
        UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
        refresh()
    }
}
