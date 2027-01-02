import Darwin
import Foundation
import SQLite3

/// A concrete mis.db location. Every path is canonical under /private/var.
struct MisDBTarget: Hashable, Sendable {
    let path: String
    let id: String
    let label: String

    static let primaryPath = "/private/var/MobileDevice/ProvisioningProfiles/mis.db"
    static let primary = MisDBTarget(path: primaryPath, id: "primary", label: "Primary")

    var directory: String { (path as NSString).deletingLastPathComponent }
    var sidecarPaths: [String] { [path, path + "-wal", path + "-shm", path + "-journal"] }
    var usesMobileDeviceWindow: Bool {
        path == MisDBTarget.primaryPath || path.hasPrefix("/private/var/MobileDevice/")
    }
    var slug: String {
        let parts = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .components(separatedBy: "/")
        return parts.suffix(4).joined(separator: "-")
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: ".", with: "_")
            .replacingOccurrences(of: ":", with: "_")
    }
}

struct MisDBLocationInfo: Sendable, Equatable {
    let target: MisDBTarget
    let exists: Bool
}

/// Column catalog read from a live or backup SQLite file.
struct MisDBSchema: Sendable, Equatable {
    /// Lowercased table name -> lowercased column names.
    var tables: [String: [String]]
    var schemaVersion: String?

    func hasTable(_ table: String) -> Bool { tables[table.lowercased()] != nil }

    func hasColumns(_ table: String, _ columns: [String]) -> Bool {
        guard let present = tables[table.lowercased()] else { return false }
        let set = Set(present)
        return columns.allSatisfy { set.contains($0.lowercased()) }
    }

    var recognizable: Bool {
        hasColumns("profiles", ["uuid"]) && hasColumns("online_auth", ["uuid"])
    }

    var hasAuthGuard: Bool {
        let columns = tables["online_auth"] ?? []
        return columns.contains("grace_period") ||
            columns.contains("last_success_monotonic_time") ||
            columns.contains("last_success_reset_count") ||
            columns.contains("is_rejected") ||
            columns.contains("is_rejected_by_whole_profile")
    }

    /// Stock mis.db stores the schema version as a key/value row
    /// (`settings(name, value)`), not as a column. Accept both layouts.
    var hasSettingsSchema: Bool {
        hasColumns("settings", ["name", "value"]) ||
            hasColumns("settings", ["databaseSchemaVersion"])
    }

    var usableSchema: Bool {
        guard recognizable, hasAuthGuard else { return false }
        guard hasSettingsSchema,
              let raw = schemaVersion, let version = Int(raw) else { return false }
        return version >= 1 && version <= 99
    }
}

struct MisDBTrigger: Sendable, Equatable {
    let name: String
    let sql: String
}

/// Strict file + schema validation used before trusting a backup or a restore
/// source. Everything is verified on the source path itself, not on metadata.
enum MisDBInspector {
    static let maxDatabaseBytes: Int64 = 256 * 1024 * 1024

    static func canonicalPath(_ raw: String) -> String {
        let clean = (raw as NSString).standardizingPath
        if clean == "/var" { return "/private/var" }
        if clean.hasPrefix("/var/") { return "/private" + clean }
        return clean
    }

    static func isRegularSafeFile(_ rawPath: String) -> String? {
        let canonical = canonicalPath(rawPath)
        guard canonical.hasPrefix("/private/var/") else {
            return "path is outside /private/var"
        }
        var st = stat()
        errno = 0
        guard lstat(canonical, &st) == 0 else {
            return "stat failed: \(String(cString: strerror(errno)))"
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return "not a regular file" }
        guard st.st_nlink <= 8 else { return "unexpected link count" }
        guard st.st_size > 0 else { return "file is empty" }
        guard st.st_size <= maxDatabaseBytes else { return "file is unexpectedly large" }
        guard let resolved = canonical.withCString({ realpath($0, nil) }) else {
            return "realpath failed: \(String(cString: strerror(errno)))"
        }
        defer { free(resolved) }
        let real = String(cString: resolved)
        guard real == canonical else { return "resolves through a symlink to \(real)" }
        return nil
    }

