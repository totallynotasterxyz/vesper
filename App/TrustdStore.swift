import Combine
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
    var walExists = false
    var shmExists = false
    var journalExists = false
    var modeText = ""
    var ownerText = ""
    var sanitized = false
    var path = TrustdPaths.main

    var sidecarNames: [String] {
        var out: [String] = []
        if walExists { out.append("-wal") }
        if shmExists { out.append("-shm") }
        if journalExists { out.append("-journal") }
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
    static let main = "/private/var/protected/trustd/valid.sqlite3"
    static let sidecarSuffixes = ["-wal", "-shm", "-journal"]

    static func sidecarPath(_ suffix: String) -> String { main + suffix }
    static var allPaths: [String] { [main] + sidecarSuffixes.map { main + $0 } }

    static func canonical(_ raw: String) -> String {
        let clean = (raw as NSString).standardizingPath
        if clean == "/var" { return "/private/var" }
        if clean.hasPrefix("/var/") { return "/private" + clean }
        return clean
    }

    static func isAllowed(_ raw: String) -> Bool {
        let path = canonical(raw)
        return path == directory || allPaths.contains(path)
    }
}

struct TrustdSnapshot {
    var mainData: Data
    var sidecars: [String: Data]
    var metas: [String: TrustdFileMeta]
    var parentMeta: TrustdFileMeta?
}

