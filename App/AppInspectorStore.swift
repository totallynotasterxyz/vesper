import Darwin
import Foundation
import SwiftUI
import UIKit

/// Pure-Swift inspector for sideloaded `.app` bundles, `embedded.mobileprovision`
/// profiles, entitlements, container sizes, and per-app xattr / cache actions.
struct ProvisioningSummary: Hashable, Sendable {
    let appIDName: String
    let teamName: String
    let teamID: String
    let profileUUID: String
    let creationDate: Date?
    let expirationDate: Date?
    let provisionedDeviceCount: Int
    let entitlements: [String: String]

    var timeRemaining: TimeInterval? {
        expirationDate?.timeIntervalSinceNow
    }

    var isExpired: Bool {
        guard let remaining = timeRemaining else { return false }
        return remaining <= 0
    }

    var expiringSoon: Bool {
        guard let remaining = timeRemaining else { return false }
        return remaining > 0 && remaining < 48 * 3600
    }

    var expiryBadgeText: String {
        guard let remaining = timeRemaining else { return "Unknown" }
        if remaining <= 0 { return "Expired" }
        let hours = Int(remaining / 3600)
        if hours < 48 { return "\(max(hours, 1))h left" }
        return "\(hours / 24)d left"
    }
}

struct InspectedApp: Identifiable, Hashable, Sendable {
    let id: String // bundlePath
    let name: String
    let bundleID: String
    let version: String
    let bundleBytes: Int64
    let dataContainerPath: String?
    let dataBytes: Int64
    let cachePath: String?
    let cacheBytes: Int64
    let hasValidationXattr: Bool
    let markedPluginCount: Int
    let xattrError: String?
    let profile: ProvisioningSummary?
    let profileError: String?

    var hasAnyValidationMarker: Bool {
        hasValidationXattr || markedPluginCount > 0 || xattrError != nil
    }
}

enum AppInspectorOps {
    private static let xmlStart = Data("<?xml".utf8)
    private static let plistEnd = Data("</plist>".utf8)

    static func parseMobileProvision(at path: String) -> (summary: ProvisioningSummary?, error: String?) {
        guard let data = FileTools.readData(path), !data.isEmpty else {
            return (nil, "Could not read embedded.mobileprovision")
        }
        guard let startRange = data.range(of: xmlStart),
              let endRange = data.range(of: plistEnd, in: startRange.lowerBound..<data.endIndex) else {
            return (nil, "Provisioning plist payload not found")
        }
        let xmlSlice = data[startRange.lowerBound..<endRange.upperBound]
        guard let raw = try? PropertyListSerialization.propertyList(from: xmlSlice, options: [], format: nil) as? [String: Any] else {
            return (nil, "Could not parse provisioning plist")
        }
        let appIDName = (raw["AppIDName"] as? String) ?? (raw["Name"] as? String) ?? "Unknown"
        let teamName = (raw["TeamName"] as? String) ?? "Unknown"
        let teamIDs = raw["TeamIdentifier"] as? [String] ?? []
        let teamID = teamIDs.first ?? "—"
        let uuid = (raw["UUID"] as? String) ?? "—"
        let created = raw["CreationDate"] as? Date
        let expires = raw["ExpirationDate"] as? Date
        let devices = (raw["ProvisionedDevices"] as? [String])?.count ?? 0
        var entMap: [String: String] = [:]
        if let ents = raw["Entitlements"] as? [String: Any] {
            for (k, v) in ents {
                entMap[k] = describeValue(v)
            }
        }
        return (
            ProvisioningSummary(
                appIDName: appIDName,
                teamName: teamName,
                teamID: teamID,
                profileUUID: uuid,
                creationDate: created,
                expirationDate: expires,
                provisionedDeviceCount: devices,
                entitlements: entMap
            ),
            nil
        )
    }

