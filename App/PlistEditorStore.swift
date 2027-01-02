import Darwin
import Foundation
import SwiftUI
import UIKit

/// Safe universal property-list browser and scalar key editor scoped strictly
/// to user & managed preference directories under /private/var.
struct PlistFileItem: Identifiable, Hashable, Sendable {
    let id: String // canonical path
    let name: String
    let rootLabel: String
    let byteCount: Int64
    let modified: Date?
    let hasBackup: Bool
}

enum PlistScalarKind: String, CaseIterable, Identifiable, Sendable {
    case bool = "Bool"
    case int = "Int"
    case double = "Float"
    case string = "String"
    case data = "Data"
    case array = "Array"
    case dictionary = "Dict"
    case date = "Date"
    case other = "Other"

    var id: String { rawValue }
}

struct PlistEntryRow: Identifiable, Hashable, Sendable {
    let id: String // key name
    let kind: PlistScalarKind
    let displayValue: String
    let boolValue: Bool?
}

enum PlistEditorOps {
    static let backupFolder = "PlistEditor"
    static let maxBytes: Int64 = 4 * 1024 * 1024

    static let allowedRoots: [(path: String, label: String)] = [
        ("/private/var/Managed Preferences/mobile", "Managed Preferences"),
        ("/private/var/mobile/Library/Preferences", "Mobile Preferences")
    ]

