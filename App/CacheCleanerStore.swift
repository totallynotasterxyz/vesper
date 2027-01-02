import Foundation
import SwiftUI
import Darwin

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
        let active: Bool
        let incomplete: Bool

        enum Kind: String, Sendable {
            case cache
            case crashLog
        }

        var canSelect: Bool { !active && !incomplete }
    }

    struct SizeInfo {
        var bytes: Int64
        var files: Int
        var complete: Bool
    }

    enum ClearOutcome {
        case cleared
        case nothing
        case missing
        case failed(String)
    }

    static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// Validate that `path` is a real, non-symlinked container directory whose
    /// resolved location stays under the app data container root and is named
    /// as a UUID.
    static func validContainerPath(_ path: String) -> String? {
        let raw = URL(fileURLWithPath: path).standardizedFileURL.path
        let prefix = containerRoot + "/"
        guard raw.hasPrefix(prefix) else { return nil }
        let name = String(raw.dropFirst(prefix.count))
        guard !name.contains("/"), UUID(uuidString: name) != nil else { return nil }
        let canon = canonical(raw)
        guard canon.hasPrefix(prefix) else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: raw),
              (attrs[.type] as? String) == FileAttributeType.typeDirectory.rawValue else { return nil }
        return canon
    }

    static func directorySize(_ path: String, limit: Int = 20_000,
                              seconds: TimeInterval = 8.0) -> SizeInfo {
        let fm = FileManager.default
        var st = stat()
        guard lstat(path, &st) == 0 else { return SizeInfo(bytes: 0, files: 0, complete: true) }
        let mode = st.st_mode & 0o170000
        if mode != 0o040000 {
            return SizeInfo(bytes: Int64(st.st_size), files: 1, complete: true)
        }
        let deadline = Date().addingTimeInterval(seconds)
        var total: Int64 = 0
        var files = 0
        var visited = 0
        var complete = true
        guard let enumerator = fm.enumerator(atPath: path) else {
            return SizeInfo(bytes: 0, files: 0, complete: false)
        }
        while let rel = enumerator.nextObject() as? String {
            visited += 1
            if visited > limit || Date() > deadline {
                complete = false
                break
            }
            let full = (path as NSString).appendingPathComponent(rel)
            var cst = stat()
            guard lstat(full, &cst) == 0 else { continue }
            let kind = cst.st_mode & S_IFMT
            if kind == S_IFLNK {
                enumerator.skipDescendants()
                continue
            } else if kind == S_IFREG {
                total += Int64(cst.st_size)
                files += 1
            }
        }
        return SizeInfo(bytes: total, files: files, complete: complete)
    }

    static func metadataIdentifier(in container: String) -> String? {
        let meta = (container as NSString).appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: meta)),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else { return nil }
        return plist["MCMMetadataIdentifier"] as? String
    }

    /// Names of currently running processes (p_comm, truncated to MAXCOMLEN).
    /// Returns nil when the process list cannot be read.
    static func runningProcessNames() -> Set<String>? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var procs: [kinfo_proc] = []
        var actual = -1
        for _ in 0..<4 {
            var size = 0
            guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            let padded = size + max(size / 4, MemoryLayout<kinfo_proc>.stride * 16)
            let count = padded / MemoryLayout<kinfo_proc>.stride
            guard count > 0 else { return [] }
            procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
            var outSize = count * MemoryLayout<kinfo_proc>.stride
            errno = 0
            if sysctl(&mib, 4, &procs, &outSize, nil, 0) == 0 {
                actual = min(outSize / MemoryLayout<kinfo_proc>.stride, count)
                break
            }
            if errno != ENOMEM { return nil }
        }
        guard actual >= 0 else { return nil }
        var names = Set<String>()
        for i in 0..<actual {
            var cName = procs[i].kp_proc.p_comm
            let name = withUnsafePointer(to: &cName) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if !name.isEmpty { names.insert(name.lowercased()) }
        }
        return names
    }

    private static func isActive(identifier: String, running: Set<String>?) -> Bool {
        guard let running else { return true }
        let parts = identifier.lowercased().split(separator: ".")
        guard let last = parts.last, last.count >= 3 else { return false }
        let candidate = String(last)
        let prefix = String(candidate.prefix(Int(MAXCOMLEN)))
        if running.contains(prefix) || running.contains(candidate) { return true }
        guard prefix.count >= 6 else { return false }
        return running.contains(where: { $0.count >= 6 && (candidate.hasPrefix($0) || $0.hasPrefix(prefix)) })
    }

    static func appCaches() -> [Item] {
        let fm = FileManager.default
        guard let containers = try? fm.contentsOfDirectory(atPath: containerRoot) else { return [] }
        let running = runningProcessNames()
        var items: [Item] = []
        for container in containers {
            let raw = (containerRoot as NSString).appendingPathComponent(container)
            guard let base = validContainerPath(raw) else { continue }
            let identifier = metadataIdentifier(in: base) ?? container
            if identifier.hasPrefix("com.apple.") { continue }
            let cache = (base as NSString).appendingPathComponent("Library/Caches")
            var st = stat()
            guard lstat(cache, &st) == 0, (st.st_mode & 0o170000) == 0o040000 else { continue }
            let size = directorySize(cache)
            if size.bytes == 0 && size.files == 0 && size.complete { continue }
            let active = isActive(identifier: identifier, running: running)
            items.append(Item(id: cache, title: identifier, path: cache,
                              isDirectory: true, bytes: size.bytes, kind: .cache,
                              active: active, incomplete: !size.complete))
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
                var st = stat()
                guard lstat(full, &st) == 0, (st.st_mode & 0o170000) == 0o100000 else { continue }
                guard entry.lowercased().hasSuffix(".ips") || entry.lowercased().hasSuffix(".crash") else { continue }
                let size = directorySize(full)
                items.append(Item(id: full, title: entry, path: full,
                                  isDirectory: false, bytes: size.bytes, kind: .crashLog,
                                  active: false, incomplete: false))
            }
        }
        return items.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    static func scan() -> (cache: [Item], logs: [Item], error: String?) {
        guard vesper_has_sandbox_access() else {
            return ([], [], "Prepare access first; the scan did not run.")
        }
        return (appCaches(), crashLogs(), nil)
    }

    /// Collect a path and everything below it in post-order (children first)
    /// without following symlinks. Unreadable directories are reported.
    private static func removals(under path: String, includeSelf: Bool) -> (paths: [String], error: String?) {
        var out: [String] = []
        var firstError: String?
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return ([], errno == ENOENT ? nil : "\((path as NSString).lastPathComponent): \(String(cString: strerror(errno)))")
        }
        let mode = st.st_mode & S_IFMT
        if mode == S_IFDIR {
            let children: [String]
            do {
                children = try FileManager.default.contentsOfDirectory(atPath: path)
            } catch {
                _ = FileTools.makeReadable([path])
                do {
                    children = try FileManager.default.contentsOfDirectory(atPath: path)
                } catch let second {
                    if firstError == nil {
                        firstError = "\((path as NSString).lastPathComponent): \(second.localizedDescription)"
                    }
                    if includeSelf { out.append(path) }
                    return (out, firstError)
                }
            }
            for child in children {
                let full = (path as NSString).appendingPathComponent(child)
                let nested = removals(under: full, includeSelf: true)
                out.append(contentsOf: nested.paths)
                if firstError == nil, let err = nested.error { firstError = err }
            }
            if includeSelf { out.append(path) }
            return (out, firstError)
        }
        return ([path], nil)
    }

    /// Remove the contents of a cache folder but keep the folder itself so the
    /// owning app does not see a missing directory. Crash-log files are deleted
    /// directly. Symlinks inside a cache are unlinked, never followed.
    static func clear(_ item: Item) -> ClearOutcome {
        var st = stat()
        if lstat(item.path, &st) != 0 {
            return errno == ENOENT ? .missing : .failed(String(cString: strerror(errno)))
        }
        if !item.isDirectory {
            if let error = FileTools.removeItem(atPath: item.path) { return .failed(error) }
            return lstat(item.path, &st) == 0 ? .failed("file still exists after delete") : .cleared
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            return .failed("cache path is no longer a directory")
        }
        let children: [String]
        do {
            children = try FileManager.default.contentsOfDirectory(atPath: item.path)
        } catch {
            return .failed("could not list cache directory: \(error.localizedDescription)")
        }
        if children.isEmpty { return .nothing }
        var firstError: String?
        for child in children {
            let full = (item.path as NSString).appendingPathComponent(child)
            let plan = removals(under: full, includeSelf: true)
            if firstError == nil, let err = plan.error { firstError = err }
            for path in plan.paths {
                if let err = FileTools.removeItem(atPath: path), firstError == nil {
                    firstError = "\((path as NSString).lastPathComponent): \(err)"
                }
            }
        }
        if let firstError { return .failed(firstError) }
        do {
            let after = try FileManager.default.contentsOfDirectory(atPath: item.path)
            return after.isEmpty ? .cleared : .failed("some cache entries could not be removed")
        } catch {
            return .failed("could not verify cache directory after clear: \(error.localizedDescription)")
        }
    }
}