    static func hasSQLiteHeader(_ path: String) -> Bool {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var header = [UInt8](repeating: 0, count: 16)
        let n = header.withUnsafeMutableBytes { buffer in
            read(fd, buffer.baseAddress, 16)
        }
        guard n == 16 else { return false }
        return Data(header) == Data("SQLite format 3\0".utf8)
    }

    static func introspectChecked(_ db: OpaquePointer) -> (schema: MisDBSchema, error: String?) {
        let (rows, tableErr) = MisDBSQL.queryStrings(
            db, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")
        if let tableErr {
            return (MisDBSchema(tables: [:], schemaVersion: nil), tableErr)
        }
        var tables: [String: [String]] = [:]
        for table in rows {
            let lowered = table.lowercased()
            var columns: [String] = []
            var stmt: OpaquePointer?
            let sql = "PRAGMA table_info(\"\(table.replacingOccurrences(of: "\"", with: "\"\""))\")"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return (MisDBSchema(tables: tables, schemaVersion: nil), MisDBSQL.lastError(db))
            }
            defer { sqlite3_finalize(stmt) }
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_ROW {
                    if let raw = sqlite3_column_text(stmt, 1) {
                        columns.append(String(cString: raw).lowercased())
                    }
                } else if rc == SQLITE_DONE {
                    break
                } else {
                    return (MisDBSchema(tables: tables, schemaVersion: nil), MisDBSQL.lastError(db))
                }
            }
            tables[lowered] = columns
        }
        var version: String?
        if let cols = tables["settings"] {
            if cols.contains("name") && cols.contains("value") {
                let first = MisDBSQL.queryText(db, "SELECT value FROM settings WHERE name = 'databaseSchemaVersion' LIMIT 1")
                if let err = first.error {
                    return (MisDBSchema(tables: tables, schemaVersion: nil), err)
                }
                version = first.value
                if version == nil {
                    let second = MisDBSQL.queryText(db, "SELECT value FROM settings WHERE lower(name) = 'databaseschemaversion' LIMIT 1")
                    if let err = second.error {
                        return (MisDBSchema(tables: tables, schemaVersion: nil), err)
                    }
                    version = second.value
                }
            } else if cols.contains("databaseschemaversion") {
                let res = MisDBSQL.queryText(db, "SELECT databaseSchemaVersion FROM settings LIMIT 1")
                if let err = res.error {
                    return (MisDBSchema(tables: tables, schemaVersion: nil), err)
                }
                version = res.value
            }
        }
        return (MisDBSchema(tables: tables, schemaVersion: version), nil)
    }

    static func introspect(_ db: OpaquePointer) -> MisDBSchema {
        introspectChecked(db).schema
    }

    /// Full verification returning the schema on success.
    static func verify(_ path: String) -> (schema: MisDBSchema?, error: String?) {
        if let fileError = isRegularSafeFile(path) {
            return (nil, "Backup rejected: \(fileError).")
        }
        guard hasSQLiteHeader(path) else {
            return (nil, "Backup rejected: not a SQLite database.")
        }
        let opened = MisDBSQL.openChecked(path, readonly: true, busyMS: 3000)
        guard let db = opened.0 else {
            return (nil, "Backup rejected: \(opened.1 ?? "could not open database").")
        }
        defer { sqlite3_close(db) }
        let (check, checkError) = MisDBSQL.queryStrings(db, "PRAGMA quick_check")
        guard checkError == nil, check == ["ok"] else {
            return (nil, "Backup rejected: quick_check failed (\(checkError ?? check.joined(separator: "; "))).")
        }
        let (fkRows, fkError) = MisDBSQL.queryStrings(db, "PRAGMA foreign_key_check")
        guard fkError == nil, fkRows.isEmpty else {
            return (nil, "Backup rejected: foreign_key_check reported \(fkError ?? "\(fkRows.count) orphaned row(s)").")
        }
        let inspected = introspectChecked(db)
        if let introspectErr = inspected.error {
            return (nil, "Backup rejected: schema introspection failed (\(introspectErr)).")
        }
        let schema = inspected.schema
        guard schema.recognizable else {
            return (nil, "Backup rejected: missing profiles/online_auth schema.")
        }
        guard schema.hasAuthGuard else {
            return (nil, "Backup rejected: online_auth has no recognized authorization columns.")
        }
        guard schema.hasSettingsSchema else {
            return (nil, "Backup rejected: missing settings table.")
        }
        guard let raw = schema.schemaVersion, let version = Int(raw), (1...99).contains(version) else {
            return (nil, "Backup rejected: unsupported schema version \(schema.schemaVersion ?? "missing").")
        }
        guard sqlite3_exec(db, "SELECT COUNT(*) FROM profiles", nil, nil, nil) == SQLITE_OK,
              sqlite3_exec(db, "SELECT COUNT(*) FROM online_auth", nil, nil, nil) == SQLITE_OK else {
            return (nil, "Backup rejected: required tables are unreadable.")
        }
        return (schema, nil)
    }
}

