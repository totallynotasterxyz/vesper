import AVFoundation
import Darwin
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Custom ringtone & alert-tone manager backed by `/private/var/mobile/Media/iTunes_Control/Ringtones`
/// and `Ringtones.plist`. Uses verified in-place file writes with backups in `Documents/ModBackups/Ringtones`.
struct RingtoneEntry: Identifiable, Hashable, Sendable {
    let id: String // filename (e.g. VS-1A2B3C4D.m4r)
    let name: String
    let path: String
    let durationMS: Int
    let byteCount: Int64
    let isVesperImported: Bool

    var durationText: String {
        let secs = Double(durationMS) / 1000.0
        return String(format: "%.1fs", secs)
    }
}

enum RingtoneManagerOps {
    static let tonesDir = "/private/var/mobile/Media/iTunes_Control/Ringtones"
    static let plistPath = "/private/var/mobile/Media/iTunes_Control/iTunes/Ringtones.plist"
    static let backupFolder = "Ringtones"
    static let maxAudioBytes = 20 * 1024 * 1024

    static func scan() -> (entries: [RingtoneEntry], backupExists: Bool, error: String?) {
        let hasBackup = TweakBackup.hasBackup(folder: backupFolder, target: plistPath)
        guard vesper_has_sandbox_access() else { return ([], hasBackup, nil) }

        var entries: [RingtoneEntry] = []
        var registered: [String: [String: Any]] = [:]
        if let read = PlistEdit.read(plistPath), read.exists,
           let map = read.dict["Ringtones"] as? [String: Any] {
            for (file, raw) in map {
                if let info = raw as? [String: Any] {
                    registered[file] = info
                }
            }
        }

        let fm = FileManager.default
        var files = (try? fm.contentsOfDirectory(atPath: tonesDir)) ?? []
        if files.isEmpty && fm.fileExists(atPath: tonesDir) {
            _ = FileTools.makeReadable([tonesDir])
            files = (try? fm.contentsOfDirectory(atPath: tonesDir)) ?? []
        }
        var seen = Set<String>()
        for file in files.sorted() where file.lowercased().hasSuffix(".m4r") || file.lowercased().hasSuffix(".m4a") {
            let full = (tonesDir as NSString).appendingPathComponent(file)
            var st = stat()
            guard lstat(full, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            seen.insert(file)
            let meta = registered[file]
            let displayName = (meta?["Name"] as? String) ?? (file as NSString).deletingPathExtension
            let dur = (meta?["Total Time"] as? NSNumber)?.intValue ?? 0
            entries.append(RingtoneEntry(
                id: file,
                name: displayName,
                path: full,
                durationMS: dur,
                byteCount: Int64(st.st_size),
                isVesperImported: file.hasPrefix("VS-")
            ))
        }
        return (entries.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }, hasBackup, nil)
    }

    static func importTone(data: Data, suggestedName: String) -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        guard !data.isEmpty, data.count <= maxAudioBytes else {
            return (false, "Audio file is empty or exceeds the 20 MB limit.")
        }
        let durationMS: Int
        do {
            let probe = try AVAudioPlayer(data: data)
            let secs = probe.duration
            guard secs.isFinite && secs > 0.05 else {
                return (false, "Could not determine audio duration; use an AAC .m4r or .m4a file.")
            }
            durationMS = Int((secs * 1000.0).rounded())
        } catch {
            return (false, "Unsupported audio format: \(error.localizedDescription)")
        }

        let fm = FileManager.default
        if !fm.fileExists(atPath: tonesDir) {
            if let dirErr = FileTools.ensureDirectory(URL(fileURLWithPath: tonesDir, isDirectory: true)) {
                return (false, "Could not create Ringtones folder: \(dirErr)")
            }
        }
        let plistParent = (plistPath as NSString).deletingLastPathComponent
        if !fm.fileExists(atPath: plistParent) {
            if let dirErr = FileTools.ensureDirectory(URL(fileURLWithPath: plistParent, isDirectory: true)) {
                return (false, "Could not create iTunes plist folder: \(dirErr)")
            }
        }

        guard let read = PlistEdit.read(plistPath) else {
            return (false, "Ringtones.plist exists but could not be parsed; nothing was changed.")
        }
        if let err = TweakBackup.ensureOriginal(folder: backupFolder, target: plistPath) {
            return (false, err)
        }
        NotificationCenter.default.post(name: .vesperBackupsDidChange, object: nil)