    private static func describeValue(_ value: Any) -> String {
        if let flag = value as? Bool { return flag ? "true" : "false" }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return num.boolValue ? "true" : "false" }
            return num.stringValue
        }
        if let str = value as? String { return str }
        if let arr = value as? [Any] {
            let preview = arr.prefix(4).map { describeValue($0) }.joined(separator: ", ")
            return arr.count > 4 ? "[\(preview), +\(arr.count - 4)]" : "[\(preview)]"
        }
        if let dict = value as? [String: Any] {
            return "{\(dict.count) key(s)}"
        }
        return String(describing: value)
    }

    private static func dataContainersByBundleID() -> [String: String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: CacheCleanerOps.containerRoot) else {
            return [:]
        }
        var map: [String: String] = [:]
        for entry in entries {
            let raw = (CacheCleanerOps.containerRoot as NSString).appendingPathComponent(entry)
            guard let base = CacheCleanerOps.validContainerPath(raw),
                  let bid = CacheCleanerOps.metadataIdentifier(in: base), !bid.isEmpty else { continue }
            map[bid] = base
        }
        return map
    }

    static func scan() -> [InspectedApp] {
        guard vesper_has_sandbox_access() else { return [] }
        let fm = FileManager.default
        let dataMap = dataContainersByBundleID()
        var results: [InspectedApp] = []
        var seen = Set<String>()

        for root in AppLimitOps.roots {
            guard let uuids = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for uuid in uuids {
                let dir = root + "/" + uuid
                guard FileTools.isDirectory(dir),
                      let apps = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                for app in apps where app.hasSuffix(".app") {
                    let bundlePath = dir + "/" + app
                    let provPath = bundlePath + "/embedded.mobileprovision"
                    guard fm.fileExists(atPath: provPath),
                          seen.insert(bundlePath).inserted else { continue }

                    let info: [String: Any]?
                    if let data = FileTools.readData(bundlePath + "/Info.plist"),
                       let parsed = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
                        info = parsed
                    } else {
                        info = nil
                    }
                    let display = (info?["CFBundleDisplayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let bundleName = (info?["CFBundleName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let name = (display?.isEmpty == false ? display : nil)
                        ?? (bundleName?.isEmpty == false ? bundleName : nil)
                        ?? app
                    let bundleID = (info?["CFBundleIdentifier"] as? String) ?? "unknown"
                    let shortVer = (info?["CFBundleShortVersionString"] as? String) ?? "?"
                    let buildVer = (info?["CFBundleVersion"] as? String) ?? "?"
                    let version = shortVer == buildVer ? shortVer : "\(shortVer) (\(buildVer))"

                    errno = 0
                    let xattrSize = getxattr(bundlePath, AppLimitOps.key, nil, 0, 0, 0)
                    let hasXattr = xattrSize >= 0
                    let xattrError: String? = (xattrSize < 0 && errno != ENOATTR)
                        ? String(cString: strerror(errno)) : nil
                    let markedPlugins = AppLimitOps.nestedExtensionPaths(in: bundlePath).filter { plugin in
                        errno = 0
                        let s = getxattr(plugin, AppLimitOps.key, nil, 0, 0, 0)
                        return s >= 0 || errno != ENOATTR
                    }.count

                    let parsedProv = parseMobileProvision(at: provPath)
                    let bundleBytes = CacheCleanerOps.directorySize(bundlePath, limit: 8_000, seconds: 1.5).bytes

                    let dataDir = dataMap[bundleID]
                    var dataBytes: Int64 = 0
                    var cachePath: String? = nil
                    var cacheBytes: Int64 = 0
                    if let dataDir {
                        dataBytes = CacheCleanerOps.directorySize(dataDir, limit: 8_000, seconds: 1.5).bytes
                        let candidateCache = (dataDir as NSString).appendingPathComponent("Library/Caches")
                        var st = stat()
                        if lstat(candidateCache, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
                            cachePath = candidateCache
                            cacheBytes = CacheCleanerOps.directorySize(candidateCache, limit: 8_000, seconds: 1.5).bytes
                        }
                    }

                    results.append(InspectedApp(
                        id: bundlePath,
                        name: name,
                        bundleID: bundleID,
                        version: version,
                        bundleBytes: bundleBytes,
                        dataContainerPath: dataDir,
                        dataBytes: dataBytes,
                        cachePath: cachePath,
                        cacheBytes: cacheBytes,
                        hasValidationXattr: hasXattr,
                        markedPluginCount: markedPlugins,
                        xattrError: xattrError,
                        profile: parsedProv.summary,
                        profileError: parsedProv.error
                    ))
                }
            }
        }

        // Sort soonest-expiring first, then alphabetically.
        return results.sorted { a, b in
            let aExp = a.profile?.expirationDate ?? .distantFuture
            let bExp = b.profile?.expirationDate ?? .distantFuture
            if aExp != bExp { return aExp < bExp }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    static func reportText(for app: InspectedApp) -> String {
        var lines: [String] = []
        lines.append("App: \(app.name) \(app.version)")
        lines.append("Bundle ID: \(app.bundleID)")
        lines.append("Bundle path: \(app.id)")
        lines.append("Bundle size: \(ByteCountFormatter.string(fromByteCount: app.bundleBytes, countStyle: .file))")
        if let dataDir = app.dataContainerPath {
            lines.append("Data path: \(dataDir)")
            lines.append("Data size: \(ByteCountFormatter.string(fromByteCount: app.dataBytes, countStyle: .file))")
            lines.append("Cache size: \(ByteCountFormatter.string(fromByteCount: app.cacheBytes, countStyle: .file))")
        }
        lines.append("3-App Validation Xattr: \(app.hasValidationXattr ? "Present" : "Absent")")
        if let p = app.profile {
            lines.append("")
            lines.append("[Provisioning Profile]")
            lines.append("App ID Name: \(p.appIDName)")
            lines.append("Team: \(p.teamName) (\(p.teamID))")
            lines.append("UUID: \(p.profileUUID)")
            if let created = p.creationDate { lines.append("Created: \(created.formatted())") }
            if let exp = p.expirationDate { lines.append("Expires: \(exp.formatted()) (\(p.expiryBadgeText))") }
            lines.append("Provisioned devices: \(p.provisionedDeviceCount)")
            lines.append("")
            lines.append("[Entitlements (\(p.entitlements.count))]")
            for key in p.entitlements.keys.sorted() {
                lines.append("\(key) = \(p.entitlements[key] ?? "")")
            }
        }
        return lines.joined(separator: "\n")
    }
}

@MainActor
final class AppInspectorStore: ObservableObject {
    @Published private(set) var apps: [InspectedApp] = []
    @Published private(set) var scanned = false
    @Published private(set) var isScanning = false
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false
    private var scanGeneration = 0

    var expiringCount: Int {
        apps.filter { $0.profile?.isExpired == true || $0.profile?.expiringSoon == true }.count
    }

    func refresh() {
        guard !isBusy else { return }
        scanGeneration += 1
        let gen = scanGeneration
        isScanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let found = AppInspectorOps.scan()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isBusy, self.scanGeneration == gen else { return }
                self.apps = found
                self.scanned = true
                self.isScanning = false
            }
        }
    }

    func clearValidationXattr(for app: InspectedApp) {
        guard !isBusy else { return }
        scanGeneration += 1
        isBusy = true
        banner = nil
        let bundlePath = app.id
        let appName = app.name
        DispatchQueue.global(qos: .userInitiated).async {
            let err = AppLimitOps.removeValidationXattr(at: bundlePath)
            let updated = AppInspectorOps.scan()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.apps = updated
                self.scanned = true
                if let err {
                    self.banner = "Could not clear marker on \(appName): \(err)"
                    self.bannerIsError = true
                } else {
                    self.banner = "Cleared free-profile validation marker on \(appName)."
                    self.bannerIsError = false
                }
                UINotificationFeedbackGenerator().notificationOccurred(err == nil ? .success : .error)
            }
        }
    }

    func clearCache(for app: InspectedApp) {
        guard !isBusy, let cachePath = app.cachePath else { return }
        scanGeneration += 1
        isBusy = true
        banner = nil
        let item = CacheCleanerOps.Item(
            id: cachePath,
            title: app.bundleID,
            path: cachePath,
            isDirectory: true,
            bytes: app.cacheBytes,
            kind: .cache,
            active: false,
            incomplete: false
        )
        let appName = app.name
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = CacheCleanerOps.clear(item)
            let updated = AppInspectorOps.scan()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.apps = updated
                self.scanned = true
                switch outcome {
                case .cleared:
                    self.banner = "Cleared cache for \(appName)."
                    self.bannerIsError = false
                case .nothing, .missing:
                    self.banner = "Cache for \(appName) was already empty."
                    self.bannerIsError = false
                case .failed(let err):
                    self.banner = "Could not clear cache for \(appName): \(err)"
                    self.bannerIsError = true
                }
                UINotificationFeedbackGenerator().notificationOccurred(self.bannerIsError ? .error : .success)
            }
        }
    }
}

