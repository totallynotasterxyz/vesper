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

    var usableSchema: Bool {
        guard recognizable else { return false }
        guard hasColumns("settings", ["databaseSchemaVersion"]),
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

    static func introspect(_ db: OpaquePointer) -> MisDBSchema {
        let (rows, _) = MisDBSQL.queryStrings(
            db, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")
        var tables: [String: [String]] = [:]
        for table in rows {
            let lowered = table.lowercased()
            var columns: [String] = []
            var stmt: OpaquePointer?
            let sql = "PRAGMA table_info(\"\(table.replacingOccurrences(of: "\"", with: "\"\""))\")"
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let raw = sqlite3_column_text(stmt, 1) {
                        columns.append(String(cString: raw).lowercased())
                    }
                }
            }
            if let stmt { sqlite3_finalize(stmt) }
            tables[lowered] = columns
        }
        var version: String?
        if let cols = tables["settings"], cols.contains("databaseschemaversion") {
            version = MisDBSQL.textScalar(db, "SELECT databaseSchemaVersion FROM settings LIMIT 1")
        }
        return MisDBSchema(tables: tables, schemaVersion: version)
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
        let (_, fkError) = MisDBSQL.queryStrings(db, "PRAGMA foreign_key_check")
        guard fkError == nil else {
            return (nil, "Backup rejected: foreign_key_check failed (\(fkError ?? "query error")).")
        }
        let schema = introspect(db)
        guard schema.recognizable else {
            return (nil, "Backup rejected: missing profiles/online_auth schema.")
        }
        guard schema.hasColumns("settings", ["databaseSchemaVersion"]) else {
            return (nil, "Backup rejected: missing settings.databaseSchemaVersion.")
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
        "trigger_block_delete_profiles"
    ]

    private static let forcedAuth: [(column: String, value: String)] = [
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
                UPDATE online_auth SET \(setSQL) WHERE uuid = NEW.uuid;
            END
            """))
            out.append(MisDBTrigger(name: "trigger_update_bypass_ppq", sql: """
            CREATE TRIGGER trigger_update_bypass_ppq
            BEFORE UPDATE ON online_auth
            WHEN \(whenSQL)
            BEGIN
                UPDATE online_auth SET \(setSQL) WHERE uuid = NEW.uuid;
                SELECT RAISE(IGNORE);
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
            var insertCols = ["uuid", "team_id", "install_time", "name",
                              "is_apple_internal", "is_local", "is_beta", "cms_blob", "is_der"]
            insertCols = insertCols.filter { profileColumns.contains($0) }
            var pairs: [(String, String)] = insertCols.map { col in
                if col == "is_local" { return (col, "0") }
                return (col, "NEW.\(col)")
            }
            pairs.append(("expires", "9223372036854775807"))
            pairs.append(("is_for_all_devices", "1"))
            let colsSQL = pairs.map { $0.0 }.joined(separator: ", ")
            let valsSQL = pairs.map { $0.1 }.joined(separator: ", ")
            var forcedConds = ["NEW.expires IS NOT 9223372036854775807",
                               "NEW.is_for_all_devices IS NOT 1"]
            if profileColumns.contains("is_local") { forcedConds.append("NEW.is_local IS NOT 0") }
            let whenSQL = forcedConds.joined(separator: " OR ")
            let teamInsert = schema.hasColumns("trusted_team_ids", ["team_id"])
                ? "INSERT OR IGNORE INTO trusted_team_ids (team_id) SELECT NEW.team_id WHERE NEW.is_for_all_devices = 0;"
                : ""
            out.append(MisDBTrigger(name: "trigger_bypass_expire_profiles", sql: """
            CREATE TRIGGER trigger_bypass_expire_profiles
            BEFORE INSERT ON profiles
            WHEN \(whenSQL)
            BEGIN
                \(teamInsert)
                INSERT OR IGNORE INTO profiles (\(colsSQL)) VALUES (\(valsSQL));
                SELECT RAISE(IGNORE);
            END
            """))
            let localSet = profileColumns.contains("is_local") ? ", is_local = 0" : ""
            out.append(MisDBTrigger(name: "trigger_update_bypass_profiles", sql: """
            CREATE TRIGGER trigger_update_bypass_profiles
            BEFORE UPDATE ON profiles
            WHEN \(whenSQL)
            BEGIN
                UPDATE profiles SET expires = 9223372036854775807, is_for_all_devices = 1\(localSet) WHERE uuid = NEW.uuid;
                SELECT RAISE(IGNORE);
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
        }
        let forced = forcedAuth.filter { authColumns.contains($0.column) }
        if !forced.isEmpty {
            let setSQL = forced.map { "\($0.column) = \($0.value)" }.joined(separator: ", ")
            statements.append("UPDATE online_auth SET \(setSQL);")
        }
        return statements.joined(separator: "\n")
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
    private struct Candidate {
        let target: MisDBTarget
    }

    private static let knownAlternates: [(path: String, id: String, label: String)] = [
        ("/private/var/mobile/Library/MobileDevice/ProvisioningProfiles/mis.db", "mobile-library", "Mobile Library"),
        ("/private/var/root/Library/MobileDevice/ProvisioningProfiles/mis.db", "root-library", "Root Library"),
        ("/private/var/MobileDevice/mis.db", "mobile-device", "MobileDevice root"),
        ("/private/var/mobile/Library/Caches/MobileDevice/ProvisioningProfiles/mis.db", "mobile-cache", "Mobile Caches"),
        ("/private/var/db/MobileIdentityData/mis.db", "mid-mis", "MobileIdentityData"),
        ("/private/var/mobile/Library/MobileIdentityData/mis.db", "mid-mobile", "MobileIdentityData (mobile)"),
        ("/private/var/root/Library/MobileIdentityData/mis.db", "mid-root", "MobileIdentityData (root)")
    ]

    private static let scanRoots: [(path: String, maxDepth: Int)] = [
        ("/private/var/MobileDevice", 3),
        ("/private/var/mobile/Library/MobileDevice", 3),
        ("/private/var/root/Library/MobileDevice", 3),
        ("/private/var/db/MobileIdentityData", 2),
        ("/private/var/mobile/Library/MobileIdentityData", 2),
        ("/private/var/root/Library/MobileIdentityData", 2),
        ("/private/var/mobile/Library/Caches/MobileDevice", 3)
    ]

    static func existingTargets() -> [MisDBLocationInfo] {
        var out: [MisDBLocationInfo] = []
        var seen = Set<String>()
        func append(_ target: MisDBTarget, mustExist: Bool) {
            let key = target.path
            guard !seen.contains(key) else { return }
            let exists = isUsableDatabase(target.path)
            if exists || !mustExist {
                seen.insert(key)
                out.append(MisDBLocationInfo(target: target, exists: exists))
            }
        }
        append(.primary, mustExist: false)
        for alt in knownAlternates {
            append(MisDBTarget(path: alt.path, id: alt.id, label: alt.label), mustExist: true)
        }
        for found in discover() where !seen.contains(found.path) {
            seen.insert(found.path)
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

    private static func discover() -> [MisDBTarget] {
        var found: [MisDBTarget] = []
        var seenPaths = Set<String>()
        var visited = 0
        let maxVisited = 6000
        var candidates = 0
        let fm = FileManager.default
        for root in scanRoots {
            guard visited < maxVisited else { break }
            let rootURL = URL(fileURLWithPath: root.path, isDirectory: true)
            var rootIsDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &rootIsDir), rootIsDir.boolValue else { continue }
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
                guard depth <= root.maxDepth else { continue }
                let lower = url.lastPathComponent.lowercased()
                let pathLower = url.path.lowercased()
                let relevant = lower == "mis.db" || lower.hasSuffix(".sqlite") ||
                    lower.hasSuffix(".sqlite3") || lower.hasSuffix(".db") || lower.hasSuffix(".db3")
                guard relevant else { continue }
                let named = lower == "mis.db" || pathLower.contains("provisioningprofiles") ||
                    pathLower.contains("mobileidentitydata") || lower.contains("mis")
                guard named else { continue }
                guard candidates < 200 else { break }
                candidates += 1
                let path = url.path
                guard !seenPaths.contains(path), isUsableDatabase(path) else { continue }
                seenPaths.insert(path)
                let short = url.path.replacingOccurrences(of: "/private/var/", with: "")
                found.append(MisDBTarget(path: path, id: "found-\(found.count)", label: short))
            }
        }
        return found
    }
}