        let guid = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).uppercased()
        let fileName = "VS-\(String(guid.prefix(8))).m4r"
        let destPath = (tonesDir as NSString).appendingPathComponent(fileName)

        if let err = FileTools.overwriteInPlace(path: destPath, data: data, createIfMissing: true, mode: 0o644) {
            _ = FileTools.removeItem(atPath: destPath)
            return (false, "Could not write tone file: \(err)")
        }

        let cleanName = suggestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = cleanName.isEmpty ? "Vesper Tone" : String(cleanName.prefix(64))
        let tonesDict = (read.dict["Ringtones"] as? NSMutableDictionary) ?? NSMutableDictionary()
        tonesDict[fileName] = [
            "Name": title,
            "GUID": guid,
            "Total Time": NSNumber(value: durationMS),
            "Protected Content": NSNumber(value: false)
        ] as NSDictionary
        read.dict["Ringtones"] = tonesDict

        let format: PropertyListSerialization.PropertyListFormat = read.exists ? read.format : .xml
        let writeRes = PlistEdit.writeVerified(path: plistPath, dict: read.dict, format: format)
        guard writeRes.ok else {
            _ = FileTools.removeItem(atPath: destPath)
            return (false, "Could not register tone in Ringtones.plist: \(writeRes.message)")
        }
        VesperNotify.flushCfprefsd()
        PendingChange.post(subsystem: "Ringtones", kind: .appRelaunch)
        return (true, "Imported \"\(title)\" (\(String(format: "%.1fs", Double(durationMS) / 1000.0))). Reopen Settings → Sounds & Haptics to pick it.")
    }

    static func deleteTone(_ entry: RingtoneEntry) -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        guard !entry.id.contains("/"), !entry.id.contains("..") else {
            return (false, "Invalid tone filename.")
        }
        let targetFile = (tonesDir as NSString).appendingPathComponent(entry.id)
        if let read = PlistEdit.read(plistPath), read.exists,
           let tonesDict = read.dict["Ringtones"] as? NSMutableDictionary,
           tonesDict[entry.id] != nil {
            if let err = TweakBackup.ensureOriginal(folder: backupFolder, target: plistPath) {
                return (false, err)
            }
            tonesDict.removeObject(forKey: entry.id)
            read.dict["Ringtones"] = tonesDict
            let res = PlistEdit.writeVerified(path: plistPath, dict: read.dict, format: read.format)
            guard res.ok else { return (false, "Could not update Ringtones.plist: \(res.message)") }
        }
        if let err = FileTools.removeItem(atPath: targetFile) {
            return (false, "Updated Ringtones.plist, but could not remove file: \(err)")
        }
        VesperNotify.flushCfprefsd()
        PendingChange.post(subsystem: "Ringtones", kind: .appRelaunch)
        return (true, "Removed \"\(entry.name)\".")
    }

    static func restorePlistBackup() -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        let res = TweakBackup.restore(folder: backupFolder, target: plistPath)
        if res.ok {
            VesperNotify.flushCfprefsd()
            PendingChange.post(subsystem: "Ringtones", kind: .appRelaunch)
        }
        return res
    }
}

@MainActor
final class RingtoneManagerStore: ObservableObject {
    @Published private(set) var entries: [RingtoneEntry] = []
    @Published private(set) var backupExists = false
    @Published private(set) var isScanning = false
    @Published private(set) var isBusy = false
    @Published private(set) var playingID: String?
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false
    private var scanGeneration = 0
    private var player: AVAudioPlayer?

    func refresh() {
        guard !isBusy else { return }
        scanGeneration += 1
        let gen = scanGeneration
        isScanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let result = RingtoneManagerOps.scan()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isBusy, self.scanGeneration == gen else { return }
                self.entries = result.entries
                self.backupExists = result.backupExists
                self.isScanning = false
            }
        }
    }

    func togglePreview(_ entry: RingtoneEntry) {
        if playingID == entry.id {
            stopPreview()
            return
        }
        stopPreview()
        let path = entry.path
        let id = entry.id
        DispatchQueue.global(qos: .userInitiated).async {
            let data = FileTools.readData(path)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard let data else {
                    self.banner = "Could not read tone file for preview."
                    self.bannerIsError = true
                    return
                }
                do {
                    try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
                    try AVAudioSession.sharedInstance().setActive(true)
                    let audio = try AVAudioPlayer(data: data)
                    audio.play()
                    self.player = audio
                    self.playingID = id
                } catch {
                    self.banner = "Preview failed: \(error.localizedDescription)"
                    self.bannerIsError = true
                }
            }
        }
    }

    func stopPreview() {
        player?.stop()
        player = nil
        playingID = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func importFile(url: URL) {
        guard !isBusy else { return }
        stopPreview()
        scanGeneration += 1
        isBusy = true
        banner = nil
        let suggested = url.deletingPathExtension().lastPathComponent
        DispatchQueue.global(qos: .userInitiated).async {
            let scoped = url.startAccessingSecurityScopedResource()
            let data = try? Data(contentsOf: url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            let result: (ok: Bool, message: String)
            if let data {
                result = RingtoneManagerOps.importTone(data: data, suggestedName: suggested)
            } else {
                result = (false, "Could not read the selected audio file.")
            }
            let scan = RingtoneManagerOps.scan()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.banner = result.message
                self.bannerIsError = !result.ok
                self.entries = scan.entries
                self.backupExists = scan.backupExists
                UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
            }
        }
    }

    func delete(_ entry: RingtoneEntry) {
        guard !isBusy else { return }
        if playingID == entry.id { stopPreview() }
        scanGeneration += 1
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = RingtoneManagerOps.deleteTone(entry)
            let scan = RingtoneManagerOps.scan()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.banner = result.message
                self.bannerIsError = !result.ok
                self.entries = scan.entries
                self.backupExists = scan.backupExists
                UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
            }
        }
    }

    func restoreBackup() {
        guard !isBusy else { return }
        stopPreview()
        scanGeneration += 1
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = RingtoneManagerOps.restorePlistBackup()
            let scan = RingtoneManagerOps.scan()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.banner = result.message
                self.bannerIsError = !result.ok
                self.entries = scan.entries
                self.backupExists = scan.backupExists
                UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
            }
        }
    }

    func showError(_ message: String) {
        banner = message
        bannerIsError = true
    }
}