struct AppInspectorView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var store: AppInspectorStore
    @State private var query = ""

    private var filtered: [InspectedApp] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.apps }
        return store.apps.filter {
            $0.name.lowercased().contains(q)
                || $0.bundleID.lowercased().contains(q)
                || ($0.profile?.teamName.lowercased().contains(q) ?? false)
        }
    }

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Apps & Profiles")
                        .font(.system(size: 28, weight: .semibold, design: .default))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "Inspects sideloaded app bundles, embedded provisioning profiles, expiry countdowns, entitlements, and container sizes. Supports per-app validation xattr removal and cache clearing.")

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first. Installed app bundles are hidden from the sandbox until then.")
                    }

                    ModBanner(message: store.banner, isError: store.bannerIsError)

                    VStack(spacing: 9) {
                        KeyRow(label: "APPS", value: !access.isReady ? "Locked" : (store.isScanning ? "Scanning…" : "\(store.apps.count) sideloaded"))
                        KeyRow(label: "EXPIRING", value: !access.isReady ? "Locked" : "\(store.expiringCount) within 48h or expired",
                               tint: store.expiringCount > 0 ? VColor.danger : VColor.signal)
                    }
                    .panel(padding: 14)

                    if access.isReady && store.apps.count > 3 {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 13))
                                .foregroundStyle(VColor.muted)
                            TextField("Filter by name, bundle ID or team", text: $query)
                                .font(.system(size: 14))
                                .foregroundStyle(VColor.text)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            if !query.isEmpty {
                                Button { query = "" } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(VColor.muted)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(VColor.inset))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
                    }

                    if access.isReady && store.scanned && filtered.isEmpty {
                        InsetNote(icon: "app.dashed", tint: VColor.info,
                                  text: query.isEmpty ? "No sideloaded app bundles with embedded.mobileprovision were found." : "No matching apps.")
                    }

                    ForEach(filtered) { app in
                        NavigationLink {
                            AppInspectorDetailView(appID: app.id)
                        } label: {
                            appRow(app)
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        store.refresh()
                    } label: {
                        SecondaryLabel(icon: "arrow.clockwise", title: store.isScanning ? "Scanning…" : "Rescan apps")
                    }
                    .buttonStyle(PressStyle())
                    .disabled(!access.isReady || store.isBusy || store.isScanning)
                    .opacity(!access.isReady || store.isBusy || store.isScanning ? 0.38 : 1)
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Apps & Profiles")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear { if access.isReady { store.refresh() } }
        .onChange(of: access.isReady) { _, ready in if ready { store.refresh() } }
    }

    private func appRow(_ app: InspectedApp) -> some View {
        let badgeText = app.profile?.expiryBadgeText ?? "No profile"
        let badgeTint: Color = {
            guard let p = app.profile else { return VColor.muted }
            if p.isExpired { return VColor.danger }
            if p.expiringSoon { return VColor.copper }
            return VColor.signal
        }()
        return HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(VColor.raised)
                Image(systemName: app.hasValidationXattr ? "app.badge.fill" : "app.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(app.hasValidationXattr ? VColor.copper : VColor.info)
            }
            .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name)
                    .font(.system(size: 14.5, weight: .semibold, design: .default))
                    .foregroundStyle(VColor.text)
                Text(app.bundleID)
                    .font(.vsMono(10))
                    .foregroundStyle(VColor.muted)
                    .lineLimit(1)
                if let team = app.profile?.teamName {
                    Text("\(team) · \(ByteCountFormatter.string(fromByteCount: app.bundleBytes + app.dataBytes, countStyle: .file))")
                        .font(.vsMono(9.5))
                        .foregroundStyle(VColor.muted.opacity(0.9))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Text(badgeText)
                .font(.vsMono(9.5, weight: .semibold))
                .foregroundStyle(badgeTint)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(Capsule().fill(badgeTint.opacity(0.13)))
                .overlay(Capsule().strokeBorder(badgeTint.opacity(0.35), lineWidth: 1))
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(VColor.muted.opacity(0.7))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(VColor.panel))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
        .contentShape(Rectangle())
    }
}