    static func canonicalAllowedPath(_ raw: String) -> String? {
        let clean = (raw as NSString).standardizingPath
        let normalized = clean.hasPrefix("/var/") ? "/private" + clean : clean
        guard !normalized.contains("/../"), normalized.lowercased().hasSuffix(".plist") else { return nil }
        let parent = (normalized as NSString).deletingLastPathComponent
        guard allowedRoots.contains(where: { $0.path == parent }) else { return nil }
        var st = stat()
        guard lstat(normalized, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0, st.st_size <= maxBytes else { return nil }
        guard let rawReal = normalized.withCString({ realpath($0, nil) }) else { return nil }
        defer { free(rawReal) }
        let real = String(cString: rawReal)
        let realParent = (real as NSString).deletingLastPathComponent
        guard allowedRoots.contains(where: { $0.path == realParent }) else { return nil }
        return real
    }

    static func listFiles() -> [PlistFileItem] {
        guard vesper_has_sandbox_access() else { return [] }
        let fm = FileManager.default
        var items: [PlistFileItem] = []
        var seen = Set<String>()
        for root in allowedRoots {
            guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { continue }
            for name in names where name.lowercased().hasSuffix(".plist") {
                let full = (root.path as NSString).appendingPathComponent(name)
                guard let safe = canonicalAllowedPath(full), seen.insert(safe).inserted else { continue }
                var st = stat()
                guard lstat(safe, &st) == 0 else { continue }
                let mod = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
                items.append(PlistFileItem(
                    id: safe,
                    name: name,
                    rootLabel: root.label,
                    byteCount: Int64(st.st_size),
                    modified: mod,
                    hasBackup: TweakBackup.hasBackup(folder: backupFolder, target: safe)
                ))
            }
        }
        return items.sorted {
            if $0.rootLabel != $1.rootLabel { return $0.rootLabel < $1.rootLabel }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    static func inspect(path: String) -> (rows: [PlistEntryRow], xmlPreview: String, format: PropertyListSerialization.PropertyListFormat, error: String?) {
        guard let safe = canonicalAllowedPath(path) else {
            return ([], "", .binary, "Path is outside the allowed preference directories or exceeds size limits.")
        }
        guard let parsed = FileTools.readMutablePlistWithFormat(safe) else {
            return ([], "", .binary, "Could not parse \(safe) as a dictionary property list.")
        }
        var rows: [PlistEntryRow] = []
        for (rawKey, rawVal) in parsed.dict {
            guard let key = rawKey as? String else { continue }
            rows.append(makeRow(key: key, value: rawVal))
        }
        rows.sort { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
        let xml: String
        if let xmlData = try? PropertyListSerialization.data(fromPropertyList: parsed.dict, format: .xml, options: 0),
           let text = String(data: xmlData, encoding: .utf8) {
            xml = String(text.prefix(24_000))
        } else {
            xml = "(XML preview unavailable)"
        }
        return (rows, xml, parsed.format, nil)
    }

    private static func makeRow(key: String, value: Any) -> PlistEntryRow {
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return PlistEntryRow(id: key, kind: .bool, displayValue: num.boolValue ? "true" : "false", boolValue: num.boolValue)
            }
            let objCType = String(cString: num.objCType)
            if objCType == "f" || objCType == "d" {
                return PlistEntryRow(id: key, kind: .double, displayValue: num.stringValue, boolValue: nil)
            }
            return PlistEntryRow(id: key, kind: .int, displayValue: num.stringValue, boolValue: nil)
        }
        if let str = value as? String {
            return PlistEntryRow(id: key, kind: .string, displayValue: str, boolValue: nil)
        }
        if let data = value as? Data {
            return PlistEntryRow(id: key, kind: .data, displayValue: "<data · \(data.count) B>", boolValue: nil)
        }
        if let arr = value as? NSArray {
            return PlistEntryRow(id: key, kind: .array, displayValue: "[\(arr.count) item(s)]", boolValue: nil)
        }
        if let dict = value as? NSDictionary {
            return PlistEntryRow(id: key, kind: .dictionary, displayValue: "{\(dict.count) key(s)}", boolValue: nil)
        }
        if let date = value as? Date {
            return PlistEntryRow(id: key, kind: .date, displayValue: date.formatted(), boolValue: nil)
        }
        return PlistEntryRow(id: key, kind: .other, displayValue: String(describing: value), boolValue: nil)
    }

    static func setKey(path: String, key: String, kind: PlistScalarKind, rawValue: String) -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        guard let safe = canonicalAllowedPath(path) else { return (false, "Target plist is not in an allowed directory.") }
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return (false, "Key name cannot be empty.") }
        guard let parsed = FileTools.readMutablePlistWithFormat(safe) else {
            return (false, "Could not parse target plist; nothing was changed.")
        }

        let coerced: Any
        switch kind {
        case .bool:
            let lower = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower == "true" || lower == "1" || lower == "yes" {
                coerced = true
            } else if lower == "false" || lower == "0" || lower == "no" {
                coerced = false
            } else {
                return (false, "Invalid Bool value (use true or false).")
            }
        case .int:
            guard let n = Int64(rawValue.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                return (false, "Invalid integer value.")
            }
            coerced = NSNumber(value: n)
        case .double:
            guard let d = Double(rawValue.trimmingCharacters(in: .whitespacesAndNewlines)), d.isFinite else {
                return (false, "Invalid floating-point value.")
            }
            coerced = NSNumber(value: d)
        case .string:
            coerced = rawValue
        default:
            return (false, "Only Bool, Int, Float and String values can be edited inline.")
        }

        let hadBackup = TweakBackup.hasBackup(folder: backupFolder, target: safe)
        if let err = TweakBackup.ensureOriginal(folder: backupFolder, target: safe) {
            return (false, err)
        }
        parsed.dict[trimmedKey] = coerced
        let result = PlistEdit.writeVerified(path: safe, dict: parsed.dict, format: parsed.format)
        guard result.ok else { return result }
        if !hadBackup {
            NotificationCenter.default.post(name: .vesperBackupsDidChange, object: nil)
        }
        VesperNotify.flushCfprefsd()
        PendingChange.post(subsystem: (safe as NSString).lastPathComponent, kind: .reboot)
        return (true, "Saved \"\(trimmedKey)\". Original backed up in ModBackups/\(backupFolder).")
    }

    static func deleteKey(path: String, key: String) -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        guard let safe = canonicalAllowedPath(path) else { return (false, "Target plist is not in an allowed directory.") }
        guard let parsed = FileTools.readMutablePlistWithFormat(safe) else {
            return (false, "Could not parse target plist; nothing was changed.")
        }
        guard parsed.dict[key] != nil else { return (true, "Key \"\(key)\" was already absent.") }
        let hadBackup = TweakBackup.hasBackup(folder: backupFolder, target: safe)
        if let err = TweakBackup.ensureOriginal(folder: backupFolder, target: safe) {
            return (false, err)
        }
        parsed.dict.removeObject(forKey: key)
        let result = PlistEdit.writeVerified(path: safe, dict: parsed.dict, format: parsed.format)
        guard result.ok else { return result }
        if !hadBackup {
            NotificationCenter.default.post(name: .vesperBackupsDidChange, object: nil)
        }
        VesperNotify.flushCfprefsd()
        PendingChange.post(subsystem: (safe as NSString).lastPathComponent, kind: .reboot)
        return (true, "Deleted key \"\(key)\".")
    }

    static func restore(path: String) -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        guard let safe = canonicalAllowedPath(path) else { return (false, "Target plist is not in an allowed directory.") }
        let res = TweakBackup.restore(folder: backupFolder, target: safe)
        if res.ok {
            VesperNotify.flushCfprefsd()
            PendingChange.post(subsystem: (safe as NSString).lastPathComponent, kind: .reboot)
        }
        return res
    }
}