struct RingtoneManagerView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var store: RingtoneManagerStore
    @State private var showImporter = false
    @State private var pendingDelete: RingtoneEntry?
    @State private var showRestoreConfirm = false

    private var canEdit: Bool { access.isReady && !store.isBusy }

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Ringtones")
                        .font(.system(size: 28, weight: .semibold, design: .default))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "Import custom AAC .m4r or .m4a tones from Files directly into iOS's ringtone library. Originals of Ringtones.plist are backed up in Documents/ModBackups/Ringtones.")

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first. Media/iTunes_Control/Ringtones is outside the sandbox until then.")
                    }

                    ModBanner(message: store.banner, isError: store.bannerIsError)

                    VStack(spacing: 9) {
                        KeyRow(label: "TONES", value: !access.isReady ? "Locked" : (store.isScanning ? "Scanning…" : "\(store.entries.count) installed"))
                        KeyRow(label: "BACKUP", value: store.backupExists ? "Ringtones.plist saved" : "None yet",
                               tint: store.backupExists ? VColor.signal : VColor.muted)
                    }
                    .panel(padding: 14)

                    ActionButton(title: store.isBusy ? "Importing…" : "Import .m4r / .m4a tone",
                                 icon: "waveform.badge.plus",
                                 tint: VColor.copper,
                                 enabled: canEdit) {
                        showImporter = true
                    }

                    if access.isReady && !store.isScanning && store.entries.isEmpty {
                        InsetNote(icon: "music.note", tint: VColor.info,
                                  text: "No custom ringtones are installed yet. Tap Import to add an .m4r or .m4a clip (under 40 seconds recommended).")
                    }

                    ForEach(store.entries) { entry in
                        HStack(spacing: 10) {
                            Button {
                                store.togglePreview(entry)
                            } label: {
                                ZStack {
                                    Circle().fill(VColor.raised)
                                    Image(systemName: store.playingID == entry.id ? "stop.fill" : "play.fill")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(VColor.copper)
                                }
                                .frame(width: 36, height: 36)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(store.playingID == entry.id ? "Stop \(entry.name)" : "Play \(entry.name)")

                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name)
                                    .font(.system(size: 14, weight: .semibold, design: .default))
                                    .foregroundStyle(VColor.text)
                                    .lineLimit(1)
                                Text("\(entry.id) · \(entry.durationMS > 0 ? entry.durationText + " · " : "")\(ByteCountFormatter.string(fromByteCount: entry.byteCount, countStyle: .file))")
                                    .font(.vsMono(9.5))
                                    .foregroundStyle(VColor.muted)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Button {
                                pendingDelete = entry
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(VColor.danger)
                                    .frame(width: 38, height: 38)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!canEdit)
                            .opacity(canEdit ? 1 : 0.38)
                            .accessibilityLabel("Delete \(entry.name)")
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(VColor.panel))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
                    }

                    Button {
                        showRestoreConfirm = true
                    } label: {
                        SecondaryLabel(icon: "arrow.uturn.backward", title: "Restore original Ringtones.plist")
                    }
                    .buttonStyle(PressStyle())
                    .disabled(!canEdit || !store.backupExists)
                    .opacity(!canEdit || !store.backupExists ? 0.38 : 1)

                    Text(RingtoneManagerOps.tonesDir)
                        .font(.vsMono(9.5))
                        .foregroundStyle(VColor.muted.opacity(0.85))
                        .textSelection(.enabled)
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Ringtones")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear { store.refresh() }
        .onDisappear { store.stopPreview() }
        .onChange(of: access.isReady) { _, _ in store.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .vesperBackupsDidChange)) { _ in store.refresh() }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [UTType.mpeg4Audio, UTType.audio],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { store.importFile(url: url) }
            case .failure(let error):
                store.showError("Could not open audio file: \(error.localizedDescription)")
            }
        }
        .alert("Delete ringtone?", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )) {
            Button("Cancel", role: .cancel) { pendingDelete = nil }
            Button("Delete", role: .destructive) {
                if let entry = pendingDelete { store.delete(entry) }
                pendingDelete = nil
            }
        } message: {
            Text("Removes \(pendingDelete?.name ?? "this tone") from iTunes_Control/Ringtones and Ringtones.plist.")
        }
        .alert("Restore original Ringtones.plist?", isPresented: $showRestoreConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Restore", role: .destructive) { store.restoreBackup() }
        } message: {
            Text("Restores the backed-up Ringtones.plist from Documents/ModBackups/Ringtones.")
        }
    }
}
