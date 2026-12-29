import Combine
import CryptoKit
import Darwin
import Foundation
import SQLite3
import UIKit

extension MisDBSQL {
    // MARK: - Verification

    static func verifyDatabase(_ path: String) -> String? {
        MisDBInspector.verify(path).error
    }

    private static func targetForDestination(_ path: String) -> MisDBTarget {
        if path == MisDBTarget.primaryPath { return .primary }
        return MisDBTarget(path: path, id: "live", label: "Live")
    }

    private static func pageSize(_ path: String) -> Int? {
        let opened = openChecked(path, readonly: true, busyMS: 1500)
        guard let db = opened.0 else { return nil }
        defer { sqlite3_close(db) }
        return queryInt(db, "PRAGMA page_size").value
    }

    private struct BackupAttempt {
        let error: String?
        let retryable: Bool
        let readonlyOrPermission: Bool
        let busy: Bool
    }

    private static func runBackupOnce(from sourcePath: String, to destinationPath: String,
                                      removeDestination: Bool, createDestination: Bool,
                                      sourceReadonly: Bool) -> BackupAttempt {
        let source = openChecked(sourcePath, readonly: sourceReadonly, createIfMissing: false, busyMS: 3000)
        guard let src = source.0 else {
            let message = source.1 ?? "Could not open source database."
            let isPerm = isReadonlyOrPermissionFailure(message)
            return BackupAttempt(error: "source open: \(message)", retryable: isPerm,
                                 readonlyOrPermission: isPerm, busy: false)
        }
        let dest = openChecked(destinationPath, readonly: false, createIfMissing: createDestination,
                               busyMS: 3000)
        guard let dst = dest.0 else {
            sqlite3_close(src)
            let message = dest.1 ?? "Could not open destination database."
            let isPerm = isReadonlyOrPermissionFailure(message)
            return BackupAttempt(error: "destination open: \(message)", retryable: isPerm,
                                 readonlyOrPermission: isPerm, busy: false)
        }
        var closeDest = true
        var closeSrc = true
        defer {
            if closeDest { sqlite3_close(dst) }
            if closeSrc { sqlite3_close(src) }
        }
        guard let handle = sqlite3_backup_init(dst, "main", src, "main") else {
            let message = "backup init: source \(lastError(src)); destination \(lastError(dst))"
            let srcCode = primaryErrorCode(src)
            let dstCode = primaryErrorCode(dst)
            let perm = srcCode == SQLITE_READONLY || srcCode == SQLITE_PERM ||
                dstCode == SQLITE_READONLY || dstCode == SQLITE_PERM ||
                isReadonlyOrPermissionFailure(message)
            let busy = srcCode == SQLITE_BUSY || srcCode == SQLITE_LOCKED ||
                dstCode == SQLITE_BUSY || dstCode == SQLITE_LOCKED
            return BackupAttempt(error: message, retryable: perm || busy, readonlyOrPermission: perm, busy: busy)
        }
        var stepError: String?
        var completed = false
        var sawBusy = false
        for _ in 0..<12 {
            let rc = sqlite3_backup_step(handle, -1)
            if rc == SQLITE_DONE {
                completed = true
                break
            }
            if rc == SQLITE_OK { continue }
            if rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                sawBusy = true
                Thread.sleep(forTimeInterval: 0.2)
                continue
            }
            stepError = "source: \(lastError(src)); destination: \(lastError(dst))"
            break
        }
        let finishRC = sqlite3_backup_finish(handle)
        if stepError == nil && (!completed || (finishRC != SQLITE_DONE && finishRC != SQLITE_OK)) {
            if !completed {
                stepError = sawBusy
                    ? "backup did not finish (database busy/locked)"
                    : "backup did not reach SQLITE_DONE (finish rc=\(finishRC))"
            } else {
                stepError = "backup finish: source \(lastError(src)); destination \(lastError(dst))"
            }
        }
        if let stepError {
            let srcCode = primaryErrorCode(src)
            let dstCode = primaryErrorCode(dst)
            let perm = srcCode == SQLITE_READONLY || srcCode == SQLITE_PERM ||
                dstCode == SQLITE_READONLY || dstCode == SQLITE_PERM ||
                isReadonlyOrPermissionFailure(stepError)
            let busy = srcCode == SQLITE_BUSY || srcCode == SQLITE_LOCKED ||
                dstCode == SQLITE_BUSY || dstCode == SQLITE_LOCKED || sawBusy
            return BackupAttempt(error: stepError, retryable: perm || busy, readonlyOrPermission: perm, busy: busy)
        }
        if removeDestination {
            let mode = queryText(dst, "PRAGMA journal_mode = DELETE")
            if let err = mode.error {
                return BackupAttempt(error: "could not set journal_mode: \(err)", retryable: false,
                                     readonlyOrPermission: false, busy: false)
            }
            if let value = mode.value?.lowercased(), value != "delete" && value != "memory" {
                return BackupAttempt(error: "destination journal_mode is \(value), expected delete",
                                     retryable: false, readonlyOrPermission: false, busy: false)
            }
        } else {
            // Restore target is live and may be held open by a daemon; a
            // busy checkpoint is not a failed restore. Writers see the WAL.
            _ = checkpoint(dst, mode: .passive)
        }
        closeDest = false
        closeSrc = false
        sqlite3_close(dst)
        sqlite3_close(src)
        return BackupAttempt(error: nil, retryable: false, readonlyOrPermission: false, busy: false)
    }

    /// Core backup routine; callers must already hold the required path
    /// window when targeting a MobileDevice location.
    static func backupDatabaseCore(from sourcePath: String, to destinationPath: String,
                                   removeDestination: Bool, createDestination: Bool,
                                   target: MisDBTarget) -> String? {
        let fm = FileManager.default
        let sourceIsLive = sourcePath == target.path
        let destIsLive = destinationPath == target.path
        if removeDestination {
            removeDatabaseFiles(at: destinationPath)
            let parent = (destinationPath as NSString).deletingLastPathComponent
            if !fm.fileExists(atPath: parent) {
                _ = try? fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
            }
        } else if !fm.fileExists(atPath: destinationPath) {
            return "destination database does not exist"
        }

        var sourceReadonly = true
        var lastError: String?
        var lastPerm = false
        for attempt in 0..<4 {
            if attempt > 0 {
                _ = ensureSandboxAccess()
                if sourceIsLive {
                    _ = ownershipFallback(for: target, force: attempt >= 2)
                }
                if destIsLive {
                    _ = ensureLiveWritableBody(target: target, force: attempt >= 2)
                }
                if lastPerm { sourceReadonly = false }
                Thread.sleep(forTimeInterval: 0.2)
            }
            let result = runBackupOnce(from: sourcePath, to: destinationPath,
                                       removeDestination: removeDestination,
                                       createDestination: createDestination,
                                       sourceReadonly: sourceReadonly)
            if result.error == nil {
                return nil
            }
            lastError = result.error
            lastPerm = result.readonlyOrPermission
            if !result.retryable { break }
        }
        if removeDestination { removeDatabaseFiles(at: destinationPath) }
        return lastError ?? "backup failed"
    }

    static func backupDatabase(from sourcePath: String, to destinationPath: String,
                               removeDestination: Bool = true,
                               target: MisDBTarget? = nil) -> String? {
        let windowTarget: MisDBTarget
        if let target {
            windowTarget = target
        } else if destinationPath.hasPrefix("/private/var/MobileDevice/") {
            windowTarget = targetForDestination(destinationPath)
        } else if sourcePath.hasPrefix("/private/var/MobileDevice/") {
            windowTarget = targetForDestination(sourcePath)
        } else {
            windowTarget = .primary
        }
        let entered = withWindowRequired(target: windowTarget) { () -> String? in
            if let error = backupDatabaseCore(from: sourcePath, to: destinationPath,
                                              removeDestination: removeDestination,
                                              createDestination: removeDestination,
                                              target: windowTarget) {
                return error
            }
            if removeDestination {
                if let verifyError = verifyDatabase(destinationPath) {
                    removeDatabaseFiles(at: destinationPath)
                    return "created backup failed verification: \(verifyError)"
                }
            }
            return nil
        }
        if entered.status < 0 { return windowUnavailableMessage() }
        guard let result = entered.value else { return "backup failed" }
        return result
    }

    // MARK: - Backups

    private static func manifestURL(for backupFile: URL) -> URL {
        backupFile.deletingLastPathComponent().appendingPathComponent("manifest.plist")
    }

    private struct HashCacheKey: Hashable {
        let dev: dev_t
        let ino: ino_t
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private static let hashCacheLock = NSLock()
    private static var hashCache: [HashCacheKey: String] = [:]

    private static func sha256Hex(_ path: String) -> String? {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0, st.st_size <= MisDBInspector.maxDatabaseBytes else { return nil }
        let key = HashCacheKey(dev: st.st_dev, ino: st.st_ino, size: Int64(st.st_size),
                               mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec)
        hashCacheLock.lock()
        let cached = hashCache[key]
        hashCacheLock.unlock()
        if let cached { return cached }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let n = buffer.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return read(fd, base, raw.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            buffer.withUnsafeBytes { raw in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: raw.prefix(n)))
            }
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        hashCacheLock.lock()
        if hashCache.count > 128 { hashCache.removeAll(keepingCapacity: true) }
        hashCache[key] = hex
        hashCacheLock.unlock()
        return hex
    }

    private static func readManifest(for backupFile: URL) -> (path: String, label: String, sha256: String?)? {
        let url = manifestURL(for: backupFile)
        guard let data = try? FileTools.readRegularNoFollow(url.path, maxBytes: 1_048_576),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = plist as? [String: Any],
              let rawPath = dict["path"] as? String,
              let label = dict["label"] as? String else { return nil }
        let path = canonicalVarPath(rawPath)
        guard path.hasPrefix("/private/var/") else { return nil }
        return (path, label, dict["sha256"] as? String)
    }

    static func canonicalVarPath(_ raw: String) -> String {
        let clean = (raw as NSString).standardizingPath
        if clean == "/var" { return "/private/var" }
        if clean.hasPrefix("/var/") { return "/private" + clean }
        return clean
    }

    private static func writeManifest(in dir: URL, target: MisDBTarget, schema: MisDBSchema,
                                      byteCount: Int) -> String? {
        let backupPath = dir.appendingPathComponent("mis.db").path
        guard let sha = sha256Hex(backupPath) else { return "could not hash backup" }
        let dict: [String: Any] = [
            "format": 1,
            "path": target.path,
            "label": target.label,
            "createdAt": Date(),
            "schemaVersion": schema.schemaVersion ?? "",
            "byteCount": byteCount,
            "sha256": sha
        ]
        guard PropertyListSerialization.propertyList(dict, isValidFor: .xml),
              let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) else {
            return "could not serialize backup manifest"
        }
        let url = dir.appendingPathComponent("manifest.plist")
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            return "could not write backup manifest: \(error.localizedDescription)"
        }
        guard let readBack = try? Data(contentsOf: url),
              let parsed = try? PropertyListSerialization.propertyList(from: readBack, format: nil),
              let check = parsed as? [String: Any],
              (check["path"] as? String) == target.path,
              (check["sha256"] as? String) == sha else {
            return "backup manifest verification failed"
        }
        return nil
    }

    private static func statSize(_ path: String) -> Int? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return Int(st.st_size)
    }

    static func backupLiveDetailed(target: MisDBTarget = .primary) -> (backup: MisDBBackup?, error: String?) {
        serialized { backupLiveDetailedUnlocked(target: target) }
    }

    static func backupLiveDetailedUnlocked(target: MisDBTarget) -> (backup: MisDBBackup?, error: String?) {
        _ = ensureSandboxAccess()
        let entered = withWindowRequired(target: target) {
            backupLiveDetailedBody(target: target)
        }
        guard let result = entered.value else {
            return (nil, windowUnavailableMessage())
        }
        return result
    }

    static func backupLiveDetailedBody(target: MisDBTarget) -> (backup: MisDBBackup?, error: String?) {
        guard FileManager.default.fileExists(atPath: target.path) else {
            return (nil, "mis.db was not found at \(target.path)")
        }
        if let fileError = MisDBInspector.isRegularSafeFile(target.path) {
            return (nil, fileError)
        }
        let fm = FileManager.default
        let backupRoot = FileTools.backupFolder(for: "MisDB")
        guard let dir = FileTools.uniqueDirectory(in: backupRoot,
                                                  stamp: "\(FileTools.stamp())-\(target.id)") else {
            return (nil, "could not create backup folder")
        }
        let dest = dir.appendingPathComponent("mis.db")
        _ = ensureLiveWritableBody(target: target, force: false)
        var error = backupDatabaseCore(from: target.path, to: dest.path,
                                       removeDestination: true, createDestination: true,
                                       target: target)
        if error != nil, let first = error, isReadonlyOrPermissionFailure(first) {
            _ = ensureSandboxAccess()
            _ = ownershipFallback(for: target, force: true)
            error = backupDatabaseCore(from: target.path, to: dest.path,
                                       removeDestination: true, createDestination: true,
                                       target: target)
        }
        if let error {
            try? fm.removeItem(at: dir)
            return (nil, error)
        }
        let verification = MisDBInspector.verify(dest.path)
        guard let verified = verification.schema else {
            try? fm.removeItem(at: dir)
            return (nil, verification.error ?? "backup verification failed")
        }
        guard let size = statSize(dest.path) else {
            try? fm.removeItem(at: dir)
            return (nil, "could not read backup size")
        }
        if let manifestError = writeManifest(in: dir, target: target, schema: verified, byteCount: size) {
            try? fm.removeItem(at: dir)
            return (nil, manifestError)
        }
        let backup = MisDBBackup(url: dest, byteCount: size, path: target.path,
                                 locationLabel: target.label, verified: true)
        return (backup, nil)
    }

    static func backupLive() -> MisDBBackup? {
        backupLiveDetailed(target: .primary).backup
    }

    static func backupAllDetailed() -> (backups: [MisDBBackup], failures: [String]) {
        serialized {
            let targets = existingTargets()
            guard !targets.isEmpty else {
                return ([], ["No mis.db was found at any known location."])
            }
            var saved: [MisDBBackup] = []
            var failures: [String] = []
            for target in targets {
                let result = backupLiveDetailedUnlocked(target: target)
                if let backup = result.backup {
                    saved.append(backup)
                } else {
                    failures.append("[\(target.label)] \(result.error ?? "unknown error")")
                }
            }
            return (saved, failures)
        }
    }

    /// Compatibility entry point. Produces a self-contained verified
    /// backup via SQLite's online backup API (never a raw file copy).
    static func rawSnapshotBackup(to dir: URL) -> String? {
        serialized {
            _ = ensureSandboxAccess()
            if FileTools.ensureDirectory(dir) != nil { return "could not create snapshot folder" }
            let dest = dir.appendingPathComponent("mis.db")
            let entered = withWindowRequired(target: .primary) { () -> String? in
                if let fileError = MisDBInspector.isRegularSafeFile(MisDBTarget.primaryPath) {
                    return fileError
                }
                let error = backupDatabaseCore(from: MisDBTarget.primaryPath, to: dest.path,
                                               removeDestination: true, createDestination: true,
                                               target: .primary)
                if let error {
                    removeDatabaseFiles(at: dest.path)
                    return error
                }
                let verified = MisDBInspector.verify(dest.path)
                guard let schema = verified.schema else {
                    removeDatabaseFiles(at: dest.path)
                    return verified.error ?? "backup verification failed"
                }
                if let size = statSize(dest.path) {
                    if let manifestErr = writeManifest(in: dir, target: .primary, schema: schema, byteCount: size) {
                        removeDatabaseFiles(at: dest.path)
                        return manifestErr
                    }
                }
                return nil
            }
            guard let value = entered.value else { return windowUnavailableMessage() }
            return value
        }
    }

    static func listBackups() -> [MisDBBackup] {
        serialized {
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
                    var st = stat()
                    guard lstat(db.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
                    let manifest = readManifest(for: db)
                    let verified: Bool
                    if let manifest, st.st_size <= MisDBInspector.maxDatabaseBytes,
                       let expected = manifest.sha256, !expected.isEmpty {
                        verified = sha256Hex(db.path) == expected
                    } else {
                        verified = false
                    }
                    return MisDBBackup(url: db, byteCount: Int(st.st_size),
                                       path: manifest?.path ?? dbPath,
                                       locationLabel: manifest?.label ?? "Primary",
                                       verified: verified)
                }
                .sorted { $0.name > $1.name }
        }
    }

    private static func allowedRestoreTargets() -> [MisDBTarget] {
        var targets: [MisDBTarget] = [.primary]
        for target in MisDBLocations.knownTargets() + MisDBLocations.existingTargets().map(\.target) {
            if !targets.contains(where: { $0.path == target.path }) {
                targets.append(target)
            }
        }
        return targets
    }

    private static func isLegacyPrimaryBackupFolder(_ name: String) -> Bool {
        // Pre-1.4.9 backups had timestamp-only names (yyyy-MM-dd_HH-mm-ss[-N])
        // with no location suffix and no manifest.plist.
        let pattern = #"^\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}(-\d{1,2})?$"#
        return name.range(of: pattern, options: .regularExpression) != nil
    }

    private static func verifyDatabaseWithBusyRetry(_ path: String) -> String? {
        var lastErr: String?
        for attempt in 0..<3 {
            if let err = verifyDatabase(path) {
                lastErr = err
                let lower = err.lowercased()
                if (lower.contains("locked") || lower.contains("busy")) && attempt < 2 {
                    Thread.sleep(forTimeInterval: 0.25)
                    continue
                }
                return err
            }
            return nil
        }
        return lastErr
    }

    static func restore(from backupURL: URL) -> (ok: Bool, message: String) {
        serialized {
            let root = canonicalVarPath(FileTools.backupFolder(for: "MisDB").path)
            let source = canonicalVarPath(backupURL.path)
            guard source.hasPrefix(root + "/"), source.hasSuffix("/mis.db"),
                  !source.contains("/../") else {
                return (false, "Backup path is outside the Vesper mis.db backup folder.")
            }
            guard FileManager.default.fileExists(atPath: source) else {
                return (false, "The backup database is missing.")
            }
            if let error = verifyDatabase(source) {
                return (false, error)
            }
            let sourceFileURL = URL(fileURLWithPath: source)
            let backupName = sourceFileURL.deletingLastPathComponent().lastPathComponent
            let manifestExists = FileManager.default.fileExists(atPath: manifestURL(for: sourceFileURL).path)
            let manifest = readManifest(for: sourceFileURL)
            let desiredPath: String
            if let manifest {
                guard let expected = manifest.sha256, !expected.isEmpty else {
                    return (false, "Backup manifest is missing its SHA-256 digest; refusing to restore.")
                }
                guard sha256Hex(source) == expected else {
                    return (false, "Backup integrity check failed (SHA-256 mismatch); refusing to restore.")
                }
                desiredPath = manifest.path
            } else if !manifestExists && isLegacyPrimaryBackupFolder(backupName) {
                desiredPath = dbPath
            } else {
                return (false, "Backup manifest is missing or unreadable; refusing to restore an unverified backup.")
            }
            guard let target = allowedRestoreTargets().first(where: { $0.path == desiredPath }) else {
                return (false, "Backup targets an unknown mis.db location (\(desiredPath)).")
            }
            _ = ensureSandboxAccess()
            let entered = withWindowRequired(target: target) {
                restoreBody(source: source, target: target, backupName: backupName)
            }
            guard let result = entered.value else {
                return (false, windowUnavailableMessage())
            }
            return result
        }
    }

    private static func restoreBody(source: String, target: MisDBTarget,
                                    backupName: String) -> (ok: Bool, message: String) {
        guard FileManager.default.fileExists(atPath: target.path) else {
            return (false, "No live mis.db exists at \(target.path); refusing to create one.")
        }
        if let fileError = MisDBInspector.isRegularSafeFile(target.path) {
            return (false, "Refusing to replace mis.db: \(fileError).")
        }
        guard let srcPage = pageSize(source) else {
            return (false, "Could not inspect backup page size; refusing to restore.")
        }
        if let dstPage = pageSize(target.path), srcPage != dstPage {
            return (false, "Backup page size (\(srcPage)) differs from live mis.db (\(dstPage)); not restored.")
        }
        let ownNote = ensureLiveWritableBody(target: target, force: false)
        let safety = backupLiveDetailedBody(target: target)
        guard let safetyBackup = safety.backup else {
            return (false, annotate(
                "Restore cancelled: could not back up the current mis.db first (\(safety.error ?? "unknown error")).",
                with: ownNote))
        }
        if let error = backupDatabaseCore(from: source, to: target.path,
                                          removeDestination: false, createDestination: false,
                                          target: target) {
            let rollback = backupDatabaseCore(from: safetyBackup.url.path, to: target.path,
                                              removeDestination: false, createDestination: false,
                                              target: target)
            let rollbackNote: String
            if rollback == nil && verifyDatabaseWithBusyRetry(target.path) == nil {
                rollbackNote = " The previous database was restored from the safety backup and verified."
            } else {
                rollbackNote = " Rolling back from the safety backup also failed (\(rollback ?? "verification failed")); restore it manually from \(safetyBackup.url.path)."
            }
            return (false, annotate("Restore failed: \(error). \(livePermissionSummary(target: target)).\(rollbackNote)", with: ownNote))
        }
        if let error = verifyDatabaseWithBusyRetry(target.path) {
            let rollback = backupDatabaseCore(from: safetyBackup.url.path, to: target.path,
                                              removeDestination: false, createDestination: false,
                                              target: target)
            let rollbackVerified = rollback == nil && verifyDatabaseWithBusyRetry(target.path) == nil
            let rollbackNote = rollbackVerified
                ? " The previous database was restored from the safety backup and verified."
                : " Rolling back from the safety backup failed; restore it manually from \(safetyBackup.url.path)."
            return (false, annotate("Restore wrote mis.db on \(target.label) but verification failed: \(error).\(rollbackNote)", with: ownNote))
        }
        PendingChange.post(subsystem: "Mis.db", kind: .reboot)
        return (true, "Restored \(target.label) mis.db from backup \(backupName). Reboot or relaunch affected apps to be safe.")
    }
}