@MainActor
final class PlistEditorStore: ObservableObject {
    @Published private(set) var files: [PlistFileItem] = []
    @Published private(set) var isScanning = false
    @Published private(set) var isBusy = false
    @Published private(set) var rows: [PlistEntryRow] = []
    @Published private(set) var xmlPreview = ""
    @Published private(set) var detailError: String?
    @Published private(set) var currentPath: String?
    @Published private(set) var currentHasBackup = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false
    private var scanGeneration = 0
    private var detailGeneration = 0

    func refreshFiles() {
        guard !isBusy else { return }
        scanGeneration += 1
        let gen = scanGeneration
        isScanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let list = PlistEditorOps.listFiles()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scanGeneration == gen else { return }
                self.files = list
                self.isScanning = false
            }
        }
    }

    func loadFile(_ path: String) {
        detailGeneration += 1
        let gen = detailGeneration
        currentPath = path
        detailError = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let inspected = PlistEditorOps.inspect(path: path)
            let hasBak = TweakBackup.hasBackup(folder: PlistEditorOps.backupFolder, target: path)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.detailGeneration == gen else { return }
                self.rows = inspected.rows
                self.xmlPreview = inspected.xmlPreview
                self.detailError = inspected.error
                self.currentHasBackup = hasBak
            }
        }
    }

    func setKey(path: String, key: String, kind: PlistScalarKind, rawValue: String) {
        perform(path: path) {
            PlistEditorOps.setKey(path: path, key: key, kind: kind, rawValue: rawValue)
        }
    }

    func deleteKey(path: String, key: String) {
        perform(path: path) {
            PlistEditorOps.deleteKey(path: path, key: key)
        }
    }

    func restore(path: String) {
        perform(path: path) {
            PlistEditorOps.restore(path: path)
        }
    }

    func clearBanner() {
        banner = nil
    }

    private func perform(path: String, _ work: @escaping () -> (ok: Bool, message: String)) {
        guard !isBusy else { return }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = work()
            let inspected = PlistEditorOps.inspect(path: path)
            let hasBak = TweakBackup.hasBackup(folder: PlistEditorOps.backupFolder, target: path)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.banner = result.message
                self.bannerIsError = !result.ok
                self.rows = inspected.rows
                self.xmlPreview = inspected.xmlPreview
                self.detailError = inspected.error
                self.currentHasBackup = hasBak
                UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
            }
        }
    }
}

struct PlistBrowserView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var store: PlistEditorStore
    @State private var query = ""

    private var filtered: [PlistFileItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.files }
        return store.files.filter {
            $0.name.lowercased().contains(q) || $0.rootLabel.lowercased().contains(q)
        }
    }

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Plist Editor")
                        .font(.system(size: 28, weight: .semibold, design: .rounded))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "Browse and edit preference plists under Mobile Preferences and Managed Preferences. Every first edit saves a verified backup in Documents/ModBackups/PlistEditor and preserves the original plist format.")

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first. System preference folders are hidden from the sandbox until then.")
                    }

                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13))
                            .foregroundStyle(VColor.muted)
                        TextField("Search domains (e.g. springboard, safari)", text: $query)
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

                    VStack(spacing: 9) {
                        KeyRow(label: "PLISTS", value: !access.isReady ? "Locked" : (store.isScanning ? "Scanning…" : "\(filtered.count) of \(store.files.count)"))
                    }
                    .panel(padding: 14)

                    LazyVStack(spacing: 8) {
                        ForEach(filtered) { item in
                            NavigationLink {
                                PlistDetailView(item: item)
                            } label: {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name)
                                            .font(.vsMono(11.5, weight: .semibold))
                                            .foregroundStyle(VColor.text)
                                            .lineLimit(1)
                                        Text("\(item.rootLabel) · \(ByteCountFormatter.string(fromByteCount: item.byteCount, countStyle: .file))")
                                            .font(.vsMono(9.5))
                                            .foregroundStyle(VColor.muted)
                                    }
                                    Spacer(minLength: 4)
                                    if item.hasBackup {
                                        TagPill(text: "Backed up", tint: VColor.signal)
                                    }
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(VColor.muted.opacity(0.7))
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(VColor.panel))
                                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Plist Editor")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear { if access.isReady { store.refreshFiles() } }
        .onChange(of: access.isReady) { _, ready in if ready { store.refreshFiles() } }
        .onReceive(NotificationCenter.default.publisher(for: .vesperBackupsDidChange)) { _ in
            if access.isReady { store.refreshFiles() }
        }
    }
}