/// Generates a recursion-safe trigger set from the columns that actually exist.
enum MisDBBypassPlanner {
    static let allTriggerNames: [String] = [
        "trigger_block_insert_banned_uuids",
        "trigger_block_insert_banned_cdhashes",
        "override_online_auth",
        "trigger_update_bypass_ppq",
        "trigger_block_delete_online_auth",
        "trigger_block_delete_trusted_team_ids",
        "trigger_bypass_expire_profiles",
        "trigger_update_bypass_profiles",
        "trigger_block_delete_profiles",
        "trigger_block_delete_sep_trusted_team_ids",
        "trigger_block_delete_user_trusted_profiles",
        "trigger_block_delete_trusted_profiles"
    ]

    private static let extraProtectedTables: [(table: String, trigger: String)] = [
        ("sep_trusted_team_ids", "trigger_block_delete_sep_trusted_team_ids"),
        ("user_trusted_profiles", "trigger_block_delete_user_trusted_profiles"),
        ("trusted_profiles", "trigger_block_delete_trusted_profiles")
    ]

    static let forcedAuth: [(column: String, value: String)] = [
        ("grace_period", "2147483647"),
        ("last_success_monotonic_time", "9223372036854775807"),
        ("last_success_reset_count", "0"),
        ("is_rejected", "0"),
        ("is_rejected_by_whole_profile", "0")
    ]

