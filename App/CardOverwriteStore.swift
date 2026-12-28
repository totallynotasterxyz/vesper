import Foundation
import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

/// Wallet pass card artwork and card-number suffix editor.
///
/// Everything lives under /var/mobile/Library/Passes, which is owned by mobile.
/// Edits use ordinary in-place file writes with originals backed up inside the
/// app container, so no kernel memory writes are involved.
enum CardOverwriteOps {
    static let cardFiles = [
        "cardBackground@3x.png", "cardBackground@2x.png", "cardBackground.png",
        "cardBackgroundCombined@3x.png", "cardBackgroundCombined@2x.png", "cardBackgroundCombined.png",
        "cardBackgroundCombined-watch@3x.png", "cardBackgroundCombined-watch@2x.png", "cardBackgroundCombined-watch.png"
    ]

    static let scanRoots = [
        "/var/mobile/Library/Passes/Cards",
        "/private/var/mobile/Library/Passes/Cards",
        "/var/mobile/Library/Passes/Passes/Cards",
        "/private/var/mobile/Library/Passes/Passes/Cards"
    ]

    static func backupDirectory() -> URL {
        FileTools.backupFolder(for: "CardOverwrite")
    }

    static func mapURL(_ name: String) -> URL {
        backupDirectory().appendingPathComponent(name)
    }

    static func loadMap(_ name: String) -> [String: String] {
        guard let data = try? Data(contentsOf: mapURL(name)),
              let dict = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil
              ) as? [String: String] else { return [:] }
        return dict
    }

    static func saveMap(_ map: [String: String], name: String) -> String? {
        if let error = FileTools.ensureDirectory(backupDirectory()) { return error }
        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: map, format: .binary, options: 0
        ) else { return "Could not encode the backup map." }
        let url = mapURL(name)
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

    static func backupIfNeeded(target: String, mapName: String) -> Bool {
        guard FileTools.ensureDirectory(backupDirectory()) == nil else { return false }
        var map = loadMap(mapName)
        let file = backupFileName(for: target)
        let url = backupDirectory().appendingPathComponent(file)
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.fileExists(atPath: target) else { return true }
            guard let data = FileTools.readData(target) else { return false }
            if let error = FileTools.overwriteInPlace(path: url.path, data: data,
                                                      createIfMissing: true, mode: 0o600) {
                _ = error
                return false
            }
            guard FileTools.readData(url.path) == data else { return false }
        }
        guard map[target] != file else { return true }
        map[target] = file
        return saveMap(map, name: mapName) == nil
    }

    static func pathVariants(for path: String) -> [String] {
        var variants = [path]
        if path.hasPrefix("/private/var/") {
            variants.append(String(path.dropFirst("/private".count)))
        } else if path.hasPrefix("/var/") {
            variants.append("/private" + path)
        }
        var seen = Set<String>()
        return variants.filter { seen.insert($0).inserted }
    }

    static func listdir(_ path: String) -> [String] {
        for variant in pathVariants(for: path) {
            if let entries = try? FileManager.default.contentsOfDirectory(atPath: variant) {
                return entries
            }
        }
        return []
    }

    static func join(_ parent: String, _ child: String) -> String {
        parent.hasSuffix("/") ? parent + child : parent + "/" + child
    }

    static func collectBundles(in root: String) -> [WalletCard] {
        let entries = listdir(root)
        guard !entries.isEmpty else { return [] }
        var cards: [WalletCard] = []
        var seen = Set<String>()
        for entry in entries where entry != "." && entry != ".." {
            let dir = join(root, entry)
            if let bg = backgroundFile(in: dir) {
                if seen.insert(dir).inserted {
                    cards.append(WalletCard(id: dir, dirPath: dir, bundleName: entry,
                                            backgroundName: bg, imagePath: join(dir, bg)))
                }
                continue
            }
            for nested in listdir(dir) where nested != "." && nested != ".." {
                let nestedDir = join(dir, nested)
                if let bg = backgroundFile(in: nestedDir), seen.insert(nestedDir).inserted {
                    cards.append(WalletCard(id: nestedDir, dirPath: nestedDir,
                                            bundleName: "\(entry)/\(nested)",
                                            backgroundName: bg,
                                            imagePath: join(nestedDir, bg)))
                }
            }
        }
        return cards
    }

    static func backgroundFile(in dir: String) -> String? {
        let files = Set(listdir(dir))
        guard !files.isEmpty else { return nil }
        for name in cardFiles where files.contains(name) { return name }
        return nil
    }

    static func scan() -> [WalletCard] {
        for root in scanRoots {
            let cards = collectBundles(in: root)
            if !cards.isEmpty { return cards }
        }
        let containers = ["/var/mobile/Library/Passes", "/private/var/mobile/Library/Passes"]
        for container in containers {
            let top = listdir(container)
            for primary in ["Cards", "Passes", "Wallet"] where top.contains(primary) {
                let candidate = join(container, primary)
                let cards = collectBundles(in: candidate)
                if !cards.isEmpty { return cards }
                let nested = collectBundles(in: join(candidate, "Cards"))
                if !nested.isEmpty { return nested }
            }
        }
        return []
    }

    static func passJSONPath(for card: WalletCard) -> String {
        join(card.dirPath, "pass.json")
    }

    static func cachePath(for card: WalletCard) -> String {
        let dir = card.dirPath
        if dir.lowercased().hasSuffix(".pkpass") {
            return (dir as NSString).deletingPathExtension + ".cache"
        }
        return dir + ".cache"
    }

    /// Remove Wallet's cached card preview. The cache can be a directory, a
    /// file or a symlink, so lstat it and unlink whatever is there.
    @discardableResult
    static func clearCache(for card: WalletCard) -> String? {
        let path = cachePath(for: card)
        var st = stat()
        if lstat(path, &st) != 0 {
            return errno == ENOENT ? nil : String(cString: strerror(errno))
        }
        return FileTools.removeItem(atPath: path)
    }

    static func readSuffix(for card: WalletCard) -> String? {
        guard let data = FileTools.readData(passJSONPath(for: card)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let suffix = json["primaryAccountSuffix"] as? String else { return nil }
        return suffix
    }

    static func encodeCardImage(_ data: Data) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        return image.pngData()
    }
}

