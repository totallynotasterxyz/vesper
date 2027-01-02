import Darwin
import Foundation
import SwiftUI

/// One saved original inside Documents/ModBackups.
struct BackupItem: Identifiable, Hashable, Sendable {
    let id: String
    let url: URL
    let name: String
    let byteCount: Int64
    let fileCount: Int
    let modified: Date?
    let isDirectory: Bool

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }
}

/// A per-mod folder under Documents/ModBackups.
struct BackupGroup: Identifiable, Hashable, Sendable {
    let id: String
    let url: URL
    let title: String
    let items: [BackupItem]

    var byteCount: Int64 { items.reduce(0) { $0 + $1.byteCount } }
    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }
}

/// Read-only index of Vesper's backups plus safe deletion. Deleting a backup
/// only removes files inside Documents/ModBackups; live device files,
/// ownership journals and the backup root itself are never touched.
enum BackupBrowserOps {
    static let titles: [String: String] = [
        "MisDB": "Mis.db",
        "Prefs": "Preferences",
        "Launchd": "Launchd",
        "PasscodeTheme": "Passcode Theme",
        "CardOverwrite": "Card Overwrite",
        "Supervision": "Supervision",
        "WatchPairing": "Watch Pairing",
        "CallRecording": "Call Recording",
        "CallRecordingSound": "Call Recording Sound",
        "LockScreenDuration": "Lock Screen Duration",
        "HiddenIcons": "Hidden Icons",
        "OTA": "OTA Extras",
        "ScreenTime": "Screen Time",
        "PlistEditor": "Plist Editor",
        "Ringtones": "Ringtones"
    ]

    static func title(for folder: String) -> String {
        titles[folder] ?? folder
    }

    static func scanGroup(_ dir: URL) -> BackupGroup? {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
            options: []
        ) else { return nil }

        // Map/manifest files tell Vesper how to restore the .orig files next
        // to them; deleting one directly would orphan every backup in the folder.
        let manifests: Set<String> = ["map.plist", "images.plist", "passjson.plist", "manifest.plist", ".DS_Store"]
        var items: [BackupItem] = []
        for child in children {
            if manifests.contains(child.lastPathComponent) { continue }
            let values = try? child.resourceValues(
                forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
            )
            let isDir = values?.isDirectory ?? false
            let stats = directoryStats(child)
            let name = child.lastPathComponent
            let modified = stats.newest ?? values?.contentModificationDate
            items.append(BackupItem(
                id: "\(dir.lastPathComponent)/\(name)",
                url: child,
                name: name,
                byteCount: stats.bytes,
                fileCount: max(stats.files, isDir ? 0 : 1),
                modified: modified,
                isDirectory: isDir
            ))
        }
        guard !items.isEmpty else { return nil }
        items.sort { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
        let folder = dir.lastPathComponent
        return BackupGroup(id: folder, url: dir, title: title(for: folder), items: items)
    }

    static func scanAll() -> [BackupGroup] {
        let fm = FileManager.default
        let root = FileTools.backupsRoot()
        guard let dirs = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let groups = dirs
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .compactMap { scanGroup($0) }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        return groups
    }