    static func triggers(for schema: MisDBSchema) -> [MisDBTrigger] {
        var out: [MisDBTrigger] = []

        if schema.hasTable("banned_profile_uuids") {
            out.append(MisDBTrigger(name: "trigger_block_insert_banned_uuids", sql: """
            CREATE TRIGGER trigger_block_insert_banned_uuids
            BEFORE INSERT ON banned_profile_uuids
            BEGIN
                SELECT RAISE(IGNORE);
            END
            """))
        }
        if schema.hasTable("banned_cdhashes") {
            out.append(MisDBTrigger(name: "trigger_block_insert_banned_cdhashes", sql: """
            CREATE TRIGGER trigger_block_insert_banned_cdhashes
            BEFORE INSERT ON banned_cdhashes
            BEGIN
                SELECT RAISE(IGNORE);
            END
            """))
        }

        let authColumns = schema.tables["online_auth"] ?? []
        let authSet = forcedAuth.filter { authColumns.contains($0.column) }
        if !authSet.isEmpty {
            let setSQL = authSet.map { "\($0.column) = \($0.value)" }.joined(separator: ", ")
            let whenSQL = authSet.map { "NEW.\($0.column) IS NOT \($0.value)" }.joined(separator: " OR ")
            out.append(MisDBTrigger(name: "override_online_auth", sql: """
            CREATE TRIGGER override_online_auth
            AFTER INSERT ON online_auth
            WHEN \(whenSQL)
            BEGIN
                UPDATE online_auth SET \(setSQL) WHERE rowid = NEW.rowid;
            END
            """))
            out.append(MisDBTrigger(name: "trigger_update_bypass_ppq", sql: """
            CREATE TRIGGER trigger_update_bypass_ppq
            AFTER UPDATE ON online_auth
            WHEN \(whenSQL)
            BEGIN
                UPDATE online_auth SET \(setSQL) WHERE rowid = NEW.rowid;
            END
            """))
        }
        if schema.hasColumns("online_auth", ["uuid"]) {
            out.append(MisDBTrigger(name: "trigger_block_delete_online_auth", sql: """
            CREATE TRIGGER trigger_block_delete_online_auth
            BEFORE DELETE ON online_auth
            BEGIN
                SELECT RAISE(IGNORE);
            END
            """))
        }
        if schema.hasColumns("trusted_team_ids", ["team_id"]) {
            out.append(MisDBTrigger(name: "trigger_block_delete_trusted_team_ids", sql: """
            CREATE TRIGGER trigger_block_delete_trusted_team_ids
            BEFORE DELETE ON trusted_team_ids
            BEGIN
                SELECT RAISE(IGNORE);
            END
            """))
        }

        let profileColumns = schema.tables["profiles"] ?? []
        if schema.hasColumns("profiles", ["uuid", "team_id", "expires", "is_for_all_devices"]) {
            var forcedConds = ["NEW.expires IS NOT 9223372036854775807",
                               "NEW.is_for_all_devices IS NOT 1"]
            if profileColumns.contains("is_local") { forcedConds.append("NEW.is_local IS NOT 0") }
            let whenSQL = forcedConds.joined(separator: " OR ")
            let localSet = profileColumns.contains("is_local") ? ", is_local = 0" : ""
            // AFTER INSERT avoids rebuilding the row from a column list, so
            // future schemas with additional NOT NULL columns still work.
            // Never insert into trusted_team_ids here: auto-trusting every
            // profile's team breaks enterprise certificate validation.
            out.append(MisDBTrigger(name: "trigger_bypass_expire_profiles", sql: """
            CREATE TRIGGER trigger_bypass_expire_profiles
            AFTER INSERT ON profiles
            WHEN \(whenSQL)
            BEGIN
                UPDATE profiles SET expires = 9223372036854775807, is_for_all_devices = 1\(localSet) WHERE rowid = NEW.rowid;
            END
            """))
            out.append(MisDBTrigger(name: "trigger_update_bypass_profiles", sql: """
            CREATE TRIGGER trigger_update_bypass_profiles
            AFTER UPDATE ON profiles
            WHEN \(whenSQL)
            BEGIN
                UPDATE profiles SET expires = 9223372036854775807, is_for_all_devices = 1\(localSet) WHERE rowid = NEW.rowid;
            END
            """))
        }
        if schema.hasColumns("profiles", ["uuid"]) {
            out.append(MisDBTrigger(name: "trigger_block_delete_profiles", sql: """
            CREATE TRIGGER trigger_block_delete_profiles
            BEFORE DELETE ON profiles
            BEGIN
                SELECT RAISE(IGNORE);
            END
            """))
        }
        // Newer mis.db schemas add extra trust tables. Deleting rows from any
        // of them revokes stored trust, so block deletes generically whenever
        // the table exists (no assumption about its columns).
        for extra in extraProtectedTables where schema.hasTable(extra.table) {
            out.append(MisDBTrigger(name: extra.trigger, sql: """
            CREATE TRIGGER \(extra.trigger)
            BEFORE DELETE ON \(extra.table)
            BEGIN
                SELECT RAISE(IGNORE);
            END
            """))
        }
        return out
    }

    static func dropSQL(names: [String]) -> String {
        names.map { "DROP TRIGGER IF EXISTS \($0);" }.joined(separator: "\n")
    }