struct WalletCard: Identifiable, Hashable, Sendable {
    let id: String
    let dirPath: String
    let bundleName: String
    let backgroundName: String
    let imagePath: String
}

struct CardPreview: Equatable, Sendable {
    var imageData: Data?
    var suffix: String?
}

struct CardOverwriteStatus: Equatable {
    var scanned = false
    var cards: [WalletCard] = []
    var backupImages = 0
    var backupPassJSON = 0
    var imageBackups: Set<String> = []
    var passJSONBackups: Set<String> = []
    var previews: [String: CardPreview] = [:]

    var protectedCount: Int { backupImages + backupPassJSON }
}

@MainActor
final class CardOverwriteStore: ObservableObject {
    @Published private(set) var status = CardOverwriteStatus()
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false
    private var scanGeneration = 0

    func refresh() {
        scanGeneration += 1
        let generation = scanGeneration
        let ready = accessReady
        DispatchQueue.global(qos: .userInitiated).async {
            var st = CardOverwriteStatus()
            st.scanned = true
            let imgMap = CardOverwriteOps.loadMap("images.plist")
            let jsonMap = CardOverwriteOps.loadMap("passjson.plist")
            st.backupImages = imgMap.count
            st.backupPassJSON = jsonMap.count
            st.imageBackups = Set(imgMap.keys)
            st.passJSONBackups = Set(jsonMap.keys)
            if ready {
                let cards = CardOverwriteOps.scan()
                st.cards = cards
                var previews: [String: CardPreview] = [:]
                for card in cards {
                    previews[card.id] = CardPreview(
                        imageData: FileTools.readData(card.imagePath),
                        suffix: CardOverwriteOps.readSuffix(for: card)
                    )
                }
                st.previews = previews
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scanGeneration == generation else { return }
                self.status = st
            }
        }
    }

    private var accessReady: Bool {
        vesper_has_sandbox_access()
    }

    func replaceImage(card: WalletCard, sourceData: Data) {
        guard !isBusy else { return }
        guard let png = CardOverwriteOps.encodeCardImage(sourceData) else {
            banner = "That file is not a readable image."
            bannerIsError = true
            return
        }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = CardOverwriteOps.performReplaceImage(card: card, png: png)
            DispatchQueue.main.async { [weak self] in
                self?.finish(result)
            }
        }
    }

    func restoreImage(card: WalletCard) {
        guard !isBusy else { return }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = CardOverwriteOps.performRestoreImage(card: card)
            DispatchQueue.main.async { [weak self] in
                self?.finish(result)
            }
        }
    }

    func updateSuffix(card: WalletCard, suffix: String) {
        guard !isBusy else { return }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = CardOverwriteOps.performUpdateSuffix(card: card, suffix: suffix)
            DispatchQueue.main.async { [weak self] in
                self?.finish(result)
            }
        }
    }

    func restorePassJSON(card: WalletCard) {
        guard !isBusy else { return }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = CardOverwriteOps.performRestorePassJSON(card: card)
            DispatchQueue.main.async { [weak self] in
                self?.finish(result)
            }
        }
    }

    func showError(_ message: String) {
        banner = message
        bannerIsError = true
    }

    private func finish(_ result: CardOperationResult) {
        isBusy = false
        banner = result.message
        bannerIsError = !result.ok
        refresh()
    }
}