struct PlistDetailView: View {
    let item: PlistFileItem
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var store: PlistEditorStore
    @State private var query = ""
    @State private var showXML = false
    @State private var showAddKey = false
    @State private var editingRow: PlistEntryRow?
    @State private var pendingDeleteKey: String?
    @State private var showRestoreConfirm = false

    private var filteredRows: [PlistEntryRow] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.rows }
        return store.rows.filter {
            $0.id.lowercased().contains(q) || $0.displayValue.lowercased().contains(q)
        }
    }

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(item.name)
                        .font(.system(size: 22, weight: .semibold, design: .rounded))
                        .foregroundStyle(VColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(item.id)
                        .font(.vsMono(9.5))
                        .foregroundStyle(VColor.muted.opacity(0.85))
                        .textSelection(.enabled)

                    ModBanner(message: store.banner, isError: store.bannerIsError)
                    if let err = store.detailError {
                        InsetNote(icon: "xmark.octagon.fill", tint: VColor.danger, text: err)
                    }

                    HStack(spacing: 8) {
                        Button { showAddKey = true } label: {
                            SecondaryLabel(icon: "plus", title: "Add key")
                        }
                        .buttonStyle(PressStyle())
                        .disabled(!access.isReady || store.isBusy || store.detailError != nil)
                        .opacity(!access.isReady || store.isBusy || store.detailError != nil ? 0.38 : 1)

                        Button {
                            withAnimation(.easeOut(duration: 0.2)) { showXML.toggle() }
                        } label: {
                            SecondaryLabel(icon: showXML ? "list.bullet" : "chevron.left.forwardslash.chevron.right",
                                           title: showXML ? "Keys" : "XML")
                        }
                        .buttonStyle(PressStyle())
                    }

                    if showXML {
                        ScrollView(.horizontal) {
                            Text(store.xmlPreview)
                                .font(.vsMono(10))
                                .foregroundStyle(VColor.muted)
                                .textSelection(.enabled)
                                .padding(12)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(VColor.inset))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
                    } else {
                        if store.rows.count > 6 {
                            TextField("Filter keys or values", text: $query)
                                .font(.system(size: 13.5))
                                .foregroundStyle(VColor.text)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .padding(10)
                                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(VColor.inset))
                                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
                        }

                        if filteredRows.isEmpty && store.detailError == nil {
                            InsetNote(icon: "tray", tint: VColor.muted, text: "No keys match.")
                        } else {
                            LazyVStack(spacing: 8) {
                                ForEach(filteredRows) { row in
                                    keyCard(row)
                                }
                            }
                        }
                    }

                    Button { showRestoreConfirm = true } label: {
                        SecondaryLabel(icon: "arrow.uturn.backward", title: "Restore original plist")
                    }
                    .buttonStyle(PressStyle())
                    .disabled(!access.isReady || store.isBusy || !store.currentHasBackup)
                    .opacity(!access.isReady || store.isBusy || !store.currentHasBackup ? 0.38 : 1)
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Keys")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear {
            store.clearBanner()
            store.loadFile(item.id)
        }
        .sheet(isPresented: $showAddKey) {
            PlistKeyEditorSheet(title: "Add key", keyName: "", keyEditable: true,
                                initialKind: .bool, initialValue: "true") { k, kind, val in
                store.setKey(path: item.id, key: k, kind: kind, rawValue: val)
            }
        }
        .sheet(item: $editingRow) { row in
            PlistKeyEditorSheet(title: "Edit key", keyName: row.id, keyEditable: false,
                                initialKind: row.kind, initialValue: row.displayValue) { k, kind, val in
                store.setKey(path: item.id, key: k, kind: kind, rawValue: val)
            }
        }
        .alert("Delete key?", isPresented: Binding(
            get: { pendingDeleteKey != nil },
            set: { if !$0 { pendingDeleteKey = nil } }
        )) {
            Button("Cancel", role: .cancel) { pendingDeleteKey = nil }
            Button("Delete", role: .destructive) {
                if let k = pendingDeleteKey { store.deleteKey(path: item.id, key: k) }
                pendingDeleteKey = nil
            }
        } message: {
            Text("Removes \"\(pendingDeleteKey ?? "")\" from \(item.name).")
        }
        .alert("Restore original \(item.name)?", isPresented: $showRestoreConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Restore", role: .destructive) { store.restore(path: item.id) }
        } message: {
            Text("Overwrites \(item.name) with Vesper's first-run backup from Documents/ModBackups/PlistEditor.")
        }
    }

    private func keyCard(_ row: PlistEntryRow) -> some View {
        let editable = row.kind == .bool || row.kind == .int || row.kind == .double || row.kind == .string
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.id)
                        .font(.vsMono(11.5, weight: .semibold))
                        .foregroundStyle(VColor.text)
                        .lineLimit(2)
                    Text(row.kind.rawValue)
                        .font(.vsMono(8.5, weight: .semibold))
                        .foregroundStyle(VColor.info)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(VColor.info.opacity(0.14)))
                }
                Text(row.displayValue)
                    .font(.vsMono(10.5))
                    .foregroundStyle(VColor.muted)
                    .lineLimit(3)
            }
            Spacer(minLength: 4)
            if row.kind == .bool, let flag = row.boolValue {
                Toggle("", isOn: Binding(
                    get: { flag },
                    set: { next in
                        store.setKey(path: item.id, key: row.id, kind: .bool, rawValue: next ? "true" : "false")
                    }
                ))
                .labelsHidden()
                .tint(VColor.copper)
                .disabled(!access.isReady || store.isBusy)
                .accessibilityLabel(row.id)
            } else if editable {
                Button {
                    editingRow = row
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VColor.copper)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!access.isReady || store.isBusy)
                .accessibilityLabel("Edit \(row.id)")
            }
            Button {
                pendingDeleteKey = row.id
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VColor.danger)
                    .frame(width: 34, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!access.isReady || store.isBusy)
            .accessibilityLabel("Delete \(row.id)")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(VColor.panel))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
    }
}