    static func cleanupSQL(for schema: MisDBSchema) -> String {
        var statements: [String] = []
        if schema.hasTable("banned_profile_uuids") { statements.append("DELETE FROM banned_profile_uuids;") }
        if schema.hasTable("banned_cdhashes") { statements.append("DELETE FROM banned_cdhashes;") }
        let authColumns = schema.tables["online_auth"] ?? []
        if authColumns.contains("is_rejected") && authColumns.contains("is_rejected_by_whole_profile") {
            statements.append("DELETE FROM online_auth WHERE is_rejected != 0 OR is_rejected_by_whole_profile != 0;")
        } else if authColumns.contains("is_rejected") {
            statements.append("DELETE FROM online_auth WHERE is_rejected != 0;")
        } else if authColumns.contains("is_rejected_by_whole_profile") {
            statements.append("DELETE FROM online_auth WHERE is_rejected_by_whole_profile != 0;")
        }
        let forced = forcedAuth.filter { authColumns.contains($0.column) }
        if !forced.isEmpty {
            let setSQL = forced.map { "\($0.column) = \($0.value)" }.joined(separator: ", ")
            statements.append("UPDATE online_auth SET \(setSQL);")
        }
        return statements.joined(separator: "\n")
    }

    /// Non-destructive normalization of existing rows, applied on every
    /// install so already-stored profiles and online-auth rows are protected
    /// immediately instead of only after their next write.
    static func normalizeSQL(for schema: MisDBSchema) -> String {
        var statements: [String] = []
        let profileColumns = schema.tables["profiles"] ?? []
        if schema.hasColumns("trusted_team_ids", ["team_id"]),
           schema.hasColumns("profiles", ["team_id"]) {
            // Older Vesper builds inserted every profile's team into
            // trusted_team_ids. Remove those auto-trusted rows on reinstall
            // so certificate trust returns to the system default.
            statements.append("DELETE FROM trusted_team_ids WHERE team_id IN (SELECT DISTINCT team_id FROM profiles WHERE team_id IS NOT NULL);")
        }
        if schema.hasColumns("profiles", ["uuid", "team_id", "expires", "is_for_all_devices"]) {
            let localSet = profileColumns.contains("is_local") ? ", is_local = 0" : ""
            let localCond = profileColumns.contains("is_local") ? " OR is_local IS NOT 0" : ""
            statements.append("UPDATE profiles SET expires = 9223372036854775807, is_for_all_devices = 1\(localSet) WHERE expires IS NOT 9223372036854775807 OR is_for_all_devices IS NOT 1\(localCond);")
        }
        let authColumns = schema.tables["online_auth"] ?? []
        let forced = forcedAuth.filter { authColumns.contains($0.column) }
        if !forced.isEmpty {
            let setSQL = forced.map { "\($0.column) = \($0.value)" }.joined(separator: ", ")
            statements.append("UPDATE online_auth SET \(setSQL);")
        }
        return statements.joined(separator: "\n")
    }

    /// Returns a SQL predicate that should yield zero rows after normalization.
    static func normalizedVerificationSQL(for schema: MisDBSchema, cleanRejections: Bool) -> [(label: String, sql: String)] {
        var checks: [(label: String, sql: String)] = []
        if cleanRejections {
            if schema.hasTable("banned_profile_uuids") {
                checks.append(("banned_profile_uuids", "SELECT COUNT(*) FROM banned_profile_uuids"))
            }
            if schema.hasTable("banned_cdhashes") {
                checks.append(("banned_cdhashes", "SELECT COUNT(*) FROM banned_cdhashes"))
            }
        }
        if schema.hasColumns("trusted_team_ids", ["team_id"]),
           schema.hasColumns("profiles", ["team_id"]) {
            checks.append(("auto-trusted teams",
                           "SELECT COUNT(*) FROM trusted_team_ids WHERE team_id IN (SELECT team_id FROM profiles WHERE team_id IS NOT NULL)"))
        }
        let profileColumns = schema.tables["profiles"] ?? []
        if schema.hasColumns("profiles", ["uuid", "team_id", "expires", "is_for_all_devices"]) {
            let localCond = profileColumns.contains("is_local") ? " OR is_local IS NOT 0" : ""
            checks.append(("unnormalized profiles",
                           "SELECT COUNT(*) FROM profiles WHERE expires IS NOT 9223372036854775807 OR is_for_all_devices IS NOT 1\(localCond)"))
        }
        let authColumns = schema.tables["online_auth"] ?? []
        let forced = forcedAuth.filter { authColumns.contains($0.column) }
        if !forced.isEmpty {
            let conds = forced.map { "\($0.column) IS NOT \($0.value)" }.joined(separator: " OR ")
            checks.append(("unnormalized online_auth", "SELECT COUNT(*) FROM online_auth WHERE \(conds)"))
        }
        return checks
    }