@MainActor
final class MisDBStore: ObservableObject {
    @Published private(set) var status = MisDBStatus()
    @Published private(set) var statuses: [MisDBStatus] = []
    @Published private(set) var backups: [MisDBBackup] = []
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false

    private var generation = 0

    /// True only when every existing, accessible mis.db location has a fully
    /// verified trigger set.
    var allHardened: Bool {
        let found = statuses.filter { $0.exists }
        guard !found.isEmpty else { return false }
        return found.allSatisfy { $0.accessible && $0.bypassInstalled }
    }

    var existingStatuses: [MisDBStatus] {
        statuses.filter { $0.exists || $0.error != nil }
    }

    private func applyStatuses(_ list: [MisDBStatus]) {
        statuses = list
        if let primary = list.first(where: { $0.path == MisDBSQL.dbPath }) {
            status = primary
        } else if let first = list.first {
            status = first
        } else {
            status = MisDBStatus()
        }
    }

    func refresh() {
        generation += 1
        let gen = generation
        DispatchQueue.global(qos: .userInitiated).async {
            let nextStatuses = MisDBSQL.statuses()
            let nextBackups = MisDBSQL.listBackups()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isBusy, self.generation == gen else { return }
                self.applyStatuses(nextStatuses)
                self.backups = nextBackups
            }
        }
    }

    func backupNow() {
        guard !isBusy else { return }
        beginOperation {
            let result = MisDBSQL.backupAllDetailed()
            return Self.backupResult(result.backups, failures: result.failures)
        }
    }

    nonisolated private static func backupResult(_ saved: [MisDBBackup], failures: [String]) -> (ok: Bool, message: String) {
        if failures.isEmpty && !saved.isEmpty {
            let names = saved.map { $0.name }.joined(separator: ", ")
            return (true, "Saved \(saved.count) verified mis.db backup(s) to Documents/ModBackups/MisDB (\(names)).")
        }
        if saved.isEmpty {
            return (false, "Could not back up mis.db: \(failures.joined(separator: " ")) Nothing was changed.")
        }
        let names = saved.map { $0.name }.joined(separator: ", ")
        return (false, "Saved \(saved.count) backup(s) (\(names)), but some locations failed: \(failures.joined(separator: " "))")
    }

    func installBypass(cleanRejections: Bool) {
        guard !isBusy else { return }
        beginOperation {
            MisDBSQL.installAll(cleanRejections: cleanRejections)
        }
    }

    func removeBypass() {
        guard !isBusy else { return }
        beginOperation {
            MisDBSQL.removeAll()
        }
    }

    func restore(from backupURL: URL) {
        guard !isBusy else { return }
        beginOperation {
            MisDBSQL.restore(from: backupURL)
        }
    }

    private func beginOperation(_ work: @escaping () -> (ok: Bool, message: String)) {
        generation += 1
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = work()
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