struct CardOperationResult {
    let ok: Bool
    let message: String
}

extension CardOverwriteOps {
    static func performReplaceImage(card: WalletCard, png: Data) -> CardOperationResult {
        guard vesper_has_sandbox_access() else {
            return CardOperationResult(ok: false, message: "Prepare access first — Wallet cards are hidden from the sandbox.")
        }
        guard FileManager.default.fileExists(atPath: card.imagePath) else {
            return CardOperationResult(ok: false, message: "Card image disappeared: \(card.imagePath)")
        }
        guard backupIfNeeded(target: card.imagePath, mapName: "images.plist") else {
            return CardOperationResult(ok: false, message: "Could not back up the card image; nothing was changed.")
        }
        let original = FileTools.readData(card.imagePath)
        if let error = FileTools.overwriteInPlace(path: card.imagePath, data: png) {
            if let original { _ = FileTools.overwriteInPlace(path: card.imagePath, data: original) }
            return CardOperationResult(ok: false, message: "Write failed: \(error)")
        }
        guard FileTools.readData(card.imagePath) == png else {
            if let original { _ = FileTools.overwriteInPlace(path: card.imagePath, data: original) }
            return CardOperationResult(ok: false, message: "Read-back did not verify; original restored.")
        }
        let cacheNote = clearCache(for: card).map { " Cache cleanup failed: \($0)." } ?? ""
        return CardOperationResult(ok: true, message: "Card image replaced. Close Wallet or reboot if the old artwork is cached.\(cacheNote)")
    }

    static func performRestoreImage(card: WalletCard) -> CardOperationResult {
        guard vesper_has_sandbox_access() else {
            return CardOperationResult(ok: false, message: "Prepare access first — Wallet cards are hidden from the sandbox.")
        }
        let map = loadMap("images.plist")
        guard let file = map[card.imagePath] else {
            return CardOperationResult(ok: false, message: "No original backup exists for this card image.")
        }
        let url = backupDirectory().appendingPathComponent(file)
        guard let data = FileTools.readData(url.path) else {
            return CardOperationResult(ok: false, message: "The original backup file is missing.")
        }
        if let error = FileTools.overwriteInPlace(path: card.imagePath, data: data) {
            return CardOperationResult(ok: false, message: "Restore failed: \(error)")
        }
        guard FileTools.readData(card.imagePath) == data else {
            return CardOperationResult(ok: false, message: "Restore read-back did not verify.")
        }
        clearCache(for: card)
        return CardOperationResult(ok: true, message: "Original card image restored.")
    }

    static func performUpdateSuffix(card: WalletCard, suffix: String) -> CardOperationResult {
        guard vesper_has_sandbox_access() else {
            return CardOperationResult(ok: false, message: "Prepare access first — Wallet cards are hidden from the sandbox.")
        }
        let target = passJSONPath(for: card)
        guard let data = FileTools.readData(target),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return CardOperationResult(ok: false, message: "Could not read pass.json for this card.")
        }
        guard backupIfNeeded(target: target, mapName: "passjson.plist") else {
            return CardOperationResult(ok: false, message: "Could not back up pass.json; nothing was changed.")
        }
        let trimmed = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            json.removeValue(forKey: "primaryAccountSuffix")
        } else {
            json["primaryAccountSuffix"] = trimmed
        }
        guard let encoded = try? JSONSerialization.data(withJSONObject: json,
                                                         options: [.prettyPrinted, .sortedKeys]) else {
            return CardOperationResult(ok: false, message: "Could not encode pass.json.")
        }
        if let error = FileTools.overwriteInPlace(path: target, data: encoded) {
            _ = FileTools.overwriteInPlace(path: target, data: data)
            return CardOperationResult(ok: false, message: "Write failed: \(error)")
        }
        guard FileTools.readData(target) == encoded else {
            _ = FileTools.overwriteInPlace(path: target, data: data)
            return CardOperationResult(ok: false, message: "Read-back did not verify; pass.json restored.")
        }
        clearCache(for: card)
        return CardOperationResult(ok: true, message: trimmed.isEmpty
            ? "Removed the card number suffix."
            : "Card number suffix updated to \(trimmed).")
    }

    static func performRestorePassJSON(card: WalletCard) -> CardOperationResult {
        guard vesper_has_sandbox_access() else {
            return CardOperationResult(ok: false, message: "Prepare access first — Wallet cards are hidden from the sandbox.")
        }
        let target = passJSONPath(for: card)
        let map = loadMap("passjson.plist")
        guard let file = map[target] else {
            return CardOperationResult(ok: false, message: "No pass.json backup exists for this card.")
        }
        let url = backupDirectory().appendingPathComponent(file)
        guard let data = FileTools.readData(url.path) else {
            return CardOperationResult(ok: false, message: "The pass.json backup file is missing.")
        }
        if let error = FileTools.overwriteInPlace(path: target, data: data) {
            return CardOperationResult(ok: false, message: "Restore failed: \(error)")
        }
        guard FileTools.readData(target) == data else {
            return CardOperationResult(ok: false, message: "Restore read-back did not verify.")
        }
        clearCache(for: card)
        return CardOperationResult(ok: true, message: "Original pass.json restored.")
    }
}

