import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Portable configuration preset capturing Vesper preference toggles,
/// launchd daemon groups, and Lock Screen idle floor.
struct VesperPreset: Codable, Identifiable, Hashable, Sendable {
    var formatVersion: Int = 1
    var id: String
    var name: String
    var summary: String
    /// Map of `PrefFileDef.id` -> (`PrefToggleDef.id` -> desired Bool)
    var prefs: [String: [String: Bool]] = [:]
    /// List of `DaemonGroup.id` values to disable
    var disabledDaemonGroups: [String] = []
    /// Optional Lock Screen idle floor in seconds (nil = unchanged)
    var lockScreenSeconds: Int64? = nil

    var totalToggleCount: Int {
        prefs.values.reduce(0) { $0 + $1.count }
    }
}

enum ModPresetsOps {
    static let builtIn: [VesperPreset] = [
        VesperPreset(
            id: "clean-ui",
            name: "Clean UI",
            summary: "Removes breadcrumbs, hides low-power alerts and Clock seconds hand, turns off Liquid Glass specular motion, and disables Tips & Setup Suggestions.",
            prefs: [
                "global": [
                    "SBDisableSpecularEverywhereUsingLSSAssertion": true,
                    "SBDisableClockIconSecondsHand": true
                ],
                "springboard": [
                    "SBNeverBreadcrumb": true,
                    "SBHideLowPowerAlerts": true
                ]
            ],
            disabledDaemonGroups: ["tips", "followup"],
            lockScreenSeconds: nil
        ),
        VesperPreset(
            id: "minimal-telemetry",
            name: "Minimal Telemetry & Updates",
            summary: "Disables OTA Software Updates, Usage Tracking, Tips, Setup Suggestions, and Diagnostics daemons in launchd's disabled.plist.",
            prefs: [:],
            disabledDaemonGroups: ["ota", "usage", "tips", "followup", "diagnostics"],
            lockScreenSeconds: nil
        ),
        VesperPreset(
            id: "dev-diagnostics",
            name: "Developer Diagnostics",
            summary: "Enables status-bar build version, Metal HUD, App Store & Notes debug menus, Safari WebKit developer extras, and SpringBoard auth debug UI.",
            prefs: [
                "global": [
                    "UIStatusBarShowBuildVersion": true,
                    "MetalForceHudEnabled": true
                ],
                "springboard": [
                    "SBShowAuthenticationEngineeringUI": true
                ],
                "appstore": [
                    "debugGestureEnabled": true
                ],
                "notes": [
                    "DebugModeEnabled": true
                ],
                "safari": [
                    "WebKitDeveloperExtrasEnabledPreferenceKey": true,
                    "DebugMenuEnabled": true
                ]
            ],
            disabledDaemonGroups: [],
            lockScreenSeconds: nil
        )
    ]