    static func normalize(_ sql: String) -> String {
        let stripped = sql.lowercased().filter { !$0.isWhitespace && $0 != ";" }
        // sqlite_master may keep or drop IF NOT EXISTS depending on creation.
        return stripped.replacingOccurrences(of: "ifnotexists", with: "")
    }
}

/// Bounded, read-only candidate discovery. Never follows symlinks and only
/// accepts regular SQLite files that carry the mis.db schema.
enum MisDBLocations {
    private static let knownAlternates: [(path: String, id: String, label: String)] = [
        ("/private/var/mobile/Library/MobileDevice/ProvisioningProfiles/mis.db", "mobile-library", "Mobile Library"),
        ("/private/var/root/Library/MobileDevice/ProvisioningProfiles/mis.db", "root-library", "Root Library"),
        ("/private/var/Library/MobileDevice/ProvisioningProfiles/mis.db", "var-library", "Var Library"),
        ("/private/var/db/MobileDevice/ProvisioningProfiles/mis.db", "db-mobile-device", "DB MobileDevice"),
        ("/private/var/MobileDevice/mis.db", "mobile-device", "MobileDevice root"),
        ("/private/var/mobile/Library/Caches/MobileDevice/ProvisioningProfiles/mis.db", "mobile-cache", "Mobile Caches"),
        ("/private/var/root/Library/Caches/MobileDevice/ProvisioningProfiles/mis.db", "root-cache", "Root Caches"),
        ("/private/var/Library/Caches/MobileDevice/ProvisioningProfiles/mis.db", "var-cache", "Var Caches"),
        ("/private/var/db/MobileIdentityData/mis.db", "mid-mis", "MobileIdentityData"),
        ("/private/var/mobile/Library/MobileIdentityData/mis.db", "mid-mobile", "MobileIdentityData (mobile)"),
        ("/private/var/root/Library/MobileIdentityData/mis.db", "mid-root", "MobileIdentityData (root)")
    ]

    /// Literal path aliases that may exist through firmlinks/symlinked
    /// directories. Accepted only when realpath resolves under /private/var.
    private static let aliasPaths: [(path: String, id: String, label: String)] = [
        ("/Library/MobileDevice/ProvisioningProfiles/mis.db", "library-alias", "Library alias"),
        ("/Library/MobileIdentityData/mis.db", "library-mid-alias", "Library MobileIdentityData alias")
    ]

    private static let scanRoots: [(path: String, maxDepth: Int)] = [
        ("/private/var/MobileDevice", 4),
        ("/private/var/mobile/Library/MobileDevice", 4),
        ("/private/var/root/Library/MobileDevice", 4),
        ("/private/var/Library/MobileDevice", 3),
        ("/private/var/db/MobileDevice", 3),
        ("/private/var/Library/Caches/MobileDevice", 4),
        ("/private/var/root/Library/Caches/MobileDevice", 4),
        ("/private/var/db/MobileIdentityData", 2),
        ("/private/var/mobile/Library/MobileIdentityData", 2),
        ("/private/var/root/Library/MobileIdentityData", 2),
        ("/private/var/mobile/Library/Caches/MobileDevice", 4)
    ]

