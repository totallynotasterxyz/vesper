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

    /// The database and any WAL/SHM/journal sidecars are usually root-owned or
    /// sit in a root-owned directory. SQLite needs write access to the live
    /// database, its sidecars and the containing directory (to create or
    /// remove WAL/SHM files). Only requests ownership when access() shows a
    /// blocker; `force` is used after an open/write returned a permission error.
    static func ensureLiveWritable(force: Bool = false) -> String? {
        let fm = FileManager.default
        let existing = livePaths.filter { fm.fileExists(atPath: $0) }
        guard !existing.isEmpty else { return nil }
        return FileTools.makeWritable(items: existing,
                                      parent: dbDirectory,
                                      forceItems: force,
                                      forceParent: force)
    }

    static func annotate(_ text: String, with note: String?) -> String {
        guard let note, !note.isEmpty else { return text }
        return "\(text) [ownership: \(note)]"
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

    /// Copy a database with SQLite's online backup API. Works on a live WAL
    /// database held open by misagent / online-auth-agent. The source is
    /// opened read-only so backups still work when the live file is not
    /// writable; a read-only open of a WAL database can still need directory
    /// access for -shm, so a permission failure requests ownership and retries.
    /// `removeDestination` is false when restoring into an existing live
    /// database (the backup API overwrites its contents in place).
    static func backupDatabase(from sourcePath: String, to destinationPath: String,
                               removeDestination: Bool = true) -> String? {
        let fm = FileManager.default
        if removeDestination && fm.fileExists(atPath: destinationPath) {
            try? fm.removeItem(atPath: destinationPath)
        }

        var ownNote: String?
        var (source, sourceErr) = open(sourcePath, readonly: true, busyMS: 5000)
        if source == nil, vesper_has_sandbox_access() {
            let sourceParent = (sourcePath as NSString).deletingLastPathComponent
            let sidecars = [sourcePath, sourcePath + "-wal", sourcePath + "-shm",
                            sourcePath + "-journal"].filter { fm.fileExists(atPath: $0) }
            ownNote = FileTools.makeWritable(items: sidecars, parent: sourceParent,
                                             forceItems: !sidecars.isEmpty,
                                             forceParent: true)
            (source, sourceErr) = open(sourcePath, readonly: true, busyMS: 5000)
            if source == nil {
                // Some WAL states need a read-write open to create -shm; the
                // ownership change above already made that safe.
                (source, sourceErr) = open(sourcePath, readonly: false, busyMS: 5000)
            }
        }
        guard let source else {
            return annotate(sourceErr ?? "Could not open source database.", with: ownNote)
        }
        defer { sqlite3_close(source) }

        let (destination, destErr) = open(destinationPath, readonly: false, busyMS: 5000)
        guard let destination else {
            return annotate(destErr ?? "Could not open destination database.", with: ownNote)
        }
        defer { sqlite3_close(destination) }

        guard let backup = sqlite3_backup_init(destination, "main", source, "main") else {
            return annotate(lastError(destination), with: ownNote)
        }
        let step = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        if step != SQLITE_DONE {
            return "Backup step failed (code \(step)): \(lastError(destination))"
        }
        if finish != SQLITE_OK {
            return "Backup finish failed (code \(finish)): \(lastError(destination))"
        }
        if !removeDestination {
            // Best effort: fold WAL pages into the main file so a later
            // read-only check sees the restored data even while agents hold
            // the database open.
            _ = exec(destination, "PRAGMA wal_checkpoint(TRUNCATE);")
        }
        return nil
    }

    /// Confirm a file is a healthy mis.db before trusting it as a restore source.
    static func verifyDatabase(_ path: String) -> String? {
        let (db, openErr) = open(path, readonly: true, busyMS: 1500)
        guard let db else { return openErr ?? "Could not open database." }
        defer { sqlite3_close(db) }
        guard let check = textScalar(db, "PRAGMA quick_check"), check.lowercased() == "ok" else {
            return "quick_check did not pass."
        }
        let tables = scalar(db, "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('profiles','online_auth')") ?? 0
        guard tables == 2 else { return "not a mis.db schema (missing profiles/online_auth)." }
        return nil
    }

    // MARK: - Read

    static func status() -> MisDBStatus {
        var st = MisDBStatus()
        st.checked = true
        guard FileManager.default.fileExists(atPath: dbPath) else { return st }
        st.exists = true
        var ownNote: String?
        var (dbOpt, openErr) = open(dbPath, readonly: true, busyMS: 700)
        if dbOpt == nil, vesper_has_sandbox_access() {
            // A read-only open of a live WAL database still needs write access
            // to its directory/-shm in some states; hand over ownership only
            // when the normal read-only open actually failed.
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
        defer { sqlite3_close(db) }
        st.accessible = true
        st.schemaVersion = textScalar(db, "SELECT value FROM settings WHERE name='databaseSchemaVersion' LIMIT 1")
        st.profileCount = scalar(db, "SELECT COUNT(*) FROM profiles") ?? 0
        st.onlineAuthCount = scalar(db, "SELECT COUNT(*) FROM online_auth") ?? 0
        st.rejectedCount = scalar(db, "SELECT COUNT(*) FROM online_auth WHERE is_rejected != 0 OR is_rejected_by_whole_profile != 0") ?? 0
        st.bannedUUIDCount = scalar(db, "SELECT COUNT(*) FROM banned_profile_uuids") ?? 0
        st.bannedHashCount = scalar(db, "SELECT COUNT(*) FROM banned_cdhashes") ?? 0
        st.triggers = stringList(db, "SELECT name FROM sqlite_master WHERE type='trigger' ORDER BY name")
        if st.schemaVersion == nil && st.triggers.isEmpty && st.profileCount == 0 {
            st.error = "mis.db opened but has no recognisable schema."
        }
        return st
    }

    // MARK: - Write

    static func installBypass(cleanRejections: Bool) -> (ok: Bool, message: String) {
        guard FileManager.default.fileExists(atPath: dbPath) else {
            return (false, "mis.db was not found at \(dbPath).")
        }
        // Make mis.db (and its WAL/SHM/dir) writable before SQLite opens it.
        let ownNote = ensureLiveWritable(force: false)
        // Always take a verified backup before changing the live database.
        guard let backup = backupLive() else {
            return (false, annotate("Could not create a verified mis.db backup; nothing was changed.", with: ownNote))
        }
        let backupName = backup.name

        let (dbOpt, openErr) = open(dbPath, readonly: false, busyMS: 5000)
        guard let db = dbOpt else {
            return (false, annotate("Could not open mis.db: \(openErr ?? "unknown error")", with: ownNote))
        }
        defer { sqlite3_close(db) }

        _ = exec(db, "PRAGMA foreign_keys = ON;")
        if let error = exec(db, "BEGIN IMMEDIATE;") {
            return (false, "Could not lock mis.db (\(error)). Nothing was changed.")
        }

        func fail(_ reason: String) -> (ok: Bool, message: String) {
            _ = exec(db, "ROLLBACK;")
            return (false, reason + " Backup: Documents/ModBackups/MisDB/\(backupName).")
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
            return (false, "Commit failed: \(error). Backup: Documents/ModBackups/MisDB/\(backupName).")
        }
        return (true, "Mis.db bypass installed (8 triggers).\(cleared) Backup: Documents/ModBackups/MisDB/\(backupName).")
    }

    static func removeBypass() -> (ok: Bool, message: String) {
        guard FileManager.default.fileExists(atPath: dbPath) else {
            return (false, "mis.db was not found at \(dbPath).")
        }
        let ownNote = ensureLiveWritable(force: false)
        let (dbOpt, openErr) = open(dbPath, readonly: false, busyMS: 5000)
        guard let db = dbOpt else {
            return (false, annotate("Could not open mis.db: \(openErr ?? "unknown error")", with: ownNote))
        }
        defer { sqlite3_close(db) }
        let before = Set(stringList(db, "SELECT name FROM sqlite_master WHERE type='trigger'"))
        let present = managedTriggers.filter { before.contains($0) }
        guard !present.isEmpty else {
            return (false, "None of the Vesper bypass triggers are installed.")
        }
        if let error = exec(db, "BEGIN IMMEDIATE;") {
            return (false, "Could not lock mis.db: \(error).")
        }
        if let error = exec(db, dropSQL) {
            _ = exec(db, "ROLLBACK;")
            return (false, "Could not drop triggers: \(error).")
        }
        if let error = exec(db, "COMMIT;") {
            _ = exec(db, "ROLLBACK;")
            return (false, "Commit failed: \(error).")
        }
        return (true, "Removed \(present.count) bypass trigger(s). The last backup is kept in Documents/ModBackups/MisDB.")
    }

    static func backupLive() -> MisDBBackup? {
        guard FileManager.default.fileExists(atPath: dbPath) else { return nil }
        let parent = FileTools.backupFolder(for: "MisDB")
        guard let dir = FileTools.uniqueDirectory(in: parent, stamp: FileTools.stamp()) else { return nil }
        let destination = dir.appendingPathComponent("mis.db")
        if let error = backupDatabase(from: dbPath, to: destination.path) {
            try? FileManager.default.removeItem(at: dir)
            _ = error
            return nil
        }
        if verifyDatabase(destination.path) != nil {
            try? FileManager.default.removeItem(at: dir)
            return nil
        }
        let size = (FileTools.readData(destination.path) ?? Data()).count
        return MisDBBackup(url: destination, byteCount: size)
    }

    static func restore(from backupURL: URL) -> (ok: Bool, message: String) {
        let source = backupURL.path
        guard FileManager.default.fileExists(atPath: source) else {
            return (false, "The backup database is missing.")
        }
        if let error = verifyDatabase(source) {
            return (false, "Backup rejected: \(error)")
        }
        let ownNote = ensureLiveWritable(force: false)
        // Keep a safety copy of the live database before replacing it.
        _ = backupLive()
        if let error = backupDatabase(from: source, to: dbPath,
                                      removeDestination: false) {
            return (false, annotate("Restore failed: \(error)", with: ownNote))
        }
        if let error = verifyDatabase(dbPath) {
            return (false, annotate("Restore wrote mis.db but verification failed: \(error)", with: ownNote))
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
        status = MisDBSQL.status()
        backups = MisDBSQL.listBackups()
    }

    func backupNow() {
        guard !isBusy else { return }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let backup = MisDBSQL.backupLive()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                if let backup {
                    self.banner = "Saved a verified copy of mis.db to Documents/ModBackups/MisDB/\(backup.name)."
                    self.bannerIsError = false
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                } else {
                    self.banner = "Could not back up mis.db. Nothing was changed."
                    self.bannerIsError = true
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
                self.status = MisDBSQL.status()
                self.backups = MisDBSQL.listBackups()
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
        status = MisDBSQL.status()
        backups = MisDBSQL.listBackups()
        UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
    }
}