    /// Capture currently enabled UI preference toggles, disabled daemon groups,
    /// and Lock Screen duration into a portable preset JSON string.
    static func exportCurrentJSON() -> String {
        var prefsMap: [String: [String: Bool]] = [:]
        if vesper_has_sandbox_access() {
            for def in PrefFiles.uiFiles {
                guard let parsed = FileTools.readMutablePlist(def.path) else { continue }
                let values = PrefsOps.readValues(for: def, container: parsed.dict)
                let active = values.filter { $0.value }
                if !active.isEmpty {
                    prefsMap[def.id] = active
                }
            }
        }
        let readLaunchd = LaunchdOps.readDisabled()
        var disabledGroups: [String] = []
        if readLaunchd.ok {
            for group in DaemonCatalog.groups {
                if group.labels.allSatisfy({ LaunchdOps.isDisabled($0, in: readLaunchd.dict) }) {
                    disabledGroups.append(group.id)
                }
            }
        }
        let lockSecs = LockScreenDurationOps.current()
        let preset = VesperPreset(
            id: "export-\(FileTools.stamp())",
            name: "Vesper Snapshot (\(FileTools.stamp()))",
            summary: "Exported from \(AccessModel.appVersion)",
            prefs: prefsMap,
            disabledDaemonGroups: disabledGroups,
            lockScreenSeconds: lockSecs > 0 ? lockSecs : nil
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(preset),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    static func parsePreset(from data: Data) -> (preset: VesperPreset?, error: String?) {
        guard !data.isEmpty, data.count <= 1_048_576 else {
            return (nil, "Preset file is empty or too large.")
        }
        do {
            let decoded = try JSONDecoder().decode(VesperPreset.self, from: data)
            guard decoded.formatVersion == 1 else {
                return (nil, "Unsupported preset format version \(decoded.formatVersion).")
            }
            // Reject risky MobileGestalt keys from untrusted external presets.
            if decoded.prefs[PrefFiles.mobileGestalt.id] != nil {
                return (nil, "Presets cannot modify MobileGestalt directly; apply Gestalt toggles manually.")
            }
            return (decoded, nil)
        } catch {
            return (nil, "Invalid preset JSON: \(error.localizedDescription)")
        }
    }

    static func apply(_ preset: VesperPreset) -> (ok: Bool, message: String) {
        guard vesper_has_sandbox_access() else { return (false, "Prepare access first.") }
        var succeeded: [String] = []
        var failed: [String] = []

        for fileID in preset.prefs.keys.sorted() {
            guard fileID != PrefFiles.mobileGestalt.id,
                  let def = PrefFiles.byID[fileID],
                  let changes = preset.prefs[fileID], !changes.isEmpty else { continue }
            let res = PrefsStore.applyBatch(def: def, changes: changes)
            if res.ok { succeeded.append(def.title) } else { failed.append(res.message) }
        }

        if !preset.disabledDaemonGroups.isEmpty {
            let groupByID = Dictionary(uniqueKeysWithValues: DaemonCatalog.groups.map { ($0.id, $0) })
            var labels: [String] = []
            for gid in preset.disabledDaemonGroups {
                if let g = groupByID[gid] { labels.append(contentsOf: g.labels) }
            }
            if !labels.isEmpty {
                let res = LaunchdOps.applyLabels(Array(Set(labels)).sorted(), disabled: true)
                if res.ok {
                    succeeded.append("Launchd (\(preset.disabledDaemonGroups.count) group(s))")
                    PendingChange.post(subsystem: "Launchd", kind: .reboot)
                } else {
                    failed.append("Launchd: \(res.message)")
                }
            }
        }

        if let secs = preset.lockScreenSeconds, secs >= 1 && secs <= 86_400 {
            let res = LockScreenDurationOps.apply(seconds: secs)
            if res.ok {
                succeeded.append("Lock Screen (\(secs)s)")
                PendingChange.post(subsystem: "Lock Screen", kind: .respring)
            } else {
                failed.append("Lock Screen: \(res.message)")
            }
        }

        if succeeded.isEmpty && failed.isEmpty {
            return (false, "Preset contained no applicable changes.")
        }
        if failed.isEmpty {
            return (true, "Applied \"\(preset.name)\" (\(succeeded.joined(separator: ", "))). Reboot to load all changes.")
        }
        return (false, "Applied \(succeeded.count), failed \(failed.count): \(failed.prefix(2).joined(separator: "; "))")
    }
}

@MainActor
final class ModPresetsStore: ObservableObject {
    @Published private(set) var exportedJSON = ""
    @Published private(set) var isBusy = false
    @Published private(set) var banner: String?
    @Published private(set) var bannerIsError = false
    @Published var importedPreset: VesperPreset?

    func refreshExport() {
        DispatchQueue.global(qos: .userInitiated).async {
            let json = ModPresetsOps.exportCurrentJSON()
            DispatchQueue.main.async { [weak self] in
                self?.exportedJSON = json
            }
        }
    }

    func loadImport(url: URL) {
        DispatchQueue.global(qos: .userInitiated).async {
            let scoped = url.startAccessingSecurityScopedResource()
            let data = try? Data(contentsOf: url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            let parsed: (preset: VesperPreset?, error: String?)
            if let data {
                parsed = ModPresetsOps.parsePreset(from: data)
            } else {
                parsed = (nil, "Could not read the selected preset file.")
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let preset = parsed.preset {
                    self.importedPreset = preset
                    self.banner = nil
                } else {
                    self.banner = parsed.error ?? "Invalid preset."
                    self.bannerIsError = true
                }
            }
        }
    }

    func apply(_ preset: VesperPreset, onComplete: (() -> Void)? = nil) {
        guard !isBusy else { return }
        isBusy = true
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = ModPresetsOps.apply(preset)
            let updatedExport = ModPresetsOps.exportCurrentJSON()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.banner = result.message
                self.bannerIsError = !result.ok
                self.exportedJSON = updatedExport
                UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
                onComplete?()
            }
        }
    }

    func showError(_ message: String) {
        banner = message
        bannerIsError = true
    }
}

struct ModPresetsView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var store: ModPresetsStore
    @EnvironmentObject private var prefs: PrefsStore
    @EnvironmentObject private var launchd: LaunchdStore
    @EnvironmentObject private var daemonManager: DaemonManagerStore
    @State private var pendingApply: VesperPreset?
    @State private var showImporter = false

