import Foundation
import SwiftUI

/// App cache and crash-log cleaner adapted from lara-f2's Cyanide Cache
/// Cleaner. Every target lives under /private/var and is removed with
/// FileManager / FileTools, so no kernel memory writes are involved.
enum CacheCleanerOps {
    static let containerRoot = "/private/var/mobile/Containers/Data/Application"
    static let crashRoots = [
        "/private/var/mobile/Library/Logs/CrashReporter",
        "/private/var/logs/CrashReporter",
        "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.osanalytics/Library/Logs/CrashReporter"
    ]

    struct Item: Identifiable, Hashable, Sendable {
        let id: String
        let title: String
        let path: String
        let isDirectory: Bool
        let bytes: Int64
        let kind: Kind

        enum Kind: String, Sendable {
            case cache
            case crashLog
        }
    }

    static func directorySize(_ path: String, limit: Int = 20_000) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        var total: Int64 = 0
        var count = 0
        if let enumerator = fm.enumerator(atPath: path) {
            for case let file as String in enumerator {
                count += 1
                if count > limit { break }
                let full = (path as NSString).appendingPathComponent(file)
                guard let attrs = try? fm.attributesOfItem(atPath: full),
                      (attrs[.type] as? String) == FileAttributeType.typeRegular.rawValue,
                      let size = attrs[.size] as? NSNumber else { continue }
                total += size.int64Value
            }
        }
        return total
    }

    static func metadataIdentifier(in container: String) -> String? {
        let meta = (container as NSString).appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: meta)),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else { return nil }
        return plist["MCMMetadataIdentifier"] as? String
    }

    static func appCaches() -> [Item] {
        let fm = FileManager.default
        guard let containers = try? fm.contentsOfDirectory(atPath: containerRoot) else { return [] }
        var items: [Item] = []
        for container in containers {
            let base = (containerRoot as NSString).appendingPathComponent(container)
            let identifier = metadataIdentifier(in: base) ?? container
            if identifier.hasPrefix("com.apple.") { continue }
            let cache = (base as NSString).appendingPathComponent("Library/Caches")
            guard fm.fileExists(atPath: cache) else { continue }
            let bytes = directorySize(cache)
            items.append(Item(id: cache, title: identifier, path: cache,
                              isDirectory: true, bytes: bytes, kind: .cache))
        }
        return items.sorted { $0.bytes > $1.bytes }
    }

    static func crashLogs() -> [Item] {
        let fm = FileManager.default
        var items: [Item] = []
        var seen = Set<String>()
        for root in crashRoots {
            guard let entries = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for entry in entries where entry != "." && entry != ".." && entry != ".DS_Store" {
                let full = (root as NSString).appendingPathComponent(entry)
                guard seen.insert(full).inserted else { continue }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
                if isDir.boolValue { continue }
                guard entry.lowercased().hasSuffix(".ips") || entry.lowercased().hasSuffix(".crash") else { continue }
                let bytes = directorySize(full)
                items.append(Item(id: full, title: entry, path: full,
                                  isDirectory: false, bytes: bytes, kind: .crashLog))
            }
        }
        return items.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    static func scan() -> (cache: [Item], logs: [Item]) {
        guard vesper_has_sandbox_access() else { return ([], []) }
        return (appCaches(), crashLogs())
    }

    /// Remove the contents of a cache folder but keep the folder itself so the
    /// owning app does not see a missing directory. Crash-log files are deleted
    /// directly.
    static func clear(_ item: Item) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: item.path) else { return nil }
        if !item.isDirectory {
            return FileTools.removeItem(atPath: item.path)
        }
        guard let children = try? fm.contentsOfDirectory(atPath: item.path), !children.isEmpty else {
            return nil
        }
        var fullPaths = children.map { (item.path as NSString).appendingPathComponent($0) }
        var all: [String] = []
        for child in fullPaths {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: child, isDirectory: &isDir), isDir.boolValue,
               let enumerator = fm.enumerator(atPath: child) {
                for case let nested as String in enumerator {
                    all.append((child as NSString).appendingPathComponent(nested))
                }
            }
        }
        fullPaths.append(contentsOf: all)
        fullPaths.sort { $0.count > $1.count }
        var firstError: String?
        for path in fullPaths {
            if let err = FileTools.removeItem(atPath: path), firstError == nil {
                firstError = "\((path as NSString).lastPathComponent): \(err)"
            }
        }
        return firstError
    }
}