private struct PlistKeyEditorSheet: View {
    let title: String
    let keyName: String
    let keyEditable: Bool
    let initialKind: PlistScalarKind
    let initialValue: String
    let onSave: (String, PlistScalarKind, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var kind: PlistScalarKind = .bool
    @State private var value = ""
    @State private var boolOn = true

    private let scalarKinds: [PlistScalarKind] = [.bool, .int, .double, .string]

    var body: some View {
        NavigationStack {
            ZStack {
                VBackground()
                VStack(alignment: .leading, spacing: 14) {
                    Text(title)
                        .font(.system(size: 24, weight: .semibold, design: .rounded))
                        .foregroundStyle(VColor.text)

                    TextField("Key name", text: $key)
                        .disabled(!keyEditable)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.vsMono(14))
                        .foregroundStyle(keyEditable ? VColor.text : VColor.muted)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(VColor.inset))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))

                    Picker("Type", selection: $kind) {
                        ForEach(scalarKinds) { k in
                            Text(k.rawValue).tag(k)
                        }
                    }
                    .pickerStyle(.segmented)

                    if kind == .bool {
                        Toggle("Value: \(boolOn ? "true" : "false")", isOn: $boolOn)
                            .tint(VColor.copper)
                            .foregroundStyle(VColor.text)
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(VColor.inset))
                    } else {
                        TextField("Value", text: $value)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(kind == .int || kind == .double ? .numbersAndPunctuation : .default)
                            .font(.vsMono(14))
                            .foregroundStyle(VColor.text)
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(VColor.inset))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
                    }

                    ActionButton(title: "Save key", icon: "checkmark.circle.fill",
                                 enabled: !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                        let outVal = kind == .bool ? (boolOn ? "true" : "false") : value
                        onSave(key, kind, outVal)
                        dismiss()
                    }
                    Spacer(minLength: 0)
                }
                .padding(VMetric.gutter)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(VColor.copper)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            key = keyName
            kind = scalarKinds.contains(initialKind) ? initialKind : .string
            value = initialValue
            boolOn = initialValue.lowercased() == "true" || initialValue == "1"
        }
    }
}
