import Foundation
import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

/// Lock Screen passcode keypad artwork.
///
/// The keypad glyphs are plain PNGs inside the TelephonyUI cache folder under
/// /var/mobile. Replacing them is a regular file overwrite (no kernel memory
/// writes), so it is safe on MIE devices. Every original is copied into
/// Documents/ModBackups/PasscodeTheme first and restored through the same path.
enum PasscodeThemeOps {
    static let digits = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9"]
    static let telephonyOptions = (8...15).reversed().map { "TelephonyUI-\($0)" }

    static func backupDirectory() -> URL {
        FileTools.backupFolder(for: "PasscodeTheme")
    }

    static func mapURL() -> URL {
        backupDirectory().appendingPathComponent("map.plist")
    }

    static func basePath() -> String? {
        for name in telephonyOptions {
            let path = "/var/mobile/Library/Caches/\(name)"
            if FileTools.isDirectory(path) { return path }
        }
        return nil
    }

    private static let digitPatterns: [NSRegularExpression] = [
        // keypad-3--dark@2x.png, keypad-3.png
        try! NSRegularExpression(pattern: "^keypad-([0-9])(?:--|@|$)", options: [.caseInsensitive]),
        // other-2-3--dark@2x.png
        try! NSRegularExpression(pattern: "^other-[0-9]+-([0-9])(?:--|@|$)", options: [.caseInsensitive]),
        // 3.png / 3@2x.png / 3@3x.png
        try! NSRegularExpression(pattern: "^([0-9])(?:@[23]x)?$", options: [.caseInsensitive])
    ]

    /// Match only known keypad asset names so unrelated cache PNGs that merely
    /// contain a digit somewhere in their name are never overwritten.
    static func digit(forFilename name: String) -> String? {
        let last = (name as NSString).lastPathComponent
        let stem = (last as NSString).deletingPathExtension
        let range = NSRange(stem.startIndex..., in: stem)
        for regex in digitPatterns {
            if let match = regex.firstMatch(in: stem, options: [], range: range),
               match.numberOfRanges >= 2,
               let r = Range(match.range(at: 1), in: stem) {
                return String(stem[r])
            }
        }
        return nil
    }

    static func targetsByDigit(base: String) -> [String: [String]] {
        var out: [String: [String]] = [:]
        guard let enumerator = FileManager.default.enumerator(atPath: base) else { return out }
        for case let file as String in enumerator {
            guard file.lowercased().hasSuffix(".png") else { continue }
            if let d = digit(forFilename: file) {
                out[d, default: []].append(base + "/" + file)
            }
        }
        return out
    }

    static func loadMap() -> [String: String] {
        guard let data = try? Data(contentsOf: mapURL()),
              let dict = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil
              ) as? [String: String] else { return [:] }
        return dict
    }

    static func saveMap(_ map: [String: String]) -> String? {
        if let error = FileTools.ensureDirectory(backupDirectory()) { return error }
        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: map, format: .binary, options: 0
        ) else { return "Could not encode the backup map." }
        let url = mapURL()
        if let error = FileTools.overwriteInPlace(path: url.path, data: data,
                                                  createIfMissing: true, mode: 0o600) {
            return error
        }
        guard FileTools.readData(url.path) == data else {
            return "The backup map did not verify after writing."
        }
        return nil
    }

    static func backupFileName(for target: String) -> String {
        target.replacingOccurrences(of: "/", with: "_") + ".orig"
    }

    static func backupIfNeeded(target: String, map: inout [String: String]) -> Bool {
        if let error = FileTools.ensureDirectory(backupDirectory()) { _ = error; return false }
        let fm = FileManager.default
        // A missing target is nothing to back up; do not record a dangling map
        // entry that would make Restore fail forever.
        guard fm.fileExists(atPath: target) else { return true }
        let file = backupFileName(for: target)
        let url = backupDirectory().appendingPathComponent(file)
        let hadEntry = map[file]
        if !fm.fileExists(atPath: url.path) {
            guard let data = FileTools.readData(target) else { return false }
            if FileTools.overwriteInPlace(path: url.path, data: data,
                                          createIfMissing: true, mode: 0o600) != nil {
                return false
            }
            guard FileTools.readData(url.path) == data else { return false }
        }
        if hadEntry == target { return true }
        map[file] = target
        if saveMap(map) != nil {
            if let hadEntry { map[file] = hadEntry } else { map.removeValue(forKey: file) }
            return false
        }
        return true
    }

    static func backupCounts() -> (files: Int, digits: Int) {
        let map = loadMap()
        let dir = backupDirectory()
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?
            .filter { $0.hasSuffix(".orig") } ?? []
        var ds = Set<String>()
        for (_, target) in map {
            if let d = digit(forFilename: target) { ds.insert(d) }
        }
        return (files.count, ds.count)
    }

    /// Resize a picked image to the keypad's 202 pt glyph height, preserving
    /// aspect ratio and alpha, and return PNG data.
    static func normalizedPNG(from data: Data) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let targetHeight: CGFloat = 202
        let scale = targetHeight / max(image.size.height, 1)
        let targetSize = CGSize(width: max(1, (image.size.width * scale).rounded()),
                                height: targetHeight)
        let format = UIGraphicsImageRendererFormat()
        // Keep the screen scale (2x/3x) so @2x/@3x keypad assets keep their
        // pixel density; only the point height is fixed at 202.
        format.scale = UIScreen.main.scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return resized.pngData()
    }
}

