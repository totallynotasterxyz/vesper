import Foundation
import SwiftUI
import Darwin

/// VarClean residue scan and delete.
///
/// Rules are adapted from lara-f2's VarCleanRules.json (credits: m1337v) and
/// only match known jailbreak/tweak leftovers by exact name or anchored regex
/// under fixed base directories. Nothing is pre-selected and deletion always
/// asks for confirmation. Pure directory/stat/unlink work — MIE-safe.
enum VarCleanOps {
    static let rulesResource = "VarCleanRules"

    struct Entry: Identifiable, Hashable, Sendable {
        let path: String
        let name: String
        let isDirectory: Bool
        let isSymlink: Bool
        var id: String { path }
    }

    struct Group: Identifiable, Hashable, Sendable {
        let path: String
        let items: [Entry]
        var id: String { path }
    }

    struct Rule: Sendable {
        let basePath: String
        let names: [String]
        let patterns: [String]
    }

    static func loadRules() -> [Rule] {
        guard let url = Bundle.main.url(forResource: rulesResource, withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        var rules: [Rule] = []
        for base in raw.keys.sorted(by: { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }) {
            guard let body = raw[base] as? [String: Any],
                  let blacklist = body["blacklist"] as? [Any] else { continue }
            var names: [String] = []
            var patterns: [String] = []
            for entry in blacklist {
                if let name = entry as? String, !name.isEmpty {
                    names.append(name)
                } else if let dict = entry as? [String: Any],
                          let match = dict["match"] as? String,
                          match == "regexp",
                          let pattern = dict["name"] as? String {
                    patterns.append(pattern)
                }
            }
            rules.append(Rule(basePath: base, names: names, patterns: patterns))
        }
        return rules
    }

    static func probeExists(_ path: String) -> (exists: Bool, isDir: Bool, isSymlink: Bool) {
        var st = stat()
        if lstat(path, &st) == 0 {
            let mode = st.st_mode & 0o170000
            return (true, mode == 0o040000, mode == 0o120000)
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir) {
            return (true, isDir.boolValue, false)
        }
        return (false, false, false)
    }

    static func scan() -> [Group] {
        guard vesper_has_sandbox_access() else { return [] }
        let rules = loadRules()
        var grouped: [String: [Entry]] = [:]
        var seen = Set<String>()
        var dirCache: [String: [String]] = [:]

        func directoryEntries(_ path: String) -> [String] {
            if let cached = dirCache[path] { return cached }
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            dirCache[path] = entries
            return entries
        }

        for rule in rules {
            var candidates: [String] = []
            for name in rule.names {
                candidates.append((rule.basePath as NSString).appendingPathComponent(name))
            }
            if !rule.patterns.isEmpty {
                let entries = directoryEntries(rule.basePath)
                let regexes = rule.patterns.compactMap { try? NSRegularExpression(pattern: $0) }
                if !entries.isEmpty && !regexes.isEmpty {
                    for name in entries {
                        let range = NSRange(name.startIndex..., in: name)
                        if regexes.contains(where: { $0.firstMatch(in: name, range: range) != nil }) {
                            candidates.append((rule.basePath as NSString).appendingPathComponent(name))
                        }
                    }
                }
            }
            for path in candidates where seen.insert(path).inserted {
                let probe = probeExists(path)
                guard probe.exists else { continue }
                let groupPath = (path as NSString).deletingLastPathComponent.isEmpty
                    ? "/" : (path as NSString).deletingLastPathComponent
                let entry = Entry(path: path,
                                  name: (path as NSString).lastPathComponent,
                                  isDirectory: probe.isDir,
                                  isSymlink: probe.isSymlink)
                grouped[groupPath, default: []].append(entry)
            }
        }

        return grouped.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .map { key in
                let items = (grouped[key] ?? []).sorted {
                    $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
                return Group(path: key, items: items)
            }
    }

    /// Delete one path, recursing into directories from the deepest child up
    /// and routing each unlink through FileTools so root-owned/immutable
    /// leftovers get the same APFS ownership fallback as every other mod.
    static func delete(_ path: String) -> String? {
        let probe = probeExists(path)
        guard probe.exists else { return nil }
        if probe.isSymlink || !probe.isDir {
            return FileTools.removeItem(atPath: path)
        }
        var children: [String] = []
        if let enumerator = FileManager.default.enumerator(atPath: path) {
            for case let child as String in enumerator {
                children.append((path as NSString).appendingPathComponent(child))
            }
        } else {
            _ = FileTools.makeReadable([path])
            if let retry = FileManager.default.enumerator(atPath: path) {
                for case let child as String in retry {
                    children.append((path as NSString).appendingPathComponent(child))
                }
            }
        }
        children.sort { $0.count > $1.count }
        var firstError: String?
        for child in children {
            if let err = FileTools.removeItem(atPath: child), firstError == nil {
                firstError = "\(child): \(err)"
            }
        }
        if let err = FileTools.removeItem(atPath: path), firstError == nil {
            firstError = "\(path): \(err)"
        }
        return firstError
    }
}

@MainActor
final class VarCleanStore: ObservableObject {
    @Published private(set) var groups: [VarCleanOps.Group] = []
    @Published var selected: Set<String> = []
    @Published private(set) var scanned = false
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false

    var selectedCount: Int { selected.count }

    var totalMatches: Int {
        groups.reduce(0) { $0 + $1.items.count }
    }

    func refresh() {
        guard !isBusy else { return }
        let canScan = vesper_has_sandbox_access()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = canScan ? VarCleanOps.scan() : []
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.groups = result
                let live = Set(result.flatMap { $0.items.map(\.path) })
                self.selected.formIntersection(live)
                self.scanned = true
            }
        }
    }

