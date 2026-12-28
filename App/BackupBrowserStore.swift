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
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: byteCount)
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
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: byteCount)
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
        "ScreenTime": "Screen Time"
    ]

    static func title(for folder: String) -> String {
        titles[folder] ?? folder
    }

    static func scanGroup(_ dir: URL) -> BackupGroup? {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        // Map/manifest files tell Vesper how to restore the .orig files next
        // to them; deleting one would orphan every backup in the folder.
        let manifests: Set<String> = ["map.plist", "images.plist", "passjson.plist", "manifest.plist"]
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
            options: [.skipsHiddenFiles]
        ) {
            for case let item as URL in enumerator {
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

    /// Verify `url` is strictly inside Documents/ModBackups before removing.
    static func isSafeBackupPath(_ url: URL) -> Bool {
        let root = FileTools.backupsRoot().standardizedFileURL.path
        let target = url.standardizedFileURL.path
        guard target != root, target.hasPrefix(root + "/") else { return false }
        return !target.contains("/../")
    }

    static func delete(_ url: URL) -> String? {
        guard isSafeBackupPath(url) else {
            return "Refusing to delete a path outside ModBackups."
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            try FileManager.default.removeItem(at: url)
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
    @Published private(set) var message: String?
    @Published private(set) var messageIsError = false

    func refresh() {
        guard !isScanning else { return }
        isScanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let next = BackupBrowserOps.scanAll()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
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
        let target = url
        DispatchQueue.global(qos: .userInitiated).async {
            let error = BackupBrowserOps.delete(target)
            let next = BackupBrowserOps.scanAll()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let error {
                    self.message = "Could not delete \(label): \(error)"
                    self.messageIsError = true
                } else {
                    self.message = "Deleted \(label) from ModBackups."
                    self.messageIsError = false
                }
                self.groups = next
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
                        .font(.system(size: 28, weight: .semibold, design: .serif))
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
                                        .font(.system(size: 16, weight: .semibold, design: .serif))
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
                        .disabled(store.isScanning)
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
            .accessibilityLabel("Delete backup \(displayName(item.name))")
        }
        .padding(.vertical, 2)
    }

    private func displayName(_ raw: String) -> String {
        if raw.hasSuffix(".orig") {
            return String(raw.dropLast(5)).replacingOccurrences(of: "_", with: "/")
        }
        if raw.hasSuffix(".missing") {
            return "missing: " + String(raw.dropLast(8)).replacingOccurrences(of: "_", with: "/")
        }
        return raw
    }
}