struct PasscodeThemeStatus: Equatable {
    var checked = false
    var basePath: String?
    var targetCount = 0
    var targetDigits = 0
    var backupFiles = 0
    var backupDigits = 0
}

@MainActor
final class PasscodeThemeStore: ObservableObject {
    @Published private(set) var status = PasscodeThemeStatus()
    @Published var selected: [String: Data] = [:]
    @Published private(set) var currentImages: [String: UIImage] = [:]
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false

    func refresh() {
        let captured = PasscodeThemeOps.basePath()
        let targets = captured.map { PasscodeThemeOps.targetsByDigit(base: $0) } ?? [:]
        let counts = PasscodeThemeOps.backupCounts()
        var images: [String: UIImage] = [:]
        for d in PasscodeThemeOps.digits {
            if let path = targets[d]?.first,
               let data = FileTools.readData(path),
               let image = UIImage(data: data) {
                images[d] = image
            }
        }
        var st = PasscodeThemeStatus()
        st.checked = true
        st.basePath = captured
        st.targetCount = targets.values.reduce(0) { $0 + $1.count }
        st.targetDigits = targets.keys.count
        st.backupFiles = counts.files
        st.backupDigits = counts.digits
        status = st
        currentImages = images
    }

    func setImage(digit: String, data: Data) {
        guard let png = PasscodeThemeOps.normalizedPNG(from: data) else {
            banner = "That file is not a readable image."
            bannerIsError = true
            return
        }
        selected[digit] = png
        banner = "Digit \(digit) ready. Apply to write it to the keypad."
        bannerIsError = false
    }

    func clearSelection() {
        selected.removeAll()
        banner = "Cleared selected digits."
        bannerIsError = false
    }

    func showError(_ message: String) {
        banner = message
        bannerIsError = true
    }

    /// Import a folder of PNG/JPG keypad images named like 0.png, 1.png or
    /// TelephonyUI names (for example keypad-3--dark@2x.png).
    func importFolder(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        var found = 0
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: nil) {
            for case let file as URL in enumerator {
                let ext = file.pathExtension.lowercased()
                guard ["png", "jpg", "jpeg"].contains(ext) else { continue }
                guard let digit = PasscodeThemeOps.digit(forFilename: file.lastPathComponent),
                      let data = try? Data(contentsOf: file),
                      let png = PasscodeThemeOps.normalizedPNG(from: data) else { continue }
                selected[digit] = png
                found += 1
            }
        }
        banner = found > 0 ? "Imported \(found) key image(s)." : "No digit images were found in that folder."
        bannerIsError = found == 0
    }

    func apply() {
        guard !isBusy else { return }
        let keys = selected
        guard !keys.isEmpty else { return }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = PasscodeThemeOps.performApply(keys: keys)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.banner = result.message
                self.bannerIsError = !result.ok
                self.refresh()
            }
        }
    }

    func restore() {
        guard !isBusy else { return }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = PasscodeThemeOps.performRestore()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.banner = result.message
                self.bannerIsError = !result.ok
                self.refresh()
            }
        }
    }
}