    func toggle(_ path: String) {
        if selected.contains(path) { selected.remove(path) } else { selected.insert(path) }
    }

    func selectAll() {
        if selected.count == groups.reduce(0, { $0 + $1.items.count }) {
            selected.removeAll()
        } else {
            selected = Set(groups.flatMap { $0.items.map(\.path) })
        }
    }

    func cleanSelected() {
        guard !isBusy, !selected.isEmpty else { return }
        let paths = selected.sorted { $0.count > $1.count }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            var deleted = 0
            var failures: [String] = []
            for path in paths {
                if let err = VarCleanOps.delete(path) {
                    failures.append(err)
                } else {
                    deleted += 1
                }
            }
            let groups = VarCleanOps.scan()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.selected.removeAll()
                self.groups = groups
                self.scanned = true
                if failures.isEmpty {
                    self.banner = "Deleted \(deleted) path(s)."
                    self.bannerIsError = false
                } else {
                    self.banner = "Deleted \(deleted), failed \(failures.count): \(failures.prefix(2).joined(separator: "; "))"
                    self.bannerIsError = true
                }
            }
        }
    }
}

struct VarCleanView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var store: VarCleanStore
    @State private var showDeleteConfirm = false

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("VarClean")
                        .font(.system(size: 28, weight: .semibold, design: .serif))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "Scans known jailbreak and tweak leftover paths from lara-f2's VarClean rules. Nothing is selected by default; tick only what you want gone, then clean. Deletion is permanent (no backup).")

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first. VarClean can only inspect and delete matched paths while the sandbox escape is live.")
                    }

                    ModBanner(message: store.banner, isError: store.bannerIsError)

                    VStack(spacing: 9) {
                        KeyRow(label: "MATCHES", value: store.scanned ? "\(store.groups.reduce(0) { $0 + $1.items.count }) path(s)" : "Scanning…")
                        KeyRow(label: "SELECTED", value: "\(store.selectedCount)",
                               tint: store.selectedCount > 0 ? VColor.danger : VColor.muted)
                    }
                    .panel(padding: 14)

                    if store.groups.isEmpty && store.scanned && access.isReady {
                        InsetNote(icon: "checkmark.seal", tint: VColor.signal,
                                  text: "No jailbreak residue matched the VarClean rules.")
                    }

                    ForEach(store.groups) { group in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(group.path)
                                .font(.vsMono(9.5, weight: .semibold))
                                .foregroundStyle(VColor.muted)
                                .lineLimit(2)
                            VStack(spacing: 0) {
                                ForEach(Array(group.items.enumerated()), id: \.element.id) { index, item in
                                    Button {
                                        store.toggle(item.path)
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: store.selected.contains(item.path)
                                                  ? "checkmark.circle.fill" : "circle")
                                                .foregroundStyle(store.selected.contains(item.path) ? VColor.danger : VColor.muted)
                                            Image(systemName: item.isSymlink ? "link" : (item.isDirectory ? "folder" : "doc"))
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundStyle(VColor.copper)
                                            Text(item.name)
                                                .font(.vsMono(11.5))
                                                .foregroundStyle(VColor.text)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)
                                            Spacer(minLength: 0)
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 10)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(!access.isReady || store.isBusy)
                                    if index < group.items.count - 1 {
                                        Rectangle().fill(VColor.stroke).frame(height: 1)
                                    }
                                }
                            }
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(VColor.inset))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            store.refresh()
                        } label: {
                            SecondaryLabel(icon: "arrow.clockwise", title: "Rescan")
                        }
                        .buttonStyle(PressStyle())
                        .disabled(!access.isReady || store.isBusy)

                        Button {
                            store.selectAll()
                        } label: {
                            SecondaryLabel(icon: "checklist", title: store.selectedCount == 0 ? "Select all" : "Clear all")
                        }
                        .buttonStyle(PressStyle())
                        .disabled(!access.isReady || store.isBusy || store.groups.isEmpty)
                    }

                    ActionButton(
                        title: store.isBusy ? "Deleting…" : "Delete selected (\(store.selectedCount))",
                        icon: "trash.fill",
                        tint: VColor.danger,
                        enabled: access.isReady && !store.isBusy && store.selectedCount > 0
                    ) {
                        showDeleteConfirm = true
                    }

                    Text("Rules: \(Bundle.main.path(forResource: VarCleanOps.rulesResource, ofType: "json") ?? "embedded")")
                        .font(.vsMono(9))
                        .foregroundStyle(VColor.muted.opacity(0.7))
                        .lineLimit(2)
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("VarClean")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear {
            if access.isReady { store.refresh() }
        }
        .onChange(of: access.isReady) { _, ready in
            if ready { store.refresh() }
        }
        .alert("Delete selected paths?", isPresented: $showDeleteConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Delete \(store.selectedCount)", role: .destructive) {
                store.cleanSelected()
            }
        } message: {
            Text("Permanently removes \(store.selectedCount) matched path(s). Directories are deleted recursively. This cannot be undone.")
        }
    }
}