// MARK: - View

struct CardOverwriteView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var store: CardOverwriteStore
    @State private var pendingCard: WalletCard?
    @State private var pendingRestoreCard: WalletCard?
    @State private var pendingNumberCard: WalletCard?
    @State private var numberInput = ""
    @State private var showPhotoPicker = false
    @State private var photoItem: PhotosPickerItem?
    @State private var showFilePicker = false
    @State private var showRestoreConfirm = false

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Card Overwrite")
                        .font(.system(size: 28, weight: .semibold, design: .serif))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "Replace Wallet card artwork and edit the card-number suffix in pass.json. Originals are copied to Documents/ModBackups/CardOverwrite before the first change; cached Wallet previews are cleared after each edit.")

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first. Wallet card bundles are hidden from the sandbox until then.")
                    }

                    ModBanner(message: store.banner, isError: store.bannerIsError)

                    VStack(spacing: 9) {
                        KeyRow(label: "CARDS", value: !access.isReady ? "Locked" : (store.status.scanned ? "\(store.status.cards.count) found" : "Scanning…"))
                        KeyRow(label: "BACKUPS", value: "\(store.status.backupImages) image(s) · \(store.status.backupPassJSON) pass.json",
                               tint: (store.status.backupImages + store.status.backupPassJSON) > 0 ? VColor.signal : VColor.muted)
                    }
                    .panel(padding: 14)

                    if store.status.cards.isEmpty && store.status.scanned && access.isReady {
                        InsetNote(icon: "creditcard", tint: VColor.info,
                                  text: "No Wallet card bundles were found under /var/mobile/Library/Passes/Cards.")
                    }

                    ForEach(store.status.cards) { card in
                        cardPanel(card)
                    }

                    ActionButton(title: store.isBusy ? "Working…" : "Rescan cards",
                                 icon: "arrow.clockwise",
                                 tint: VColor.raised,
                                 filled: false,
                                 enabled: access.isReady && !store.isBusy) {
                        store.refresh()
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        ModHeaderText(text: "Images are encoded to PNG and overwrite the existing cardBackground PNG in place. Edits can be regenerated by Wallet when the pass updates, so replace the pass.pkpass or reapply if the artwork reverts.")
                        Text("/var/mobile/Library/Passes/Cards")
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
        .navigationTitle("Card Overwrite")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear {
            if access.isReady { store.refresh() }
        }
        .onChange(of: access.isReady) { _, ready in
            if ready { store.refresh() }
        }
        .sheet(item: $pendingNumberCard) { card in
            CardNumberSheet(card: card, initial: store.status.previews[card.id]?.suffix ?? "") { value in
                store.updateSuffix(card: card, suffix: value)
            } onRestore: {
                store.restorePassJSON(card: card)
            }
        }
        .onChange(of: photoItem) { _, item in
            guard let item, let card = pendingCard else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    await MainActor.run {
                        store.replaceImage(card: card, sourceData: data)
                        photoItem = nil
                        pendingCard = nil
                    }
                } else {
                    await MainActor.run {
                        store.showError("Could not load that photo.")
                        photoItem = nil
                        pendingCard = nil
                    }
                }
            }
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItem, matching: .images)
        .fileImporter(isPresented: $showFilePicker,
                      allowedContentTypes: [.image],
                      allowsMultipleSelection: false) { result in
            guard let card = pendingCard else { return }
            if case .success(let urls) = result, let url = urls.first {
                let scoped = url.startAccessingSecurityScopedResource()
                let data = try? Data(contentsOf: url)
                if scoped { url.stopAccessingSecurityScopedResource() }
                if let data {
                    store.replaceImage(card: card, sourceData: data)
                } else {
                    store.showError("Could not read that image file.")
                }
            }
            pendingCard = nil
        }
        .alert("Restore original card image?", isPresented: $showRestoreConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Restore", role: .destructive) {
                if let card = pendingRestoreCard { store.restoreImage(card: card) }
                pendingRestoreCard = nil
            }
        } message: {
            Text("Writes the backed-up original PNG back and clears the cached Wallet preview.")
        }
    }

    @ViewBuilder
    private func cardPanel(_ card: WalletCard) -> some View {
        let dbg = store.status.imageBackups.contains(card.imagePath)
        let preview = store.status.previews[card.id]
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Group {
                    if let data = preview?.imageData, let image = UIImage(data: data) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: "creditcard.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(VColor.muted)
                    }
                }
                .frame(width: 112, height: 70)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .background(VColor.inset)

                VStack(alignment: .leading, spacing: 3) {
                    Text(card.bundleName)
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(VColor.text)
                    Text(card.backgroundName)
                        .font(.vsMono(10))
                        .foregroundStyle(VColor.muted)
                    if let suffix = preview?.suffix {
                        Text("suffix \(suffix)")
                            .font(.vsMono(10))
                            .foregroundStyle(VColor.copper)
                    }
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                Button {
                    pendingCard = card
                    showPhotoPicker = true
                } label: {
                    SecondaryLabel(icon: "photo", title: "Photos")
                }
                .buttonStyle(PressStyle())
                Button {
                    pendingCard = card
                    showFilePicker = true
                } label: {
                    SecondaryLabel(icon: "folder", title: "Files")
                }
                .buttonStyle(PressStyle())
            }

            HStack(spacing: 8) {
                Button {
                    pendingNumberCard = card
                } label: {
                    SecondaryLabel(icon: "number", title: "Card number")
                }
                .buttonStyle(PressStyle())
                Button {
                    pendingRestoreCard = card
                    showRestoreConfirm = true
                } label: {
                    SecondaryLabel(icon: "arrow.uturn.backward", title: "Restore image")
                }
                .buttonStyle(PressStyle())
                .disabled(!dbg)
                .opacity(dbg ? 1 : 0.38)
            }

            Text(card.imagePath)
                .font(.vsMono(9))
                .foregroundStyle(VColor.muted.opacity(0.7))
                .lineLimit(2)
                .textSelection(.enabled)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(VColor.panel))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
        .disabled(!access.isReady || store.isBusy)
        .opacity(!access.isReady || store.isBusy ? 0.6 : 1)
    }
}