@MainActor
final class CacheCleanerStore: ObservableObject {
    @Published private(set) var caches: [CacheCleanerOps.Item] = []
    @Published private(set) var crashLogs: [CacheCleanerOps.Item] = []
    @Published var selected: Set<String> = []
    @Published private(set) var scanned = false
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false

    var totalBytes: Int64 {
        (caches + crashLogs).reduce(0) { $0 + $1.bytes }
    }

    var selectedBytes: Int64 {
        (caches + crashLogs).filter { selected.contains($0.id) }.reduce(0) { $0 + $1.bytes }
    }

    func refresh() {
        guard !isBusy else { return }
        let canScan = vesper_has_sandbox_access()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = canScan ? CacheCleanerOps.scan() : ([], [])
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.caches = result.0
                self.crashLogs = result.1
                let live = Set((result.0 + result.1).map(\.id))
                self.selected.formIntersection(live)
                self.scanned = true
            }
        }
    }

    func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    func selectAllCache() {
        let ids = Set(caches.map(\.id))
        if ids.isSubset(of: selected) && !ids.isEmpty {
            selected.subtract(ids)
        } else {
            selected.formUnion(ids)
        }
    }

    func selectAllLogs() {
        let ids = Set(crashLogs.map(\.id))
        if ids.isSubset(of: selected) && !ids.isEmpty {
            selected.subtract(ids)
        } else {
            selected.formUnion(ids)
        }
    }

    func cleanSelected() {
        guard !isBusy, !selected.isEmpty else { return }
        let items = (caches + crashLogs).filter { selected.contains($0.id) }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            var cleared = 0
            var failures: [String] = []
            for item in items {
                if let error = CacheCleanerOps.clear(item) {
                    failures.append("\(item.title): \(error)")
                } else {
                    cleared += 1
                }
            }
            let result = CacheCleanerOps.scan()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.selected.removeAll()
                self.caches = result.0
                self.crashLogs = result.1
                self.scanned = true
                if failures.isEmpty {
                    self.banner = "Cleared \(cleared) item(s)."
                    self.bannerIsError = false
                } else {
                    self.banner = "Cleared \(cleared), failed \(failures.count): \(failures.prefix(2).joined(separator: "; "))"
                    self.bannerIsError = true
                }
            }
        }
    }

    static func sizeText(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

struct CacheCleanerView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var store: CacheCleanerStore
    @State private var showConfirm = false

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Cache Cleaner")
                        .font(.system(size: 28, weight: .semibold, design: .serif))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "Clears third-party app cache folders under /private/var/mobile/Containers/Data/Application and deletes .ips/.crash reports. Apple system apps are skipped. Nothing is selected by default; clearing a cache keeps the folder and removes only its contents.")

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first. App containers are hidden from the sandbox until Terminus opens it.")
                    }
                    ModBanner(message: store.banner, isError: store.bannerIsError)

                    VStack(spacing: 9) {
                        KeyRow(label: "CACHES", value: store.scanned ? "\(store.caches.count) app(s) · \(CacheCleanerStore.sizeText(store.caches.reduce(0) { $0 + $1.bytes }))" : "Scanning…")
                        KeyRow(label: "CRASH LOGS", value: store.scanned ? "\(store.crashLogs.count) file(s)" : "Scanning…")
                        KeyRow(label: "SELECTED", value: store.selected.isEmpty ? "None" : "\(store.selected.count) item(s) · \(CacheCleanerStore.sizeText(store.selectedBytes))",
                               tint: store.selected.isEmpty ? VColor.muted : VColor.danger)
                    }
                    .panel(padding: 14)

                    cacheSection
                    logSection

                    HStack(spacing: 10) {
                        Button {
                            store.refresh()
                        } label: {
                            SecondaryLabel(icon: "arrow.clockwise", title: "Rescan")
                        }
                        .buttonStyle(PressStyle())
                        .disabled(!access.isReady || store.isBusy)
                    }

                    ActionButton(title: store.isBusy ? "Clearing…" : "Clear selected (\(store.selected.count))",
                                 icon: "trash.fill",
                                 tint: VColor.danger,
                                 enabled: access.isReady && store.scanned && !store.isBusy && !store.selected.isEmpty) {
                        showConfirm = true
                    }

                    Text("/private/var/mobile/Containers/Data/Application/*/Library/Caches")
                        .font(.vsMono(9.5))
                        .foregroundStyle(VColor.muted.opacity(0.75))
                        .lineLimit(2)
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Cache Cleaner")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear { if access.isReady { store.refresh() } }
        .onChange(of: access.isReady) { _, ready in if ready { store.refresh() } }
        .alert("Clear selected items?", isPresented: $showConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Clear \(store.selected.count)", role: .destructive) { store.cleanSelected() }
        } message: {
            Text("Removes the contents of \(store.selected.count) selected cache folder(s) and/or crash log(s), freeing about \(CacheCleanerStore.sizeText(store.selectedBytes)). This cannot be undone.")
        }
    }

    @ViewBuilder
    private var cacheSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("APP CACHES")
                    .font(.vsMono(10, weight: .semibold))
                    .tracking(1.6)
                    .foregroundStyle(VColor.muted)
                Spacer()
                if !store.caches.isEmpty {
                    Button(store.caches.allSatisfy { store.selected.contains($0.id) } ? "Clear all" : "Select all") {
                        store.selectAllCache()
                    }
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(VColor.copper)
                    .disabled(!access.isReady || store.isBusy)
                }
            }
            .padding(.horizontal, 4)
            if store.caches.isEmpty {
                if store.scanned {
                    InsetNote(icon: "checkmark.seal", tint: VColor.signal,
                              text: "No third-party app cache folders were found.")
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(store.caches.enumerated()), id: \.element.id) { index, item in
                        row(item)
                        if index < store.caches.count - 1 {
                            Rectangle().fill(VColor.stroke).frame(height: 1).padding(.leading, 42)
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(VColor.inset))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
            }
        }
    }

    @ViewBuilder
    private var logSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("CRASH LOGS")
                    .font(.vsMono(10, weight: .semibold))
                    .tracking(1.6)
                    .foregroundStyle(VColor.muted)
                Spacer()
                if !store.crashLogs.isEmpty {
                    Button(store.crashLogs.allSatisfy { store.selected.contains($0.id) } ? "Clear all" : "Select all") {
                        store.selectAllLogs()
                    }
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(VColor.copper)
                    .disabled(!access.isReady || store.isBusy)
                }
            }
            .padding(.horizontal, 4)
            if !store.crashLogs.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(store.crashLogs.enumerated()), id: \.element.id) { index, item in
                        row(item)
                        if index < store.crashLogs.count - 1 {
                            Rectangle().fill(VColor.stroke).frame(height: 1).padding(.leading, 42)
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(VColor.inset))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
            }
        }
    }

    private func row(_ item: CacheCleanerOps.Item) -> some View {
        let isSelected = store.selected.contains(item.id)
        return Button {
            store.toggle(item.id)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? VColor.danger : VColor.muted)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(VColor.text)
                        .lineLimit(1)
                    Text(item.kind == .cache ? "Library/Caches" : "crash report")
                        .font(.vsMono(9))
                        .foregroundStyle(VColor.muted)
                }
                Spacer(minLength: 0)
                Text(CacheCleanerStore.sizeText(item.bytes))
                    .font(.vsMono(10, weight: .semibold))
                    .foregroundStyle(VColor.copper)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!access.isReady || store.isBusy)
    }
}
