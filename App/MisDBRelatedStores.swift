import Darwin
import Foundation

/// Read-only inventory of other on-device files that can carry provisioning
/// or certificate revocation state. Nothing here modifies, chowns or repairs
/// these files: trustd and AMFI-backed stores are entitlement-protected or
/// overwritten from Apple assets, so only visibility is safe.
struct RelatedRevokeStore: Identifiable, Sendable, Equatable {
    let id: String
    let label: String
    let path: String
    let note: String
    let exists: Bool
    let isRegular: Bool
    let byteCount: Int64
    let readable: Bool
    let writable: Bool

    var stateText: String {
        guard exists else { return "absent" }
        if !isRegular { return "not a regular file" }
        var parts: [String] = ["present"]
        parts.append(readable ? "readable" : "unreadable")
        parts.append(writable ? "writable" : "read-only")
        return parts.joined(separator: " · ")
    }

    var sizeText: String {
        guard exists, isRegular else { return "" }
        return ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }
}

enum MisDBRelatedStores {
    private struct Description {
        let id: String
        let label: String
        let path: String
        let note: String
    }

    private static let mobileIdentityDirectories: [String] = [
        "/private/var/db/MobileIdentityData",
        "/private/var/mobile/Library/MobileIdentityData",
        "/private/var/root/Library/MobileIdentityData"
    ]

    private static let mobileIdentityFiles: [(name: String, label: String, note: String)] = [
        ("denylist.map", "AMFI denylist", "MobileAsset CDHash denylist pushed to AMFI; binary format, read-only."),
        ("DocumentCheckerDefinition.plist", "Document checker", "Companion MobileAsset definition; read-only."),
        ("UserOverriddenCdHashes.plist", "User CDHash overrides", "User-allowed CDHash overrides, not a ban list; read-only."),
        ("AuthList.plist", "Auth list", "Authorization list; not a ban list and never cleared."),
        ("OIDs.plist", "OID list", "OID metadata; not a ban list and never cleared."),
        ("AGP.plist", "Legacy grace periods", "Pre-iOS 26 grace periods migrated into mis.db at start."),
        ("Indeterminates.plist", "Legacy indeterminates", "Pre-iOS 26 state migrated into mis.db at start."),
        ("Rejections.plist", "Legacy rejections", "Pre-iOS 26 rejections; Remove Blacklist backs up and clears it."),
        ("AuthListBannedUpps.plist", "Legacy banned profiles", "Pre-iOS 26 banned profile UUIDs; Remove Blacklist clears it."),
        ("AuthListBannedCdHashes.plist", "Legacy banned hashes", "Pre-iOS 26 banned CDHashes; Remove Blacklist clears it."),
        ("UserTrustedUpps.plist", "Legacy user trust", "Pre-iOS 26 trusted profiles migrated into mis.db at start."),
        ("UserTrust.db", "Legacy user trust DB", "Pre-iOS 26 trust SQLite database migrated into mis.db at start."),
        ("LaunchWarning.db", "Launch warning DB", "Optional launch-warning store when present on this build.")
    ]

    private static let trustdFiles: [(path: String, label: String, note: String)] = [
        ("/private/var/protected/trustd/valid.sqlite3", "trustd CRLite database",
         "Certificate revocation (CRLite) cache; clear it from the trustd cache screen."),
        ("/private/var/protected/trustd/private/ocspcache.sqlite3", "trustd OCSP cache",
         "Certificate OCSP response cache; clear it from the trustd cache screen."),
        ("/private/var/protected/trustd/private/TrustStore.sqlite3", "trustd trust store",
         "System trust store; trustd-entitlement protected, status only."),
        ("/private/var/protected/trustd/private/Admin.plist", "trustd admin settings",
         "Trustd administration plist; read-only status."),
        ("/private/var/mobile/Library/Keychains/TrustStore.sqlite3", "Keychain trust store",
         "Per-user trust store when present; read-only status."),
        ("/private/var/mobile/Library/Keychains/TrustSettings.plist", "User trust settings",
         "Per-user certificate trust settings; read-only status.")
    ]

    private static let trustdPrivateRoot = "/private/var/protected/trustd/private"
    private static let trustdUserFiles: [(name: String, label: String, note: String)] = [
        ("ocspcache.sqlite3", "trustd OCSP cache (per-user)",
         "Per-user OCSP response cache; the main trustd cache is cleared from the trustd cache screen."),
        ("TrustStore.sqlite3", "trustd trust store (per-user)",
         "Per-user trust store; read-only status.")
    ]