    private static let groupRoots: [String] = [
        "/private/var/containers/Shared/SystemGroup",
        "/private/var/mobile/Containers/Shared/AppGroup"
    ]

    private static let groupSubpaths: [String] = [
        "Library/MobileDevice/ProvisioningProfiles/mis.db",
        "Library/MobileIdentityData/mis.db",
        "Library/Caches/MobileDevice/ProvisioningProfiles/mis.db"
    ]

    private static func resolveAlias(_ raw: String) -> String? {
        let clean = MisDBInspector.canonicalPath(raw)
        if clean.hasPrefix("/private/var/") { return clean }
        guard let resolved = raw.withCString({ realpath($0, nil) }) else { return nil }
        defer { free(resolved) }
        let real = MisDBInspector.canonicalPath(String(cString: resolved))
        return real.hasPrefix("/private/var/") ? real : nil
    }

    static func knownTargets() -> [MisDBTarget] {
        var out: [MisDBTarget] = [.primary]
        for alt in knownAlternates {
            out.append(MisDBTarget(path: alt.path, id: alt.id, label: alt.label))
        }
        for alias in aliasPaths {
            guard let resolved = resolveAlias(alias.path) else { continue }
            let target = MisDBTarget(path: resolved, id: alias.id, label: alias.label)
            if !out.contains(where: { $0.path == target.path }) {
                out.append(target)
            }
        }
        return out
    }

    private static func inodeKey(_ path: String) -> String? {
        var st = stat()
        // Follow symlinks for identity so a known alias to the primary file is
        // never listed (or hardened) twice.
        guard stat(path, &st) == 0 else { return nil }
        return "\(st.st_dev):\(st.st_ino)"
    }

    static func existingTargets() -> [MisDBLocationInfo] {
        var out: [MisDBLocationInfo] = []
        var seenPaths = Set<String>()
        var seenInodes = Set<String>()
        func append(_ target: MisDBTarget, mustExist: Bool) {
            guard !seenPaths.contains(target.path) else { return }
            // Known locations are reported whenever a file is present, even
            // when it cannot be opened directly yet: the status path opens the
            // sandbox window and surfaces a clear error instead of hiding it.
            let exists = FileManager.default.fileExists(atPath: target.path)
            if !exists && mustExist { return }
            if exists, let key = inodeKey(target.path) {
                guard !seenInodes.contains(key) else { return }
                seenInodes.insert(key)
            }
            seenPaths.insert(target.path)
            out.append(MisDBLocationInfo(target: target, exists: exists))
        }
        let known = knownTargets()
        append(.primary, mustExist: false)
        for target in known where target != .primary {
            append(target, mustExist: true)
        }
        for found in discover() {
            guard !seenPaths.contains(found.path) else { continue }
            if let key = inodeKey(found.path) {
                guard !seenInodes.contains(key) else { continue }
                seenInodes.insert(key)
            }
            seenPaths.insert(found.path)
            out.append(MisDBLocationInfo(target: found, exists: true))
        }
        return out
    }

    static func isUsableDatabase(_ path: String) -> Bool {
        guard FileManager.default.fileExists(atPath: path) else { return false }
        guard MisDBInspector.isRegularSafeFile(path) == nil,
              MisDBInspector.hasSQLiteHeader(path) else { return false }
        let opened = MisDBSQL.openChecked(path, readonly: true, busyMS: 500)
        guard let db = opened.0 else { return false }
        defer { sqlite3_close(db) }
        let schema = MisDBInspector.introspect(db)
        return schema.recognizable
    }

    private static let groupProbeLock = NSLock()
    private static var cachedGroupTargets: [MisDBTarget]?

    static func invalidateDiscoveryCache() {
        groupProbeLock.lock()
        cachedGroupTargets = nil
        groupProbeLock.unlock()
    }

    private static func stableID(prefix: String, path: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in path.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return "\(prefix)-\(String(format: "%08llx", hash & 0xFFFF_FFFF))"
    }