enum TrustdEngine {
    static let maxBytes: Int64 = 256 * 1024 * 1024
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

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func hasSQLiteHeader(_ data: Data) -> Bool {
        data.count >= 16 && data.prefix(16) == Data("SQLite format 3\0".utf8)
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
                                   requireCanonicalPath: Bool = true) -> String? {
        let clean = TrustdPaths.canonical(path)
        guard TrustdPaths.isAllowed(clean) else { return "path is not a trustd path" }
        var st = stat()
        guard lstat(clean, &st) == 0 else { return "stat failed: \(String(cString: strerror(errno)))" }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return "not a regular file" }
        guard st.st_nlink <= 8 else { return "unexpected link count" }
        guard st.st_size > 0, st.st_size <= maxBytes else { return "unexpected size" }
        if requireCanonicalPath {
            guard let resolved = clean.withCString({ realpath($0, nil) }) else {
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

    static func snapshotLive(requireCanonicalPath: Bool = true) -> (snapshot: TrustdSnapshot?, error: String?) {
        let main = TrustdPaths.main
        if let problem = regularFileProblem(main,
                                            requireCanonicalPath: requireCanonicalPath) {
            if FileManager.default.fileExists(atPath: main) {
                return (nil, problem)
            }
            return (nil, "valid.sqlite3 was not found at \(main).")
        }
        var st = stat()
        guard lstat(main, &st) == 0 else {
            return (nil, "stat failed: \(String(cString: strerror(errno)))")
        }
        let mainMeta = meta(from: st)
        // Capture the parent's original metadata before any read fallback can
        // temporarily hand the protected directory to mobile.
        var parentMeta: TrustdFileMeta?
        var pst = stat()
        if lstat(TrustdPaths.directory, &pst) == 0,
           (pst.st_mode & S_IFMT) == S_IFDIR {
            parentMeta = meta(from: pst)
        }
        var metas: [String: TrustdFileMeta] = [main: mainMeta]
        func failedRead(_ message: String) -> (snapshot: TrustdSnapshot?, error: String?) {
            // readRegularData can fall back to FileTools.readFile, which takes
            // temporary ownership. Put every captured metadata record (and the
            // parent directory) back even when a later read/validation fails.
            let partial = TrustdSnapshot(mainData: Data(), sidecars: [:],
                                         metas: metas, parentMeta: parentMeta)
            var out = message
            if let note = restoreMetaOnly(partial) {
                out += " Metadata restore warning: \(note)."
            }
            return (nil, out)
        }
        let mainRead = readRegularData(main)
        guard let mainData = mainRead.data else {
            return failedRead("\(main) read: \(mainRead.error ?? "unknown error")")
        }
        guard hasSQLiteHeader(mainData) else {
            return failedRead("valid.sqlite3 is not a SQLite database.")
        }
        var sidecars: [String: Data] = [:]
        for suffix in TrustdPaths.sidecarSuffixes {
            let path = TrustdPaths.sidecarPath(suffix)
            var sst = stat()
            guard lstat(path, &sst) == 0 else { continue }
            guard (sst.st_mode & S_IFMT) == S_IFREG else {
                return failedRead("\(path) is not a regular file.")
            }
            guard sst.st_nlink <= 8, sst.st_size >= 0, sst.st_size <= maxBytes else {
                return failedRead("\(path) has an unexpected size or link count.")
            }
            metas[path] = meta(from: sst)
            let read = readRegularData(path)
            guard let data = read.data else {
                return failedRead("\(path) read: \(read.error ?? "unknown error")")
            }
            sidecars[suffix] = data
        }
        return (TrustdSnapshot(mainData: mainData, sidecars: sidecars,
                               metas: metas, parentMeta: parentMeta), nil)
    }

    static func status() -> TrustdStatus {
        serialized { statusUnlocked() }
    }

    static func statusUnlocked(requireCanonicalPath: Bool = true) -> TrustdStatus {
        var result = TrustdStatus()
        result.checked = true
        result.path = TrustdPaths.main
        let main = TrustdPaths.main
        var st = stat()
        guard lstat(main, &st) == 0 else {
            let code = errno
            if code != ENOENT {
                result.error = "stat failed: \(String(cString: strerror(code)))"
            }
            return result
        }
        result.exists = true
        result.byteCount = Int64(st.st_size)
        result.modeText = String(format: "0%o", Int(st.st_mode & 0o7777))
        result.ownerText = "\(st.st_uid):\(st.st_gid)"
        let fm = FileManager.default
        result.walExists = fm.fileExists(atPath: TrustdPaths.sidecarPath("-wal"))
        result.shmExists = fm.fileExists(atPath: TrustdPaths.sidecarPath("-shm"))
        result.journalExists = fm.fileExists(atPath: TrustdPaths.sidecarPath("-journal"))

        if let problem = regularFileProblem(main,
                                            requireCanonicalPath: requireCanonicalPath) {
            result.error = problem
            return result
        }
        var mainData: Data?
        var sidecarData: [String: Data] = [:]
        var readFailure: String?
        let directMain = readStatusData(main)
        if let data = directMain.data {
            mainData = data
            for suffix in TrustdPaths.sidecarSuffixes {
                let src = TrustdPaths.sidecarPath(suffix)
                let exists = fm.fileExists(atPath: src)
                result.walExists = suffix == "-wal" ? exists : result.walExists
                result.shmExists = suffix == "-shm" ? exists : result.shmExists
                result.journalExists = suffix == "-journal" ? exists : result.journalExists
                guard exists else { continue }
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
        if sidecarData.count != TrustdPaths.sidecarSuffixes.filter({
            fm.fileExists(atPath: TrustdPaths.sidecarPath($0))
        }).count {
            mainData = nil
        }
        if mainData == nil {
            // A protected root-owned file may need temporary ownership just to
            // read; snapshotLive captures original metadata and we put it back.
            guard vesper_has_sandbox_access(),
                  let snap = snapshotLive(requireCanonicalPath: requireCanonicalPath).snapshot else {
                result.error = "read: \(readFailure ?? "unknown error")"
                return result
            }
            mainData = snap.mainData
            sidecarData = snap.sidecars
            if let metaNote = restoreMetaOnly(snap) {
                result.error = "metadata restore warning: \(metaNote)"
            }
        }
        guard let mainData else {
            result.error = "read: \(readFailure ?? "unknown error")"
            return result
        }
        guard hasSQLiteHeader(mainData) else {
            result.error = "valid.sqlite3 is not a SQLite database."
            return result
        }
        let fm2 = FileManager.default
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vesper-trustd-status-\(UUID().uuidString)", isDirectory: true)
        guard (try? fm2.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else {
            result.error = "could not create inspection folder"
            return result
        }
        defer { try? fm2.removeItem(at: dir) }
        let copy = dir.appendingPathComponent("valid.sqlite3").path
        guard fm2.createFile(atPath: copy, contents: mainData,
                             attributes: [.posixPermissions: 0o600]) else {
            result.error = "could not write inspection copy"
            return result
        }
        for suffix in TrustdPaths.sidecarSuffixes {
            guard let data = sidecarData[suffix] else { continue }
            guard fm2.createFile(atPath: copy + suffix, contents: data,
                                 attributes: [.posixPermissions: 0o600]) else {
                result.error = "could not copy sidecar \(suffix)"
                return result
            }
        }
        // A standalone WAL-mode file with no sidecars cannot be opened with
        // plain SQLITE_OPEN_READONLY: SQLite tries to create/attach the -shm
        // and fails with "unable to open database file". Verify it with
        // immutable=1, exactly like buildSanitizedData does for the tombstone.
        let hasSidecars = TrustdPaths.sidecarSuffixes.contains { sidecarData[$0] != nil }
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
            result.error = opened.1 ?? "could not open database"
            return result
        }
        defer { sqlite3_close(db) }
        let check = MisDBSQL.queryStrings(db, "PRAGMA quick_check")
        guard check.error == nil, check.values == ["ok"] else {
            result.error = "quick_check failed: \(check.error ?? check.values.joined(separator: "; "))"
            return result
        }
        let tables = MisDBSQL.queryStrings(
            db, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")
        guard tables.error == nil else {
            result.error = "schema read failed: \(tables.error ?? "unknown error")"
            return result
        }
        result.tableCount = tables.values.count
        var totalRows = 0
        for table in tables.values {
            let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
            let count = MisDBSQL.queryInt(db, "SELECT COUNT(*) FROM \"\(escaped)\"")
            if let err = count.error {
                result.error = "could not count \(table): \(err)"
                return result
            }
            totalRows += count.value ?? 0
        }
        result.rowCount = totalRows
        result.accessible = true
        result.sanitized = totalRows == 0 && (st.st_mode & 0o222) == 0 &&
            st.st_uid == getuid() && !result.walExists && !result.shmExists &&
            !result.journalExists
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
        var manifest: [String: Any] = [
            "format": 1,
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

    private struct BackupManifest {
        let entries: [ManifestEntry]
        let parentMeta: TrustdFileMeta?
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
        return BackupManifest(entries: entries, parentMeta: parentMeta)
    }

    // MARK: - Sanitized database builder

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
        if let wal = snapshot.sidecars["-wal"] {
            _ = fm.createFile(atPath: tmp + "-wal", contents: wal,
                              attributes: [.posixPermissions: 0o600])
        }
        if let journal = snapshot.sidecars["-journal"] {
            _ = fm.createFile(atPath: tmp + "-journal", contents: journal,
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
        let tables = MisDBSQL.queryStrings(
            db, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")
        guard tables.error == nil else {
            return (nil, "schema read failed: \(tables.error ?? "unknown error")")
        }
        for table in tables.values {
            let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
            if let err = MisDBSQL.exec(db, "DELETE FROM \"\(escaped)\";") {
                return (nil, "could not clear \(table): \(err)")
            }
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
        // Verify the standalone main file (no sidecars) opens cleanly and has
        // no rows. immutable=1 makes the read independent of WAL sidecars and
        // directory write permission, matching trustd's read-only open of the
        // installed 0444 tombstone.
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
        let verifyTables = MisDBSQL.queryStrings(
            verifyDB, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")
        guard verifyTables.error == nil else {
            return (nil, "sanitized copy schema read failed: \(verifyTables.error ?? "unknown error")")
        }
        for table in verifyTables.values {
            let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
            let count = MisDBSQL.queryInt(verifyDB, "SELECT COUNT(*) FROM \"\(escaped)\"")
            if let err = count.error {
                return (nil, "sanitized copy count failed for \(table): \(err)")
            }
            if let rows = count.value, rows != 0 {
                return (nil, "sanitized copy still has \(rows) row(s) in \(table)")
            }
            if count.value == nil {
                return (nil, "sanitized copy count returned no row for \(table)")
            }
        }
        guard let data = try? FileTools.readRegularNoFollow(tmp, maxBytes: maxBytes),
              hasSQLiteHeader(data) else {
            return (nil, "could not read sanitized database")
        }
        return (data, nil)
    }

    // MARK: - Metadata / ownership restore

    static func applyMeta(_ path: String, _ meta: TrustdFileMeta) -> String? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return "\(path) is missing" }
        let wantedMode = mode_t(meta.mode & 0o7777)
        if (st.st_mode & 0o7777) != wantedMode {
            if chmod(path, wantedMode) != 0 {
                return "chmod \(path): \(String(cString: strerror(errno)))"
            }
        }
        if st.st_flags != meta.flags {
            if lchflags(path, meta.flags) != 0 {
                // Ownership restore is more important than optional flags.
            }
        }
        guard lstat(path, &st) == 0 else { return "\(path) disappeared" }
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
        return nil
    }

    static func restoreParentMeta(_ meta: TrustdFileMeta?) -> String? {
        guard let meta else { return nil }
        return applyMeta(TrustdPaths.directory, meta)
    }

    /// Put ownership, mode and flags back after a read-only snapshot that may
    /// have had to take temporary ownership of an unreadable protected file.
    static func restoreMetaOnly(_ snapshot: TrustdSnapshot) -> String? {
        var errors: [String] = []
        for (path, meta) in snapshot.metas {
            if let err = applyMeta(path, meta) { errors.append(err) }
        }
        if let err = restoreParentMeta(snapshot.parentMeta) { errors.append(err) }
        return errors.isEmpty ? nil : errors.joined(separator: "; ")
    }

    // MARK: - Rollback helper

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
        }
        return FileTools.overwriteInPlace(path: path, data: data,
                                          createIfMissing: true, mode: mode)
    }

    static func restoreSnapshotFiles(_ snapshot: TrustdSnapshot) -> String? {
        let existing = TrustdPaths.allPaths.filter { path in
            var st = stat()
            return lstat(path, &st) == 0
        }
        _ = FileTools.makeWritable(items: existing, parent: TrustdPaths.directory,
                                   forceItems: true, forceParent: true)
        var errors: [String] = []
        func restoreData(path: String, data: Data, suffix: String) {
            var st = stat()
            if lstat(path, &st) == 0 {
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
            } else if let err = FileTools.overwriteInPlace(path: path, data: data,
                                                           createIfMissing: true, mode: 0o644) {
                errors.append("\(suffix): \(err)")
            }
        }
        restoreData(path: TrustdPaths.main, data: snapshot.mainData,
                    suffix: "valid.sqlite3")
        for suffix in TrustdPaths.sidecarSuffixes {
            let path = TrustdPaths.sidecarPath(suffix)
            var st = stat()
            let exists = lstat(path, &st) == 0
            if let data = snapshot.sidecars[suffix] {
                restoreData(path: path, data: data, suffix: suffix)
            } else if exists {
                if let err = FileTools.removeItem(atPath: path) {
                    errors.append("\(suffix) remove: \(err)")
                }
            }
        }
        for (path, meta) in snapshot.metas {
            if let err = applyMeta(path, meta) {
                errors.append(err)
            }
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
            let live = snapshotLive()
            guard let snapshot = live.snapshot else {
                return (false, live.error ?? "trustd cache was not found or could not be read.")
            }
            let built = buildSanitizedData(from: snapshot)
            guard let sanitized = built.data else {
                let metaNote = restoreMetaOnly(snapshot)
                var message = "Could not build a sanitized trustd database (\(built.error ?? "unknown error")); no live database was changed."
                if let metaNote { message += " Metadata restore warning: \(metaNote)." }
                return (false, message)
            }
            let backupResult = writeSnapshotBackup(snapshot)
            guard let backup = backupResult.backup, let backupDir = backupResult.dir else {
                let metaNote = restoreMetaOnly(snapshot)
                var message = "Could not create a verified trustd backup (\(backupResult.error ?? "unknown error")); no live database was changed."
                if let metaNote { message += " Metadata restore warning: \(metaNote)." }
                return (false, message)
            }
            let window = vesper_trustd_window_enter()
            defer { vesper_trustd_window_leave() }
            if window < 0 {
                try? FileManager.default.removeItem(at: backupDir)
                let detail = vesper_trustd_window_error()
                let message = detail.isEmpty
                    ? "Could not open the trustd path window; nothing was changed."
                    : "Could not open the trustd path window (\(detail)); nothing was changed."
                return (false, message)
            }
            let existing = TrustdPaths.allPaths.filter { path in
                var st = stat()
                return lstat(path, &st) == 0
            }
            let ownNote = FileTools.makeWritable(items: existing, parent: TrustdPaths.directory,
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
                    var st = stat()
                    guard lstat(path, &st) == 0 else { continue }
                    if let err = FileTools.removeItem(atPath: path) {
                        failure = "remove \(suffix): \(err)"
                        break
                    }
                }
            }
            var metaWarnings: [String] = []
            if failure == nil {
                // Keep the tombstone owned by mobile at mode 0444 so trustd
                // (which must not own it) cannot write or chmod revocation rows
                // back in, then restore the trustd folder's original owner/mode.
                if chmod(TrustdPaths.main, 0o444) != 0 {
                    metaWarnings.append("chmod valid.sqlite3 0444: \(String(cString: strerror(errno)))")
                }
                var checkStat = stat()
                if lstat(TrustdPaths.main, &checkStat) != 0 || checkStat.st_uid != getuid() {
                    metaWarnings.append("valid.sqlite3 is not owned by mobile after tombstone")
                }
                // Verify while the trustd directory is still mobile-owned:
                // restoring the original parent owner/mode first can block
                // traversal for the post-write read-back.
                let check = statusUnlocked(requireCanonicalPath: false)
                if !check.accessible || check.error != nil || !check.sanitized {
                    failure = "verification failed (\(check.error ?? "rows \(check.rowCount), mode \(check.modeText)"))"
                }
                if let parentError = restoreParentMeta(snapshot.parentMeta) {
                    if failure != nil {
                        failure = (failure ?? "") + "; parent metadata: \(parentError)"
                    } else {
                        failure = "parent metadata: \(parentError)"
                    }
                }
            }
            if let failure {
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
                if failure.contains("not permitted") {
                    message += " [sandbox: \(vesper_sandbox_probe_summary())]"
                }
                return (false, message)
            }
            var message = "Cleared trustd valid.sqlite3 (zero rows, mobile-owned 0444 tombstone, sidecars removed). Backup: Documents/ModBackups/Trustd/\(backup.name)."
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
                } else if let suffix = TrustdPaths.sidecarSuffixes.first(where: { TrustdPaths.sidecarPath($0) == entry.path }) {
                    sidecars[suffix] = data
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
            let backupSnapshot = TrustdSnapshot(mainData: mainData, sidecars: sidecars,
                                                metas: metas, parentMeta: parentMeta)
            // Validate the backup database before touching live state.
            let checkBuilt = buildSanitizedData(from: backupSnapshot)
            guard checkBuilt.data != nil else {
                return (false, "Backup database failed validation (\(checkBuilt.error ?? "unknown error")); nothing was changed.")
            }
            // Safety backup of current live state.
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
            let window = vesper_trustd_window_enter()
            defer { vesper_trustd_window_leave() }
            if window < 0 {
                try? fm.removeItem(at: safetyDir)
                let detail = vesper_trustd_window_error()
                let message = detail.isEmpty
                    ? "Could not open the trustd path window; nothing was changed."
                    : "Could not open the trustd path window (\(detail)); nothing was changed."
                return (false, message)
            }
            let existing = TrustdPaths.allPaths.filter { path in
                var st = stat()
                return lstat(path, &st) == 0
            }
            let ownNote = FileTools.makeWritable(items: existing, parent: TrustdPaths.directory,
                                                 forceItems: true, forceParent: true)
            var failure: String?
            if let err = replaceFile(path: TrustdPaths.main, data: mainData,
                                     mode: 0o644) {
                failure = "write valid.sqlite3: \(err)"
            } else {
                for suffix in TrustdPaths.sidecarSuffixes {
                    let path = TrustdPaths.sidecarPath(suffix)
                    var st = stat()
                    let exists = lstat(path, &st) == 0
                    if let data = sidecars[suffix] {
                        if let err = replaceFile(path: path, data: data, mode: 0o644) {
                            failure = "write \(suffix): \(err)"
                            break
                        }
                    } else if exists {
                        if let err = FileTools.removeItem(atPath: path) {
                            failure = "remove \(suffix): \(err)"
                            break
                        }
                    }
                }
            }
            if failure == nil {
                // Verify live bytes before changing ownership away.
                let readBack = readRegularData(TrustdPaths.main)
                if readBack.data != mainData {
                    failure = "read-back verification failed"
                }
            }
            if failure == nil {
                var metaErrors: [String] = []
                for (path, data) in sidecars {
                    let full = TrustdPaths.main + path
                    if let meta = metas[full] {
                        if let err = applyMeta(full, meta) { metaErrors.append(err) }
                    }
                    _ = data
                }
                if let meta = metas[TrustdPaths.main] {
                    if let err = applyMeta(TrustdPaths.main, meta) { metaErrors.append(err) }
                }
                if let err = restoreParentMeta(parentMeta) { metaErrors.append(err) }
                if !metaErrors.isEmpty {
                    failure = "metadata restore: " + metaErrors.joined(separator: "; ")
                }
            }
            if let failure {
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
            var message = "Restored trustd valid.sqlite3 from backup \(dir.lastPathComponent)."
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
        beginOperation {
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
        beginOperation {
            TrustdEngine.restore(from: backupURL)
        }
    }

    private func beginOperation(_ work: @escaping () -> (ok: Bool, message: String)) {
        generation += 1
        clearBusyOnReload = false
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = work()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.banner = result.message
                self.bannerIsError = !result.ok
                UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
                // Keep busy until the new status/backups have been applied so
                // buttons cannot act on the pre-operation state.
                self.reload(clearBusy: true)
            }
        }
    }
}