    private static func describe(_ item: Description) -> RelatedRevokeStore {
        var st = stat()
        guard lstat(item.path, &st) == 0 else {
            return RelatedRevokeStore(id: item.id, label: item.label, path: item.path,
                                      note: item.note, exists: false, isRegular: false,
                                      byteCount: 0, readable: false, writable: false)
        }
        let regular = (st.st_mode & S_IFMT) == S_IFREG
        var readable = false
        var writable = false
        if regular {
            errno = 0
            readable = faccessat(AT_FDCWD, item.path, R_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0
            errno = 0
            writable = faccessat(AT_FDCWD, item.path, W_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0
        }
        return RelatedRevokeStore(id: item.id, label: item.label, path: item.path,
                                  note: item.note, exists: true, isRegular: regular,
                                  byteCount: Int64(st.st_size), readable: readable, writable: writable)
    }

    private static let hexDigits = CharacterSet(charactersIn: "0123456789abcdefABCDEF")

    private static let profileDirectories: [String] = [
        "/private/var/MobileDevice/ProvisioningProfiles",
        "/private/var/mobile/Library/MobileDevice/ProvisioningProfiles",
        "/private/var/root/Library/MobileDevice/ProvisioningProfiles",
        "/private/var/Library/MobileDevice/ProvisioningProfiles",
        "/private/var/db/MobileDevice/ProvisioningProfiles",
        "/private/var/mobile/Library/Caches/MobileDevice/ProvisioningProfiles",
        "/private/var/root/Library/Caches/MobileDevice/ProvisioningProfiles",
        "/private/var/Library/Caches/MobileDevice/ProvisioningProfiles"
    ]

    private static func isLegacyProfileName(_ name: String) -> Bool {
        if UUID(uuidString: name) != nil { return true }
        if name.lowercased().hasSuffix(".mobileprovision") { return true }
        if name.count == 40 && name.unicodeScalars.allSatisfy({ hexDigits.contains($0) }) {
            return true
        }
        return false
    }

    static func legacyProfileCount() -> Int {
        var count = 0
        var seenInodes = Set<String>()
        for dir in profileDirectories {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for name in names where isLegacyProfileName(name) {
                let path = (dir as NSString).appendingPathComponent(name)
                var st = stat()
                guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
                let inodeKey = "\(st.st_dev):\(st.st_ino)"
                guard seenInodes.insert(inodeKey).inserted else { continue }
                count += 1
            }
        }
        return count
    }

    static func inspect() -> [RelatedRevokeStore] {
        var items: [RelatedRevokeStore] = []
        var seenPaths = Set<String>()
        var seenInodes = Set<String>()

        func append(_ item: Description) {
            guard !seenPaths.contains(item.path) else { return }
            var st = stat()
            guard lstat(item.path, &st) == 0 else { return }
            let inodeKey = "\(st.st_dev):\(st.st_ino)"
            guard seenInodes.insert(inodeKey).inserted else { return }
            let existing = describe(item)
            guard existing.exists else { return }
            seenPaths.insert(item.path)
            items.append(existing)
        }

        for dir in mobileIdentityDirectories {
            for file in mobileIdentityFiles {
                let path = (dir as NSString).appendingPathComponent(file.name)
                let scope = dir.replacingOccurrences(of: "/private/var/", with: "")
                append(Description(id: "\(file.name)-\(scope)", label: file.label,
                                   path: path, note: file.note))
            }
        }
        for trust in trustdFiles {
            append(Description(id: trust.path, label: trust.label,
                               path: trust.path, note: trust.note))
        }
        if let names = try? FileManager.default.contentsOfDirectory(atPath: trustdPrivateRoot) {
            for name in names.sorted().prefix(128) where !name.hasPrefix(".") {
                let dir = (trustdPrivateRoot as NSString).appendingPathComponent(name)
                var st = stat()
                guard lstat(dir, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
                for file in trustdUserFiles {
                    let path = (dir as NSString).appendingPathComponent(file.name)
                    append(Description(id: path, label: "\(file.label) \(name)",
                                       path: path, note: file.note))
                }
            }
        }
        return items
    }

    static func summaryLines() -> [String] {
        var lines: [String] = []
        let legacy = legacyProfileCount()
        if legacy > 0 {
            lines.append("\(legacy) legacy profile file(s) in ProvisioningProfiles (imported into mis.db at next start)")
        }
        for store in inspect() {
            lines.append("\(store.label): \(store.stateText)" + (store.writable ? " — editable" : " — read-only/opaque"))
        }
        if lines.isEmpty { lines.append("No related legacy or trustd revocation stores found or accessible.") }
        return lines
    }
}