    private var canEdit: Bool { access.isReady && !store.isBusy }

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Mod Presets")
                        .font(.system(size: 28, weight: .semibold, design: .default))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "Apply curated bundles of UI tweaks and daemon groups in one step, or export and share your current Vesper configuration as portable JSON. MobileGestalt is excluded from presets for safety.")

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first to apply presets or export active device toggles.")
                    }

                    ModBanner(message: store.banner, isError: store.bannerIsError)

                    HStack(spacing: 10) {
                        ShareLink(item: store.exportedJSON, subject: Text("Vesper Preset"), message: Text("Vesper mod preset JSON")) {
                            SecondaryLabel(icon: "square.and.arrow.up", title: "Export setup")
                        }
                        .buttonStyle(PressStyle())
                        .disabled(store.exportedJSON.isEmpty)
                        .opacity(store.exportedJSON.isEmpty ? 0.38 : 1)

                        Button { showImporter = true } label: {
                            SecondaryLabel(icon: "square.and.arrow.down", title: "Import JSON")
                        }
                        .buttonStyle(PressStyle())
                        .disabled(!canEdit)
                        .opacity(canEdit ? 1 : 0.38)
                    }

                    Text("BUILT-IN PRESETS")
                        .font(.vsMono(10, weight: .semibold))
                        .tracking(1.6)
                        .foregroundStyle(VColor.muted)
                        .padding(.top, 4)

                    ForEach(ModPresetsOps.builtIn) { preset in
                        presetCard(preset)
                    }
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Mod Presets")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear { store.refreshExport() }
        .onChange(of: access.isReady) { _, _ in store.refreshExport() }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.json],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { store.loadImport(url: url) }
            case .failure(let err):
                store.showError("Could not import preset: \(err.localizedDescription)")
            }
        }
        .sheet(item: $store.importedPreset) { preset in
            PresetPreviewSheet(preset: preset, canApply: canEdit) {
                store.importedPreset = nil
                applyPreset(preset)
            }
        }
        .alert("Apply preset \"\(pendingApply?.name ?? "")\"?", isPresented: Binding(
            get: { pendingApply != nil },
            set: { if !$0 { pendingApply = nil } }
        )) {
            Button("Cancel", role: .cancel) { pendingApply = nil }
            Button("Apply", role: .destructive) {
                if let p = pendingApply { applyPreset(p) }
                pendingApply = nil
            }
        } message: {
            if let p = pendingApply {
                Text("Writes \(p.totalToggleCount) preference toggle(s) across \(p.prefs.count) file(s) and disables \(p.disabledDaemonGroups.count) daemon group(s). Every edited file is backed up first.")
            }
        }
    }

    private func applyPreset(_ preset: VesperPreset) {
        store.apply(preset) {
            prefs.refresh()
            launchd.refresh()
            daemonManager.refresh()
        }
    }

    private func presetCard(_ preset: VesperPreset) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(preset.name)
                    .font(.system(size: 16, weight: .semibold, design: .default))
                    .foregroundStyle(VColor.text)
                Spacer()
                TagPill(text: "\(preset.totalToggleCount + preset.disabledDaemonGroups.count) rules", tint: VColor.copper)
            }
            ModHeaderText(text: preset.summary)
            ActionButton(title: store.isBusy ? "Applying…" : "Apply preset",
                         icon: "wand.and.stars",
                         tint: VColor.copper,
                         enabled: canEdit) {
                pendingApply = preset
            }
        }
        .panel(padding: 14)
    }
}

private struct PresetPreviewSheet: View {
    let preset: VesperPreset
    let canApply: Bool
    let onApply: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                VBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(preset.name)
                            .font(.system(size: 24, weight: .semibold, design: .default))
                            .foregroundStyle(VColor.text)
                        ModHeaderText(text: preset.summary)

                        VStack(spacing: 9) {
                            KeyRow(label: "PREF FILES", value: "\(preset.prefs.count) file(s) · \(preset.totalToggleCount) toggle(s)")
                            KeyRow(label: "DAEMONS", value: preset.disabledDaemonGroups.isEmpty ? "None" : preset.disabledDaemonGroups.joined(separator: ", "))
                            if let secs = preset.lockScreenSeconds {
                                KeyRow(label: "LOCK FLOOR", value: "\(secs)s")
                            }
                        }
                        .panel(padding: 14)

                        ActionButton(title: "Apply imported preset", icon: "checkmark.circle.fill", enabled: canApply) {
                            onApply()
                        }
                    }
                    .padding(VMetric.gutter)
                }
            }
            .navigationTitle("Review Preset")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(VColor.copper)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