struct AppInspectorDetailView: View {
    let appID: String
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var store: AppInspectorStore
    @State private var showClearCacheConfirm = false

    private var app: InspectedApp? {
        store.apps.first { $0.id == appID }
    }

    var body: some View {
        ZStack {
            VBackground()
            if let app {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(app.name)
                            .font(.system(size: 26, weight: .semibold, design: .default))
                            .foregroundStyle(VColor.text)

                        ModBanner(message: store.banner, isError: store.bannerIsError)

                        VStack(spacing: 9) {
                            KeyRow(label: "BUNDLE ID", value: app.bundleID)
                            KeyRow(label: "VERSION", value: app.version)
                            KeyRow(label: "BUNDLE", value: ByteCountFormatter.string(fromByteCount: app.bundleBytes, countStyle: .file))
                            KeyRow(label: "DATA", value: app.dataContainerPath != nil
                                   ? ByteCountFormatter.string(fromByteCount: app.dataBytes, countStyle: .file) : "Not found")
                            KeyRow(label: "CACHES", value: app.cachePath != nil
                                   ? ByteCountFormatter.string(fromByteCount: app.cacheBytes, countStyle: .file) : "Absent")
                            KeyRow(label: "3-APP XATTR", value: app.xattrError ?? (app.hasValidationXattr || app.markedPluginCount > 0
                                   ? "Present\(app.markedPluginCount > 0 ? " (+\(app.markedPluginCount) extension(s))" : " (counts toward limit)")"
                                   : "Absent (clean)"),
                                   tint: app.xattrError != nil ? VColor.danger : (app.hasAnyValidationMarker ? VColor.copper : VColor.signal))
                        }
                        .panel(padding: 14)

                        if let profile = app.profile {
                            VStack(alignment: .leading, spacing: 9) {
                                Text("PROVISIONING PROFILE")
                                    .font(.vsMono(10, weight: .semibold))
                                    .tracking(1.6)
                                    .foregroundStyle(VColor.muted)
                                KeyRow(label: "TEAM", value: "\(profile.teamName) (\(profile.teamID))")
                                KeyRow(label: "APP ID", value: profile.appIDName)
                                KeyRow(label: "EXPIRES", value: (profile.expirationDate?.formatted(date: .abbreviated, time: .shortened) ?? "Unknown") + " · \(profile.expiryBadgeText)",
                                       tint: profile.isExpired ? VColor.danger : (profile.expiringSoon ? VColor.copper : VColor.signal))
                                if let created = profile.creationDate {
                                    KeyRow(label: "CREATED", value: created.formatted(date: .abbreviated, time: .shortened))
                                }
                                KeyRow(label: "DEVICES", value: "\(profile.provisionedDeviceCount) UDID(s)")
                                KeyRow(label: "UUID", value: profile.profileUUID)
                            }
                            .panel(padding: 14)

                            if !profile.entitlements.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("ENTITLEMENTS (\(profile.entitlements.count))")
                                        .font(.vsMono(10, weight: .semibold))
                                        .tracking(1.6)
                                        .foregroundStyle(VColor.muted)
                                    ForEach(profile.entitlements.keys.sorted(), id: \.self) { key in
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(key)
                                                .font(.vsMono(10.5, weight: .semibold))
                                                .foregroundStyle(VColor.text)
                                            Text(profile.entitlements[key] ?? "")
                                                .font(.vsMono(10))
                                                .foregroundStyle(VColor.copper)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                        .padding(.vertical, 2)
                                    }
                                }
                                .panel(padding: 14)
                            }
                        } else if let err = app.profileError {
                            InsetNote(icon: "exclamationmark.triangle.fill", tint: VColor.copper, text: err)
                        }

                        if app.hasAnyValidationMarker {
                            ActionButton(title: store.isBusy ? "Working…" : "Remove 3-app validation marker",
                                         icon: "wand.and.stars",
                                         tint: VColor.copper,
                                         enabled: access.isReady && !store.isBusy) {
                                store.clearValidationXattr(for: app)
                            }
                        }

                        HStack(spacing: 10) {
                            if app.cachePath != nil && app.cacheBytes > 0 {
                                Button {
                                    showClearCacheConfirm = true
                                } label: {
                                    SecondaryLabel(icon: "trash", title: "Clear cache")
                                }
                                .buttonStyle(PressStyle())
                                .disabled(!access.isReady || store.isBusy)
                                .opacity(!access.isReady || store.isBusy ? 0.38 : 1)
                            }

                            ShareLink(item: AppInspectorOps.reportText(for: app)) {
                                SecondaryLabel(icon: "square.and.arrow.up", title: "Share report")
                            }
                            .buttonStyle(PressStyle())
                        }

                        Text(app.id)
                            .font(.vsMono(9.5))
                            .foregroundStyle(VColor.muted.opacity(0.85))
                            .textSelection(.enabled)
                    }
                    .padding(.horizontal, VMetric.gutter)
                    .padding(.top, 8)
                    .padding(.bottom, 36)
                }
                .scrollIndicators(.hidden)
                .alert("Clear app cache?", isPresented: $showClearCacheConfirm) {
                    Button("Cancel", role: .cancel) {}
                    Button("Clear", role: .destructive) { store.clearCache(for: app) }
                } message: {
                    Text("Deletes the contents of \(app.name)'s Library/Caches folder (\(ByteCountFormatter.string(fromByteCount: app.cacheBytes, countStyle: .file))).")
                }
            } else {
                Text("App not found.")
                    .foregroundStyle(VColor.muted)
            }
        }
        .navigationTitle(app?.name ?? "App Detail")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
    }
}