extension PasscodeThemeOps {
    static func performApply(keys: [String: Data]) -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else {
            return (false, "Prepare access first — the TelephonyUI cache is hidden from the sandbox.")
        }
        guard let base = basePath() else {
            return (false, "TelephonyUI cache folder was not found under /var/mobile/Library/Caches.")
        }
        let targets = targetsByDigit(base: base)
        var map = loadMap()
        var applied = 0
        var failed = 0
        var errors: [String] = []
        for (digit, data) in keys.sorted(by: { $0.key < $1.key }) {
            guard let paths = targets[digit], !paths.isEmpty else {
                failed += 1
                errors.append("digit \(digit): no target PNG in cache")
                continue
            }
            for path in paths {
                guard backupIfNeeded(target: path, map: &map) else {
                    failed += 1
                    errors.append("\(path): backup failed, skipped")
                    continue
                }
                let original = FileTools.readData(path)
                if let error = FileTools.overwriteInPlace(path: path, data: data) {
                    if let original {
                        _ = FileTools.overwriteInPlace(path: path, data: original)
                    }
                    failed += 1
                    errors.append("\(path): \(error)")
                    continue
                }
                if FileTools.readData(path) == data {
                    applied += 1
                } else {
                    if let original {
                        _ = FileTools.overwriteInPlace(path: path, data: original)
                    }
                    failed += 1
                    errors.append("\(path): read-back did not verify")
                }
            }
        }
        if let mapError = saveMap(map), failed == 0 {
            return (false, "Applied \(applied) PNG(s), but the backup map could not be saved: \(mapError). Restore needs that map; check Documents/ModBackups/PasscodeTheme.")
        }
        if failed == 0 {
            return (true, "Applied \(applied) PNG(s). Respring to reload the keypad; originals are backed up in Documents/ModBackups/PasscodeTheme.")
        }
        let suffix = errors.prefix(3).joined(separator: "; ")
        return (false, "Applied \(applied), failed \(failed). \(suffix)")
    }

    static func performRestore() -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else {
            return (false, "Prepare access first — the TelephonyUI cache is hidden from the sandbox.")
        }
        let map = loadMap()
        guard !map.isEmpty else { return (false, "No original keypad backups exist yet.") }
        var restored = 0
        var failed = 0
        var errors: [String] = []
        for (file, target) in map {
            let url = backupDirectory().appendingPathComponent(file)
            guard let data = FileTools.readData(url.path) else {
                failed += 1
                errors.append("\(file): backup missing")
                continue
            }
            if let error = FileTools.overwriteInPlace(path: target, data: data) {
                failed += 1
                errors.append("\(target): \(error)")
            } else if FileTools.readData(target) == data {
                restored += 1
            } else {
                failed += 1
                errors.append("\(target): read-back did not verify")
            }
        }
        if failed == 0 {
            return (true, "Restored \(restored) original PNG(s). Respring to reload the stock keypad.")
        }
        return (false, "Restored \(restored), failed \(failed). \(errors.prefix(3).joined(separator: "; "))")
    }
}

// MARK: - View