    static func directoryStats(_ url: URL) -> (bytes: Int64, files: Int, newest: Date?) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return (0, 0, nil) }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let modified = attrs?[.modificationDate] as? Date
            return (size, 1, modified)
        }
        var bytes: Int64 = 0
        var files = 0
        var newest: Date?
        if let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
            options: []
        ) {
            for case let item as URL in enumerator {
                if item.lastPathComponent == ".DS_Store" { continue }
                guard let values = try? item.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
                ) else { continue }
                if values.isRegularFile == true {
                    files += 1
                    bytes += Int64(values.fileSize ?? 0)
                }
                if let date = values.contentModificationDate, date > (newest ?? .distantPast) {
                    newest = date
                }
            }
        }
        return (bytes, files, newest)
    }

    private static func resolveReal(_ path: String) -> String? {
        guard let raw = path.withCString({ realpath($0, nil) }) else { return nil }
        defer { free(raw) }
        return String(cString: raw)
    }

    /// Verify `url` resolves strictly inside Documents/ModBackups (following
    /// symlinks on parent directories) before removing.
    static func isSafeBackupPath(_ url: URL) -> Bool {
        guard let root = resolveReal(FileTools.backupsRoot().path) else { return false }
        let parent = url.deletingLastPathComponent().path
        guard let resolvedParent = resolveReal(parent) else { return false }
        let name = url.lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        let candidate = (resolvedParent as NSString).appendingPathComponent(name)
        guard candidate != root, candidate.hasPrefix(root + "/") else { return false }
        // If the target itself resolves, it must also stay inside ModBackups.
        if let resolvedTarget = resolveReal(url.path) {
            guard resolvedTarget != root, resolvedTarget.hasPrefix(root + "/") else { return false }
        }
        return true
    }

    /// Keep manifest-backed folders consistent when an individual .orig file
    /// is deleted, and remove empty manifest-only folders afterward.
    private static func pruneManifests(in dir: URL, removedFileName: String) {
        let fm = FileManager.default
        let manifestNames = ["map.plist", "images.plist", "passjson.plist"]
        for manifestName in manifestNames {
            let manifestURL = dir.appendingPathComponent(manifestName)
            guard fm.fileExists(atPath: manifestURL.path),
                  let data = FileTools.readData(manifestURL.path),
                  let raw = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: String] else {
                continue
            }
            var updated = raw
            var changed = false
            // PasscodeTheme map.plist maps [backupFile: targetPath];
            // CardOverwrite images.plist/passjson.plist map [targetPath: backupFile].
            if updated.removeValue(forKey: removedFileName) != nil {
                changed = true
            }
            for (k, v) in updated where v == removedFileName {
                updated.removeValue(forKey: k)
                changed = true
            }
            if changed {
                if updated.isEmpty {
                    try? fm.removeItem(at: manifestURL)
                } else if let encoded = try? PropertyListSerialization.data(fromPropertyList: updated, format: .binary, options: 0) {
                    _ = FileTools.overwriteInPlace(path: manifestURL.path, data: encoded, createIfMissing: true, mode: 0o600)
                }
            }
        }
        // If only hidden/empty leftovers remain in the group folder, clean it up.
        if let remaining = try? fm.contentsOfDirectory(atPath: dir.path) {
            let visible = remaining.filter { $0 != ".DS_Store" }
            if visible.isEmpty {
                try? fm.removeItem(at: dir)
            }
        }
    }

    static func delete(_ url: URL) -> String? {
        guard isSafeBackupPath(url) else {
            return "Refusing to delete a path outside ModBackups."
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let parent = url.deletingLastPathComponent()
        let fileName = url.lastPathComponent
        do {
            try FileManager.default.removeItem(at: url)
            let rootReal = resolveReal(FileTools.backupsRoot().path)
            let parentReal = resolveReal(parent.path)
            if let rootReal, let parentReal, parentReal != rootReal {
                pruneManifests(in: parent, removedFileName: fileName)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

@MainActor
final class BackupBrowserStore: ObservableObject {
    @Published private(set) var groups: [BackupGroup] = []
    @Published private(set) var isScanning = false
    @Published private(set) var isBusy = false
    @Published private(set) var message: String?
    @Published private(set) var messageIsError = false

    private var generation = 0

    func refresh() {
        guard !isScanning && !isBusy else { return }
        generation += 1
        let gen = generation
        isScanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let next = BackupBrowserOps.scanAll()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == gen else { return }
                self.groups = next
                self.isScanning = false
            }
        }
    }

    func delete(_ item: BackupItem) {
        performDelete(item.url, label: item.name)
    }

    func deleteGroup(_ group: BackupGroup) {
        performDelete(group.url, label: "\(group.title) backups")
    }

    private func performDelete(_ url: URL, label: String) {
        guard !isBusy else { return }
        generation += 1
        let gen = generation
        isBusy = true
        let target = url
        DispatchQueue.global(qos: .userInitiated).async {
            let error = BackupBrowserOps.delete(target)
            let next = BackupBrowserOps.scanAll()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == gen else { return }
                if let error {
                    self.message = "Could not delete \(label): \(error)"
                    self.messageIsError = true
                } else {
                    self.message = "Deleted \(label) from ModBackups."
                    self.messageIsError = false
                    NotificationCenter.default.post(name: .vesperBackupsDidChange, object: nil)
                }
                self.groups = next
                self.isBusy = false
                self.isScanning = false
            }
        }
    }

    func clearMessage() {
        message = nil
    }
}

struct BackupBrowserView: View {
    @EnvironmentObject private var store: BackupBrowserStore
    @State private var pendingItem: BackupItem?
    @State private var pendingGroup: BackupGroup?

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Backups")
                        .font(.system(size: 28, weight: .semibold, design: .default))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "Every mod saves the original system file under Documents/ModBackups before writing. This screen only browses and deletes those copies — the live files on the device are not touched here. Restore a mod from its own screen.")

                    if let message = store.message {
                        ModBanner(message: message, isError: store.messageIsError)
                    }

                    if store.groups.isEmpty && !store.isScanning {
                        InsetNote(icon: "tray",
                                  tint: VColor.muted,
                                  text: "No backups yet. The first time a mod changes a file, the original appears here.")
                    }

                    ForEach(store.groups) { group in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(group.title)
                                        .font(.system(size: 16, weight: .semibold, design: .default))
                                        .foregroundStyle(VColor.text)
                                    Text("\(group.items.count) item(s) · \(group.sizeText)")
                                        .font(.vsMono(9.5))
                                        .foregroundStyle(VColor.muted)
                                }
                                Spacer(minLength: 8)
                                Button {
                                    pendingGroup = group
                                } label: {
                                    SecondaryLabel(icon: "trash", title: "Delete all")
                                }
                                .buttonStyle(PressStyle())
                                .disabled(store.isBusy || store.isScanning)
                                .opacity(store.isBusy || store.isScanning ? 0.38 : 1)
                            }
                            VStack(spacing: 8) {
                                ForEach(group.items) { item in
                                    backupRow(item)
                                }
                            }
                        }
                        .panel()
                    }

                    HStack(spacing: 10) {
                        Button {
                            store.refresh()
                        } label: {
                            SecondaryLabel(icon: "arrow.clockwise", title: store.isScanning ? "Scanning…" : "Refresh")
                        }
                        .buttonStyle(PressStyle())
                        .disabled(store.isScanning || store.isBusy)
                        .opacity(store.isScanning || store.isBusy ? 0.38 : 1)
                    }

                    Text("Backups are stored inside Vesper's container at Documents/ModBackups. Deleting them frees space but removes your ability to restore those originals.")
                        .font(.system(size: 12))
                        .foregroundStyle(VColor.muted.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Backups")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear { store.refresh() }
        .confirmationDialog(
            "Delete this backup?",
            isPresented: Binding(
                get: { pendingItem != nil },
                set: { if !$0 { pendingItem = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete backup", role: .destructive) {
                if let item = pendingItem { store.delete(item) }
                pendingItem = nil
            }
            Button("Cancel", role: .cancel) { pendingItem = nil }
        } message: {
            Text(pendingItem.map { "\($0.name) (\($0.sizeText)) is removed from Documents/ModBackups. The live system file is not affected." } ?? "")
        }
        .confirmationDialog(
            "Delete every backup in this group?",
            isPresented: Binding(
                get: { pendingGroup != nil },
                set: { if !$0 { pendingGroup = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete all", role: .destructive) {
                if let group = pendingGroup { store.deleteGroup(group) }
                pendingGroup = nil
            }
            Button("Cancel", role: .cancel) { pendingGroup = nil }
        } message: {
            Text(pendingGroup.map { "All saved originals for \($0.title) are removed from Documents/ModBackups. The live system files are not affected." } ?? "")
        }
    }

    private func backupRow(_ item: BackupItem) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: item.isDirectory ? "folder" : "doc")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VColor.copper)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName(item.name))
                    .font(.vsMono(11, weight: .medium))
                    .foregroundStyle(VColor.text)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(item.sizeText)
                    if let modified = item.modified {
                        Text("·")
                        Text(modified.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                .font(.vsMono(9))
                .foregroundStyle(VColor.muted)
            }
            Spacer(minLength: 6)
            ShareLink(item: item.url) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(VColor.info)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Export backup \(displayName(item.name))")
            Button {
                pendingItem = item
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(VColor.danger)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(store.isBusy || store.isScanning)
            .opacity(store.isBusy || store.isScanning ? 0.38 : 1)
            .accessibilityLabel("Delete backup \(displayName(item.name))")
        }
        .padding(.vertical, 2)
    }

    private func displayName(_ raw: String) -> String {
        func formatEncoded(_ body: String) -> String {
            if body.hasPrefix("_private_var_") || body.hasPrefix("_var_") {
                return body.replacingOccurrences(of: "_", with: "/")
            }
            return body
        }
        if raw.hasSuffix(".orig") {
            return formatEncoded(String(raw.dropLast(5)))
        }
        if raw.hasSuffix(".missing") {
            return "missing: " + formatEncoded(String(raw.dropLast(8)))
        }
        return raw
    }
}