@MainActor
final class CacheCleanerStore: ObservableObject {
    @Published private(set) var caches: [CacheCleanerOps.Item] = []
    @Published private(set) var crashLogs: [CacheCleanerOps.Item] = []
    @Published var selected: Set<String> = []
    @Published private(set) var scanned = false
    @Published private(set) var isScanning = false
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false
    @Published private(set) var scanError: String?
    private var scanGeneration = 0

    var totalBytes: Int64 {
        (caches + crashLogs).reduce(0) { $0 + $1.bytes }
    }

    var selectedBytes: Int64 {
        (caches + crashLogs).filter { selected.contains($0.id) }.reduce(0) { $0 + $1.bytes }
    }

    var selectableCaches: [CacheCleanerOps.Item] { caches.filter(\.canSelect) }
    var selectableLogs: [CacheCleanerOps.Item] { crashLogs.filter(\.canSelect) }

    var allCacheSelected: Bool {
        let ids = Set(selectableCaches.map(\.id))
        return !ids.isEmpty && ids.isSubset(of: selected)
    }

    var allLogsSelected: Bool {
        let ids = Set(selectableLogs.map(\.id))
        return !ids.isEmpty && ids.isSubset(of: selected)
    }

    func refresh() {
        guard !isBusy else { return }
        scanGeneration += 1
        let generation = scanGeneration
        isScanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let result = CacheCleanerOps.scan()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isBusy, self.scanGeneration == generation else { return }
                self.isScanning = false
                if result.error != nil && result.cache.isEmpty && result.logs.isEmpty {
                    self.caches = []
                    self.crashLogs = []
                    self.selected.removeAll()
                    self.scanned = false
                    self.scanError = result.error
                    return
                }
                self.caches = result.cache
                self.crashLogs = result.logs
                self.scanError = result.error
                let selectable = Set((result.cache + result.logs).filter(\.canSelect).map(\.id))
                self.selected.formIntersection(selectable)
                self.scanned = true
            }
        }
    }

    func toggle(_ id: String) {
        guard let item = (caches + crashLogs).first(where: { $0.id == id }), item.canSelect else { return }
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    func selectAllCache() {
        let ids = Set(selectableCaches.map(\.id))
        if ids.isSubset(of: selected) && !ids.isEmpty {
            selected.subtract(ids)
        } else {
            selected.formUnion(ids)
        }
    }

    func selectAllLogs() {
        let ids = Set(selectableLogs.map(\.id))
        if ids.isSubset(of: selected) && !ids.isEmpty {
            selected.subtract(ids)
        } else {
            selected.formUnion(ids)
        }
    }

    func cleanSelected() {
        guard !isBusy, !selected.isEmpty else { return }
        let items = (caches + crashLogs).filter { selected.contains($0.id) && $0.canSelect }
        guard !items.isEmpty else { return }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            var cleared = 0
            var skipped = 0
            var failures: [String] = []
            for item in items {
                switch CacheCleanerOps.clear(item) {
                case .cleared: cleared += 1
                case .nothing, .missing: skipped += 1
                case .failed(let error): failures.append("\(item.title): \(error)")
                }
            }
            let result = CacheCleanerOps.scan()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scanGeneration += 1
                self.isBusy = false
                self.selected.removeAll()
                self.caches = result.cache
                self.crashLogs = result.logs
                self.scanError = result.error
                self.scanned = true
                let skippedNote = skipped > 0 ? ", \(skipped) already empty/gone" : ""
                if failures.isEmpty {
                    self.banner = "Cleared \(cleared) item(s)\(skippedNote)."
                    self.bannerIsError = false
                } else {
                    self.banner = "Cleared \(cleared)\(skippedNote), failed \(failures.count): \(failures.prefix(2).joined(separator: "; "))"
                    self.bannerIsError = true
                }
            }
        }
    }

    static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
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
                        .font(.system(size: 28, weight: .semibold, design: .rounded))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "Clears third-party app cache folders under /private/var/mobile/Containers/Data/Application and deletes .ips/.crash reports. Apple system apps are skipped. Nothing is selected by default; clearing a cache keeps the folder and removes only its contents.")

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first. App containers are hidden from the sandbox until Terminus opens it.")
                    }
                    ModBanner(message: store.banner, isError: store.bannerIsError)
                    if access.isReady, let scanError = store.scanError {
                        ModBanner(message: scanError, isError: true)
                    }

                    VStack(spacing: 9) {
                        KeyRow(label: "CACHES", value: !access.isReady ? "Locked" : (store.isScanning ? "Scanning…" : (store.scanned ? "\(store.caches.count) app(s) · \(CacheCleanerStore.sizeText(store.caches.reduce(0) { $0 + $1.bytes }))" : "Scanning…")))
                        KeyRow(label: "CRASH LOGS", value: !access.isReady ? "Locked" : (store.isScanning ? "Scanning…" : (store.scanned ? "\(store.crashLogs.count) file(s)" : "Scanning…")))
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
                            SecondaryLabel(icon: "arrow.clockwise", title: store.isScanning ? "Scanning…" : "Rescan")
                        }
                        .buttonStyle(PressStyle())
                        .disabled(!access.isReady || store.isBusy || store.isScanning)
                        .opacity(!access.isReady || store.isBusy || store.isScanning ? 0.38 : 1)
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
        .onAppear { store.refresh() }
        .onChange(of: access.isReady) { _, _ in store.refresh() }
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
                if !store.selectableCaches.isEmpty {
                    Button(store.allCacheSelected ? "Deselect all" : "Select all") {
                        store.selectAllCache()
                    }
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(VColor.copper)
                    .disabled(!access.isReady || store.isBusy)
                }
            }
            .padding(.horizontal, 4)
            if store.caches.isEmpty {
                if store.scanned && store.scanError == nil && access.isReady {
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
                if !store.selectableLogs.isEmpty {
                    Button(store.allLogsSelected ? "Deselect all" : "Select all") {
                        store.selectAllLogs()
                    }
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(VColor.copper)
                    .disabled(!access.isReady || store.isBusy)
                }
            }
            .padding(.horizontal, 4)
            if store.crashLogs.isEmpty {
                if store.scanned && store.scanError == nil && access.isReady {
                    InsetNote(icon: "checkmark.seal", tint: VColor.signal,
                              text: "No crash logs were found.")
                }
            } else {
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
        let subtitle: String
        if item.active {
            subtitle = "running app — close it to clear"
        } else if item.incomplete {
            subtitle = "scan incomplete — too large to size safely"
        } else {
            subtitle = item.kind == .cache ? "Library/Caches" : "crash report"
        }
        return Button {
            store.toggle(item.id)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? VColor.danger : VColor.muted)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(item.canSelect ? VColor.text : VColor.muted)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.vsMono(9))
                        .foregroundStyle(item.incomplete ? VColor.copper : VColor.muted)
                }
                Spacer(minLength: 0)
                Text(item.incomplete ? "≥ " + CacheCleanerStore.sizeText(item.bytes) : CacheCleanerStore.sizeText(item.bytes))
                    .font(.vsMono(10, weight: .semibold))
                    .foregroundStyle(item.canSelect ? VColor.copper : VColor.muted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!access.isReady || store.isBusy || !item.canSelect)
        .opacity(item.canSelect ? 1 : 0.55)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