    private static func probeGroupContainers() -> [MisDBTarget] {
        groupProbeLock.lock()
        defer { groupProbeLock.unlock() }
        if let cached = cachedGroupTargets { return cached }
        var found: [MisDBTarget] = []
        var enumeratedAnyRoot = false
        let fm = FileManager.default
        outer: for root in groupRoots {
            guard let names = try? fm.contentsOfDirectory(atPath: root) else { continue }
            enumeratedAnyRoot = true
            for group in names.sorted().prefix(800) {
                guard !group.hasPrefix(".") else { continue }
                let groupDir = (root as NSString).appendingPathComponent(group)
                var st = stat()
                guard lstat(groupDir, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
                for sub in groupSubpaths {
                    let path = ((groupDir as NSString).appendingPathComponent(sub) as NSString).standardizingPath
                    guard isUsableDatabase(path) else { continue }
                    let short = path.replacingOccurrences(of: "/private/var/containers/Shared/", with: "Shared/")
                        .replacingOccurrences(of: "/private/var/mobile/Containers/Shared/", with: "Shared/")
                    found.append(MisDBTarget(path: path, id: stableID(prefix: "group", path: path), label: short))
                    if found.count >= 32 { break outer }
                }
            }
        }
        if enumeratedAnyRoot {
            cachedGroupTargets = found
        }
        return found
    }

    private static func discover() -> [MisDBTarget] {
        var found: [MisDBTarget] = []
        var seenPaths = Set<String>()
        var seenInodes = Set<String>()
        var visited = 0
        let maxVisited = 6000
        var candidates = 0
        let fm = FileManager.default
        func consider(_ path: String, label: String) {
            guard candidates < 200, !seenPaths.contains(path),
                  isUsableDatabase(path) else { return }
            if let key = inodeKey(path) {
                guard !seenInodes.contains(key) else { return }
                seenInodes.insert(key)
            }
            candidates += 1
            seenPaths.insert(path)
            found.append(MisDBTarget(path: path, id: stableID(prefix: "found", path: path), label: label))
        }
        for root in scanRoots {
            guard visited < maxVisited else { break }
            let rootURL = URL(fileURLWithPath: root.path, isDirectory: true)
            var rootStat = stat()
            guard lstat(root.path, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR else { continue }
            let rootDepth = root.path.split(separator: "/").count
            let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .nameKey]
            guard let enumerator = fm.enumerator(at: rootURL, includingPropertiesForKeys: keys,
                                                 options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in enumerator {
                visited += 1
                if visited >= maxVisited { break }
                let depth = url.path.split(separator: "/").count - rootDepth
                let values = try? url.resourceValues(forKeys: Set(keys))
                if values?.isSymbolicLink == true {
                    enumerator.skipDescendants()
                    continue
                }
                if values?.isDirectory == true {
                    if depth >= root.maxDepth { enumerator.skipDescendants() }
                    continue
                }
                guard depth <= root.maxDepth, values?.isRegularFile == true else { continue }
                let lower = url.lastPathComponent.lowercased()
                let pathLower = url.path.lowercased()
                let relevant = lower == "mis.db" || lower.hasSuffix(".sqlite") ||
                    lower.hasSuffix(".sqlite3") || lower.hasSuffix(".db") || lower.hasSuffix(".db3")
                guard relevant else { continue }
                let named = lower == "mis.db" || pathLower.contains("provisioningprofiles") ||
                    pathLower.contains("mobileidentitydata") || lower.contains("mis")
                guard named else { continue }
                let short = url.path.replacingOccurrences(of: "/private/var/", with: "")
                consider(url.path, label: short)
            }
        }
        for target in probeGroupContainers() where !seenPaths.contains(target.path) {
            if let key = inodeKey(target.path) {
                guard !seenInodes.contains(key) else { continue }
                seenInodes.insert(key)
            }
            seenPaths.insert(target.path)
            found.append(target)
        }
        return found
    }
}