struct PasscodeThemeView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var store: PasscodeThemeStore
    @State private var pickerDigit: String?
    @State private var showPhotoPicker = false
    @State private var photoItem: PhotosPickerItem?
    @State private var showFolderImporter = false
    @State private var showRestoreConfirm = false

    private let layout: [String?] = ["1", "2", "3", "4", "5", "6", "7", "8", "9", nil, "0", nil]

    private var canEdit: Bool { access.isReady && !store.isBusy }

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Passcode Theme")
                        .font(.system(size: 28, weight: .semibold, design: .serif))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "Replace the Lock Screen keypad glyphs in the TelephonyUI cache. Picked photos are resized to 202 pt, written in place, and verified by reading back. Originals are saved under Documents/ModBackups/PasscodeTheme.")

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first. The TelephonyUI cache is outside the sandbox until Terminus opens it.")
                    }

                    ModBanner(message: store.banner, isError: store.bannerIsError)

                    VStack(spacing: 9) {
                        KeyRow(label: "CACHE", value: store.status.basePath.map { ($0 as NSString).lastPathComponent } ?? "Not found",
                               tint: store.status.basePath == nil ? VColor.copper : VColor.text)
                        KeyRow(label: "TARGETS", value: store.status.checked ? "\(store.status.targetCount) PNG(s) · \(store.status.targetDigits) digit(s)" : "Scanning…")
                        KeyRow(label: "BACKUPS", value: store.status.backupFiles > 0 ? "\(store.status.backupFiles) file(s) · \(store.status.backupDigits) digit(s)" : "None yet",
                               tint: store.status.backupFiles > 0 ? VColor.signal : VColor.muted)
                        KeyRow(label: "SELECTED", value: store.selected.isEmpty ? "None" : "\(store.selected.count) digit(s)",
                               tint: store.selected.isEmpty ? VColor.muted : VColor.copper)
                    }
                    .panel(padding: 14)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("CURRENT KEYPAD")
                            .font(.vsMono(10, weight: .semibold))
                            .tracking(1.6)
                            .foregroundStyle(VColor.muted)
                            .padding(.leading, 4)
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 5), spacing: 6) {
                            ForEach(PasscodeThemeOps.digits, id: \.self) { digit in
                                ZStack {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(VColor.inset)
                                    if let image = store.currentImages[digit] {
                                        Image(uiImage: image)
                                            .resizable()
                                            .scaledToFit()
                                            .padding(4)
                                    } else {
                                        Text(digit)
                                            .font(.system(size: 18, weight: .semibold, design: .rounded))
                                            .foregroundStyle(VColor.muted)
                                    }
                                }
                                .frame(height: 52)
                            }
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(VColor.panel))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("PICK REPLACEMENTS")
                            .font(.vsMono(10, weight: .semibold))
                            .tracking(1.6)
                            .foregroundStyle(VColor.muted)
                            .padding(.leading, 4)
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                            ForEach(Array(layout.enumerated()), id: \.offset) { _, key in
                                if let key {
                                    Button {
                                        pickerDigit = key
                                        showPhotoPicker = true
                                    } label: {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .fill(VColor.inset)
                                            if let data = store.selected[key], let image = UIImage(data: data) {
                                                Image(uiImage: image)
                                                    .resizable()
                                                    .scaledToFill()
                                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                            } else {
                                                Text(key)
                                                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                                                    .foregroundStyle(VColor.muted)
                                            }
                                        }
                                        .aspectRatio(1, contentMode: .fit)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .strokeBorder(store.selected[key] != nil ? VColor.copper : VColor.stroke, lineWidth: 1)
                                        )
                                    }
                                    .buttonStyle(PressStyle())
                                    .disabled(!access.isReady || store.isBusy)
                                } else {
                                    Color.clear.aspectRatio(1, contentMode: .fit)
                                }
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            showFolderImporter = true
                        } label: {
                            SecondaryLabel(icon: "folder", title: "Import folder")
                        }
                        .buttonStyle(PressStyle())
                        .disabled(!access.isReady || store.isBusy)

                        Button {
                            store.clearSelection()
                        } label: {
                            SecondaryLabel(icon: "xmark.circle", title: "Clear picked")
                        }
                        .buttonStyle(PressStyle())
                        .disabled(store.selected.isEmpty || store.isBusy)
                    }

                    ActionButton(
                        title: store.isBusy ? "Working…" : "Apply keypad images",
                        icon: "paintbrush.fill",
                        tint: VColor.copper,
                        enabled: canEdit && !store.selected.isEmpty
                    ) {
                        store.apply()
                    }

                    Button {
                        showRestoreConfirm = true
                    } label: {
                        SecondaryLabel(icon: "arrow.uturn.backward", title: "Restore original keypad")
                    }
                    .buttonStyle(PressStyle())
                    .frame(maxWidth: .infinity)
                    .disabled(!canEdit || store.status.backupFiles == 0)
                    .opacity(!canEdit || store.status.backupFiles == 0 ? 0.38 : 1)

                    VStack(alignment: .leading, spacing: 5) {
                        ModHeaderText(text: "Tap any digit tile to choose a photo. Matching is anchored to TelephonyUI keypad names (keypad-N…, other-2-N--dark…, or N.png); all matching PNGs for that digit are replaced.")
                        Text("/var/mobile/Library/Caches/TelephonyUI-8…15")
                            .font(.vsMono(9.5))
                            .foregroundStyle(VColor.muted.opacity(0.75))
                            .textSelection(.enabled)
                    }
                    .padding(.top, 2)
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Passcode Theme")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear {
            if access.isReady { store.refresh() }
        }
        .onChange(of: access.isReady) { _, ready in
            if ready { store.refresh() }
        }
        .alert("Restore original keypad?", isPresented: $showRestoreConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Restore", role: .destructive) { store.restore() }
        } message: {
            Text("Writes every backed-up original PNG back into the TelephonyUI cache, replacing any themed digits. Respring to reload the stock keypad.")
        }
        .onChange(of: photoItem) { _, item in
            guard let item, let digit = pickerDigit else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    await MainActor.run {
                        store.setImage(digit: digit, data: data)
                        photoItem = nil
                        pickerDigit = nil
                    }
                } else {
                    await MainActor.run {
                        store.showError("Could not load that photo.")
                        photoItem = nil
                        pickerDigit = nil
                    }
                }
            }
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItem, matching: .images)
        .fileImporter(isPresented: $showFolderImporter,
                      allowedContentTypes: [.folder],
                      allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                store.importFolder(url)
            }
        }
    }
}