private struct CardNumberSheet: View {
    let card: WalletCard
    let initial: String
    let onSave: (String) -> Void
    let onRestore: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var value = ""
    @State private var showRestoreConfirm = false

    var body: some View {
        NavigationStack {
            ZStack {
                VBackground()
                VStack(alignment: .leading, spacing: 14) {
                    Text("Card number suffix")
                        .font(.system(size: 24, weight: .semibold, design: .serif))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "Edits primaryAccountSuffix in pass.json. Leave empty to remove the suffix (for example the last four digits shown on the pass).")
                    TextField("Last 4 digits", text: $value)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.numbersAndPunctuation)
                        .font(.vsMono(16))
                        .foregroundStyle(VColor.text)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(VColor.inset))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
                    ActionButton(title: "Save suffix", icon: "checkmark.circle.fill") {
                        onSave(value)
                        dismiss()
                    }
                    Button {
                        showRestoreConfirm = true
                    } label: {
                        SecondaryLabel(icon: "arrow.uturn.backward", title: "Restore original pass.json")
                    }
                    .buttonStyle(PressStyle())
                    .alert("Restore original pass.json?", isPresented: $showRestoreConfirm) {
                        Button("Cancel", role: .cancel) {}
                        Button("Restore", role: .destructive) {
                            onRestore()
                            dismiss()
                        }
                    } message: {
                        Text("Writes the backed-up pass.json back over this card's current pass.json and clears the cached Wallet preview.")
                    }
                    Spacer(minLength: 0)
                    Text(card.dirPath)
                        .font(.vsMono(9))
                        .foregroundStyle(VColor.muted.opacity(0.7))
                }
                .padding(VMetric.gutter)
            }
            .navigationTitle("Card number")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(VColor.copper)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { value = initial }
    }
}
