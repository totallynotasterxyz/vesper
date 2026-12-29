import SwiftUI

// MARK: - Root mods list

struct ModsSheet: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var misdb: MisDBStore
    @EnvironmentObject private var prefs: PrefsStore
    @EnvironmentObject private var launchd: LaunchdStore
    @EnvironmentObject private var appLimit: AppLimitStore
    @EnvironmentObject private var passcodeTheme: PasscodeThemeStore
    @EnvironmentObject private var cardOverwrite: CardOverwriteStore
    @EnvironmentObject private var varClean: VarCleanStore
    @EnvironmentObject private var systemTweaks: SystemTweaksStore
    @EnvironmentObject private var daemonManager: DaemonManagerStore
    @EnvironmentObject private var cacheCleaner: CacheCleanerStore
    @EnvironmentObject private var deviceInfo: DeviceInfoStore
    @EnvironmentObject private var backupBrowser: BackupBrowserStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                VBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Text("Mods")
                            .font(.system(size: 34, weight: .semibold, design: .serif))
                            .foregroundStyle(VColor.text)
                        Text("Tweaks use the sandbox escape and, when a system file is root-owned or immutable, hand that file to mobile through Terminus APFS ownership before writing. Every edit saves the original to Documents/ModBackups first; ownership changes are logged in Documents/terminus_owned.txt.")
                            .font(.system(size: 13))
                            .foregroundStyle(VColor.muted)
                            .fixedSize(horizontal: false, vertical: true)

                        if !access.isReady {
                            InsetNote(icon: "lock.fill",
                                      tint: VColor.copper,
                                      text: "Prepare access first. Reads show as locked and edits stay disabled until the sandbox escape is live.")
                        }

                        section("Signing & Revocation") {
                            NavigationLink {
                                MisDBView()
                            } label: {
                                ModRow(icon: "externaldrive.badge.checkmark",
                                       title: "Mis.db bypass",
                                       detail: "Revoke and expiry triggers in mis.db (MissedRevoke for iOS 26+).",
                                       badge: misBadgeText, badgeTint: misBadgeTint,
                                       locked: !access.isReady)
                            }
                            .buttonStyle(.plain)

                            NavigationLink {
                                AppLimitView()
                            } label: {
                                ModRow(icon: "square.stack.3d.up",
                                       title: "App install limit",
                                       detail: "Remove the free-profile validation xattr from sideloaded apps (3-app bypass).",
                                       badge: appLimitBadgeText, badgeTint: appLimitBadgeTint,
                                       locked: !access.isReady)
                            }
                            .buttonStyle(.plain)
                        }

                        section("SpringBoard & UI") {
                            ForEach(PrefFiles.uiFiles) { file in
                                NavigationLink {
                                    PrefsFileView(fileID: file.id)
                                } label: {
                                    ModRow(icon: file.icon,
                                           title: file.title,
                                           detail: file.subtitle,
                                           badge: prefBadge(for: file),
                                           badgeTint: prefBadgeTint(for: file),
                                           locked: !access.isReady)
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        section("Device") {
                            NavigationLink {
                                DeviceInfoView()
                            } label: {
                                ModRow(icon: "iphone.gen3",
                                       title: "Device Info",
                                       detail: "Read-only snapshot of hardware, storage, battery, thermal state and Terminus diagnostics. Never edits system files.",
                                       badge: "Read-only", badgeTint: VColor.info,
                                       locked: false)
                            }
                            .buttonStyle(.plain)

                            NavigationLink {
                                PrefsFileView(fileID: PrefFiles.mobileGestalt.id)
                            } label: {
                                ModRow(icon: PrefFiles.mobileGestalt.icon,
                                       title: "MobileGestalt tweaks",
                                       detail: "Dynamic Island, Always On Display, Apple Intelligence, region and internal flags.",
                                       badge: "Risky", badgeTint: VColor.danger,
                                       locked: !access.isReady)
                            }
                            .buttonStyle(.plain)
                        }

                        section("Lock Screen & Wallet") {
                            NavigationLink {
                                PasscodeThemeView()
                            } label: {
                                ModRow(icon: "keypad",
                                       title: "Passcode Theme",
                                       detail: "Replace the Lock Screen keypad glyphs in the TelephonyUI cache. Backed up and verified.",
                                       badge: passcodeBadgeText, badgeTint: passcodeBadgeTint,
                                       locked: !access.isReady)
                            }
                            .buttonStyle(.plain)

                            NavigationLink {
                                CardOverwriteView()
                            } label: {
                                ModRow(icon: "creditcard",
                                       title: "Card Overwrite",
                                       detail: "Replace Wallet card artwork and edit the card number suffix in pass.json.",
                                       badge: cardBadgeText, badgeTint: cardBadgeTint,
                                       locked: !access.isReady)
                            }
                            .buttonStyle(.plain)
                        }

                        section("System") {
                            NavigationLink {
                                LaunchdView()
                            } label: {
                                ModRow(icon: "gearshape.2",
                                       title: "OTA & Screen Time",
                                       detail: "Disable update daemons or Screen Time through launchd's disabled.plist.",
                                       badge: launchdBadgeText, badgeTint: launchdBadgeTint,
                                       locked: !access.isReady)
                            }
                            .buttonStyle(.plain)

                            NavigationLink {
                                SystemTweaksView()
                            } label: {
                                ModRow(icon: "wrench.and.screwdriver",
                                       title: "System Tweaks",
                                       detail: "Supervision, watch pairing override, call-recording sounds, Lock Screen duration and hidden icons.",
                                       badge: systemBadgeText, badgeTint: systemBadgeTint,
                                       locked: !access.isReady)
                            }
                            .buttonStyle(.plain)

                            NavigationLink {
                                DaemonManagerView()
                            } label: {
                                ModRow(icon: "list.bullet.rectangle.portrait",
                                       title: "Daemon Manager",
                                       detail: "Disable curated launchd service groups in disabled.plist, from Software Updates to Siri and Thermal Monitor.",
                                       badge: daemonBadgeText, badgeTint: daemonBadgeTint,
                                       locked: !access.isReady)
                            }
                            .buttonStyle(.plain)

                            NavigationLink {
                                CacheCleanerView()
                            } label: {
                                ModRow(icon: "internaldrive",
                                       title: "Cache Cleaner",
                                       detail: "Clear third-party app Library/Caches folders and delete .ips/.crash logs without taking backups — deletion is confirmed first.",
                                       badge: cacheBadgeText, badgeTint: cacheBadgeTint,
                                       locked: !access.isReady)
                            }
                            .buttonStyle(.plain)

                            NavigationLink {
                                VarCleanView()
                            } label: {
                                ModRow(icon: "sparkles",
                                       title: "VarClean",
                                       detail: "Scan and delete leftovers from known jailbreak and tweak tools under /var. Nothing is pre-selected.",
                                       badge: varCleanBadgeText, badgeTint: varCleanBadgeTint,
                                       locked: !access.isReady)
                            }
                            .buttonStyle(.plain)

                            NavigationLink {
                                BackupBrowserView()
                            } label: {
                                ModRow(icon: "archivebox",
                                       title: "Backup Browser",
                                       detail: "Browse and delete saved originals in Documents/ModBackups with sizes and dates. Live files are never touched.",
                                       badge: backupBadgeText, badgeTint: backupBadgeTint,
                                       locked: false)
                            }
                            .buttonStyle(.plain)
                        }

                        Text("New to Vesper? The Mods list mirrors lara-f2's file-based tweaks: Liquid Glass, MobileGestalt, hidden icons, OTA, Screen Time, 3-app bypass, unblacklist, Passcode Theme, Card Overwrite, Supervision, Watch Pairing, Lock Screen Duration, Daemon Manager, Cache Cleaner and VarClean — plus Mis.db triggers for iOS 27.")
                            .font(.system(size: 12))
                            .foregroundStyle(VColor.muted.opacity(0.85))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                    }
                    .padding(.horizontal, VMetric.gutter)
                    .padding(.top, 12)
                    .padding(.bottom, 40)
                }
                .scrollIndicators(.hidden)
            }
            .navigationTitle("Mods")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .foregroundStyle(VColor.copper)
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                }
            }
            .toolbarBackground(VColor.ink, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            // Refresh lightweight hub badge stores only; heavy filesystem/image
            // tools scan lazily when opened to avoid an 11-store launch storm.
            misdb.refresh()
            prefs.refresh()
            launchd.refresh()
            backupBrowser.refresh()
        }
        .onChange(of: access.isReady) { _, ready in
            if ready { MisDBLocations.invalidateDiscoveryCache() }
            misdb.refresh()
            prefs.refresh()
            launchd.refresh()
            backupBrowser.refresh()
        }
    }

    private var cacheBadgeText: String? {
        if !access.isReady { return "Locked" }
        if !cacheCleaner.scanned { return nil }
        let total = cacheCleaner.totalBytes
        if total <= 0 { return "Empty" }
        return CacheCleanerStore.sizeText(total)
    }

    private var cacheBadgeTint: Color {
        if !access.isReady { return VColor.muted }
        return cacheCleaner.totalBytes > 0 ? VColor.copper : VColor.muted
    }

    private var daemonBadgeText: String? {
        if !access.isReady { return "Locked" }
        if !daemonManager.loaded { return nil }
        let count = daemonManager.disabledGroupCount
        return count > 0 ? "\(count) off" : "Default"
    }

    private var daemonBadgeTint: Color {
        if !access.isReady { return VColor.muted }
        return daemonManager.disabledGroupCount > 0 ? VColor.copper : VColor.muted
    }

    private var passcodeBadgeText: String? {
        if !access.isReady { return "Locked" }
        if !passcodeTheme.status.checked && passcodeTheme.selected.isEmpty { return nil }
        if passcodeTheme.selected.isEmpty && passcodeTheme.status.backupFiles == 0 { return "Stock" }
        return passcodeTheme.selected.isEmpty ? "\(passcodeTheme.status.backupFiles) backed up" : "\(passcodeTheme.selected.count) picked"
    }

    private var passcodeBadgeTint: Color {
        if !access.isReady { return VColor.muted }
        return passcodeTheme.selected.isEmpty ? (passcodeTheme.status.backupFiles > 0 ? VColor.signal : VColor.muted) : VColor.copper
    }

    private var cardBadgeText: String? {
        if !access.isReady { return "Locked" }
        if !cardOverwrite.status.scanned { return nil }
        let total = cardOverwrite.status.protectedCount
        return total > 0 ? "\(total) edited" : "\(cardOverwrite.status.cards.count) cards"
    }

    private var cardBadgeTint: Color {
        if !access.isReady { return VColor.muted }
        return cardOverwrite.status.protectedCount > 0 ? VColor.copper : VColor.muted
    }

    private var systemBadgeText: String? {
        if !access.isReady { return "Locked" }
        let s = systemTweaks.status
        var count = 0
        if s.supervision.supervised && s.supervision.organization == SupervisionOps.organization { count += 1 }
        if s.watch.hasOverride { count += 1 }
        if s.callSilenced { count += 1 }
        if s.lockSeconds > 0 { count += 1 }
        if s.hiddenIcons { count += 1 }
        return count > 0 ? "\(count) on" : nil
    }

    private var systemBadgeTint: Color {
        if !access.isReady { return VColor.muted }
        return systemBadgeText == nil ? VColor.muted : VColor.copper
    }

    private var varCleanBadgeText: String? {
        if !access.isReady { return "Locked" }
        if !varClean.scanned { return nil }
        let total = varClean.totalMatches
        return total > 0 ? "\(total) found" : "Clean"
    }

    private var backupBadgeText: String {
        if backupBrowser.groups.isEmpty { return "Empty" }
        return "\(backupBrowser.groups.count) group(s)"
    }

    private var backupBadgeTint: Color {
        backupBrowser.groups.isEmpty ? VColor.muted : VColor.info
    }

    private var varCleanBadgeTint: Color {
        if !access.isReady { return VColor.muted }
        return varClean.totalMatches > 0 ? VColor.copper : VColor.signal
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.vsMono(10, weight: .semibold))
                .tracking(1.8)
                .foregroundStyle(VColor.muted)
                .padding(.leading, 4)
            VStack(spacing: 8) {
                content()
            }
        }
    }

    private var misBadgeText: String {
        if !access.isReady { return "Locked" }
        if misdb.allHardened { return "Active" }
        if misdb.statuses.contains(where: { $0.exists }) { return "Ready" }
        return "Not found"
    }

    private var misBadgeTint: Color {
        if !access.isReady { return VColor.muted }
        if misdb.allHardened { return VColor.signal }
        return misdb.statuses.contains(where: { $0.exists }) ? VColor.copper : VColor.muted
    }

    private var appLimitBadgeText: String? {
        if !access.isReady { return "Locked" }
        if !appLimit.scanned { return nil }
        return appLimit.markedCount > 0 ? "\(appLimit.markedCount) marked" : "Clean"
    }

    private var appLimitBadgeTint: Color {
        if !access.isReady { return VColor.muted }
        return appLimit.markedCount > 0 ? VColor.copper : VColor.signal
    }

    private var launchdBadgeText: String {
        if !access.isReady { return "Locked" }
        if launchd.status.otaDisabled && launchd.status.screenTimeDisabled { return "Both off" }
        if launchd.status.otaDisabled { return "OTA off" }
        if launchd.status.screenTimeDisabled { return "ST off" }
        return "Default"
    }

    private var launchdBadgeTint: Color {
        if !access.isReady { return VColor.muted }
        return (launchd.status.otaDisabled || launchd.status.screenTimeDisabled) ? VColor.copper : VColor.muted
    }

    private func prefBadge(for file: PrefFileDef) -> String? {
        if !access.isReady { return "Locked" }
        guard let state = prefs.states[file.id], state.loaded else { return nil }
        if state.loadError != nil { return "Error" }
        let active = state.values.values.filter { $0 }.count
        return active > 0 ? "\(active) on" : "Default"
    }

    private func prefBadgeTint(for file: PrefFileDef) -> Color {
        if !access.isReady { return VColor.muted }
        guard let state = prefs.states[file.id], state.loaded else { return VColor.muted }
        if state.loadError != nil { return VColor.danger }
        return state.values.values.contains(true) ? VColor.copper : VColor.muted
    }
}

struct ModRow: View {
    let icon: String
    let title: String
    let detail: String
    var badge: String? = nil
    var badgeTint: Color = VColor.copper
    var locked: Bool = false

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(VColor.raised)
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(locked ? VColor.muted : VColor.copper)
            }
            .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(VColor.text)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(VColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 0)
            if let badge {
                Text(badge)
                    .font(.vsMono(9.5, weight: .semibold))
                    .foregroundStyle(badgeTint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(badgeTint.opacity(0.13)))
                    .overlay(Capsule().strokeBorder(badgeTint.opacity(0.35), lineWidth: 1))
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(VColor.muted.opacity(0.7))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(VColor.panel))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
        .contentShape(Rectangle())
    }
}

struct ModBanner: View {
    let message: String?
    let isError: Bool

    var body: some View {
        if let message {
            InsetNote(icon: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                      tint: isError ? VColor.danger : VColor.signal,
                      text: message)
        }
    }
}

struct ModHeaderText: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(VColor.muted)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Preference plist editor

struct PrefsFileView: View {
    let fileID: String
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var prefs: PrefsStore
    @State private var showApplyConfirm = false
    @State private var showRestoreConfirm = false

    var body: some View {
        if let def = PrefFiles.byID[fileID] {
            content(def)
        } else {
            Text("Unknown mod")
                .foregroundStyle(VColor.muted)
        }
    }

    @ViewBuilder
    private func content(_ def: PrefFileDef) -> some View {
        let st = prefs.states[fileID] ?? PrefFileState()
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(def.title)
                        .font(.system(size: 28, weight: .semibold, design: .serif))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: def.subtitle)

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first. This plist is hidden from the sandbox until then.")
                    }
                    if def.risky {
                        InsetNote(icon: "exclamationmark.triangle.fill", tint: VColor.danger,
                                  text: "Risky tweak. MobileGestalt drives hardware and eligibility checks. Change only what you need, reboot after applying, and use Restore original if something breaks.")
                    }
                    if !st.loaded {
                        InsetNote(icon: "hourglass", tint: VColor.info, text: "Reading the plist…")
                    }
                    if let loadError = st.loadError {
                        InsetNote(icon: "xmark.octagon.fill", tint: VColor.danger, text: loadError)
                    }
                    if st.loadError == nil && st.loaded && !st.available && def.rootKey == nil {
                        InsetNote(icon: "doc.badge.plus", tint: VColor.info,
                                  text: "This plist does not exist on the device yet. Applying will create it in place.")
                    }

                    ModBanner(message: st.message, isError: st.messageIsError)

                    ForEach(def.groups) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(group.title.uppercased())
                                .font(.vsMono(10, weight: .semibold))
                                .tracking(1.6)
                                .foregroundStyle(VColor.muted)
                                .padding(.leading, 4)
                            VStack(spacing: 0) {
                                ForEach(Array(group.toggles.enumerated()), id: \.element.id) { index, toggle in
                                    PrefToggleRow(
                                        toggle: toggle,
                                        isOn: Binding(
                                            get: { prefs.states[fileID]?.values[toggle.id] ?? false },
                                            set: { prefs.setDraft(fileID: fileID, toggleID: toggle.id, enabled: $0) }
                                        ),
                                        disabled: !access.isReady || st.loadError != nil || st.isBusy || !st.loaded
                                    )
                                    if index < group.toggles.count - 1 {
                                        Rectangle().fill(VColor.stroke).frame(height: 1)
                                    }
                                }
                            }
                            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(VColor.inset))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
                        }
                    }

                    ActionButton(
                        title: st.isBusy ? "Applying…" : "Apply changes",
                        icon: "checkmark.seal.fill",
                        tint: VColor.copper,
                        enabled: access.isReady && !st.isBusy && st.loaded
                            && st.dirty && st.loadError == nil
                    ) {
                        if def.risky {
                            showApplyConfirm = true
                        } else {
                            prefs.apply(fileID: fileID)
                        }
                    }

                    Button {
                        showRestoreConfirm = true
                    } label: {
                        SecondaryLabel(icon: "arrow.uturn.backward", title: "Restore original")
                    }
                    .buttonStyle(PressStyle())
                    .disabled(!access.isReady || st.isBusy || !(st.backupExists || st.backupWasMissing))
                    .opacity(!access.isReady || st.isBusy || !(st.backupExists || st.backupWasMissing) ? 0.38 : 1)

                    VStack(alignment: .leading, spacing: 5) {
                        Text(def.path)
                            .font(.vsMono(9.5))
                            .foregroundStyle(VColor.muted.opacity(0.75))
                            .textSelection(.enabled)
                        Text("Edits overwrite the plist in place. The original is kept in Documents/ModBackups/Prefs. Reboot the device after applying.")
                            .font(.system(size: 12))
                            .foregroundStyle(VColor.muted.opacity(0.85))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 2)
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle(def.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear {
            prefs.refresh(fileID: fileID)
        }
        .onChange(of: access.isReady) { _, _ in
            prefs.refresh(fileID: fileID)
        }
        .onReceive(NotificationCenter.default.publisher(for: .vesperGlobalPrefsDidChange)) { _ in
            if fileID == PrefFiles.global.id { prefs.refresh(fileID: fileID) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vesperBackupsDidChange)) { _ in
            prefs.refresh(fileID: fileID)
        }
        .alert("Apply risky MobileGestalt changes?", isPresented: $showApplyConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Apply", role: .destructive) {
                prefs.apply(fileID: fileID)
            }
        } message: {
            Text("MobileGestalt controls hardware capabilities. A wrong combination can cause bootloops or break Face ID. Vesper saves the original plist first, and Restore original puts it back.")
        }
        .alert("Restore original \(def.title)?", isPresented: $showRestoreConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Restore", role: .destructive) {
                prefs.restore(fileID: fileID)
            }
        } message: {
            Text("Replaces \(def.path) with Vesper's saved original, or removes it if it did not exist before Vesper created it. Changes made since the backup are discarded.")
        }
    }
}

struct PrefToggleRow: View {
    let toggle: PrefToggleDef
    @Binding var isOn: Bool
    let disabled: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(toggle.title)
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(VColor.text)
                    if toggle.risky {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(VColor.danger)
                    }
                }
                Text(toggle.detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(VColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .tint(VColor.copper)
                .disabled(disabled)
                .accessibilityLabel(toggle.title)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .opacity(disabled ? 0.55 : 1)
    }
}

// MARK: - Mis.db bypass

struct MisDBView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var misdb: MisDBStore
    @State private var showInstallConfirm = false
    @State private var showCleanConfirm = false
    @State private var showRemoveConfirm = false
    @State private var showRestoreConfirm = false
    @State private var pendingRestore: MisDBBackup?
    @State private var relatedStores: [RelatedRevokeStore] = []
    @State private var legacyProfileCount = 0
    @State private var relatedRefreshToken = 0

    private var visibleStatuses: [MisDBStatus] {
        let found = misdb.existingStatuses
        if !found.isEmpty { return found }
        if let primary = misdb.statuses.first(where: { $0.path == MisDBSQL.dbPath }) {
            return [primary]
        }
        return []
    }

    private var anyEditable: Bool {
        access.isReady && !misdb.isBusy && visibleStatuses.contains { $0.accessible }
    }

    private var anyBypass: Bool {
        visibleStatuses.contains { $0.bypassInstalled }
    }

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Mis.db bypass")
                        .font(.system(size: 28, weight: .semibold, design: .serif))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "Since iOS 26, revocation and expiry live in mis.db instead of the MobileIdentityData plists. Vesper scans every accessible mis.db location, reads each database schema, and generates SQLite triggers for the tables and columns that actually exist.")

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first. mis.db is inside /private/var and is locked until Terminus opens the sandbox.")
                    }

                    ModBanner(message: misdb.banner, isError: misdb.bannerIsError)

                    if visibleStatuses.isEmpty {
                        InsetNote(icon: "questionmark.folder", tint: VColor.copper,
                                  text: "No mis.db was found yet. Primary path: \(MisDBSQL.dbPath). Refresh after preparing access, or check the alternate MobileDevice / MobileIdentityData folders.")
                    }

                    ForEach(visibleStatuses, id: \.path) { status in
                        locationCard(status)
                    }

                    relatedStoresCard

                    ActionButton(
                        title: misdb.isBusy ? "Working…" : (misdb.allHardened ? "Reinstall triggers on all locations" : "Harden all mis.db locations"),
                        icon: "lock.open.fill",
                        tint: VColor.copper,
                        enabled: anyEditable
                    ) {
                        showInstallConfirm = true
                    }

                    ActionButton(
                        title: "Clear rejections & harden all",
                        icon: "trash.fill",
                        tint: VColor.danger,
                        enabled: anyEditable
                    ) {
                        showCleanConfirm = true
                    }

                    HStack(spacing: 10) {
                        Button {
                            misdb.backupNow()
                        } label: {
                            SecondaryLabel(icon: "square.and.arrow.down", title: "Backup all")
                        }
                        .buttonStyle(PressStyle())
                        .disabled(!anyEditable)
                        .opacity(anyEditable ? 1 : 0.38)

                        Menu {
                            ForEach(misdb.backups) { backup in
                                Button("Restore \(backup.name) · \(backup.locationLabel) · \(backup.label)\(backup.verified ? "" : " · legacy")") {
                                    pendingRestore = backup
                                    showRestoreConfirm = true
                                }
                            }
                        } label: {
                            SecondaryLabel(icon: "clock.arrow.circlepath", title: "Restore",
                                           badge: misdb.backups.isEmpty ? nil : "\(misdb.backups.count)")
                        }
                        .frame(maxWidth: .infinity)
                        .disabled(!anyEditable || misdb.backups.isEmpty)
                        .opacity(!anyEditable || misdb.backups.isEmpty ? 0.38 : 1)
                    }

                    Button {
                        showRemoveConfirm = true
                    } label: {
                        SecondaryLabel(icon: "xmark.circle", title: "Remove bypass triggers on all")
                    }
                    .buttonStyle(PressStyle())
                    .frame(maxWidth: .infinity)
                    .disabled(!anyEditable || !anyBypass)
                    .opacity(!anyEditable || !anyBypass ? 0.38 : 1)

                    VStack(alignment: .leading, spacing: 7) {
                        Text("NOTES")
                            .font(.vsMono(9.5, weight: .semibold))
                            .tracking(1.4)
                            .foregroundStyle(VColor.muted)
                        ModHeaderText(text: "• Every mutation first saves a verified backup with SQLite's online backup API into Documents/ModBackups/MisDB/<timestamp>-<location>/, with a manifest recording the original path. Restore refuses unknown paths, invalid databases and page-size mismatches, and takes a safety backup + verified rollback.")
                        ModHeaderText(text: "• Triggers are generated from the live schema (recursion-safe WHEN guards, unconditional online_auth delete protection, and a profile UPDATE guard). Installed trigger SQL is compared byte-for-byte after normalization.")
                        ModHeaderText(text: "• For an already expired certificate, set the date back before installing or launching the app, then restore the date. The triggers stop iOS from deleting those profiles later.")
                        ModHeaderText(text: "• This does not bypass OCSP blacklists. Pair it with Remove Blacklist on the main screen. Enterprise certs are not auto-trusted.")
                        ModHeaderText(text: "• Trigger logic adapted from khanhduytran0's MissedRevoke (iOS 26+) and LiveSimBooter's provisioning-cleanup notes, hardened for schema variants and recursive trigger settings.")
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(visibleStatuses, id: \.path) { status in
                                Text(status.path)
                                    .font(.vsMono(9.5))
                                    .foregroundStyle(VColor.muted.opacity(0.75))
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .padding(.top, 2)
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Mis.db bypass")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear {
            misdb.refresh()
            relatedRefreshToken += 1
        }
        .onChange(of: access.isReady) { _, _ in
            misdb.refresh()
            relatedRefreshToken += 1
        }
        .onChange(of: misdb.isBusy) { wasBusy, nowBusy in
            if wasBusy && !nowBusy { relatedRefreshToken += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vesperBackupsDidChange)) { _ in
            misdb.refresh()
        }
        .task(id: relatedRefreshToken) {
            let loaded = await Task.detached(priority: .utility) {
                (MisDBRelatedStores.inspect(), MisDBRelatedStores.legacyProfileCount())
            }.value
            guard !Task.isCancelled else { return }
            relatedStores = loaded.0
            legacyProfileCount = loaded.1
        }
        .alert("Install mis.db bypass?", isPresented: $showInstallConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Install", role: .destructive) {
                misdb.installBypass(cleanRejections: false)
            }
        } message: {
            Text("Vesper backs up each discovered existing mis.db first, then creates or replaces the schema-aware SQLite trigger set. Existing profiles and ban rows are not deleted.")
        }
        .alert("Clear existing rejections?", isPresented: $showCleanConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Clear & install", role: .destructive) {
                misdb.installBypass(cleanRejections: true)
            }
        } message: {
            Text("Vesper backs up each mis.db first, then removes banned UUID/hash rows and rejected online_auth rows, resets auth timers, and installs the generated bypass triggers.")
        }
        .alert("Remove bypass triggers?", isPresented: $showRemoveConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                misdb.removeBypass()
            }
        } message: {
            Text("Backs up each mis.db, then drops the Vesper triggers at every accessible location. Existing profiles, bans and auth rows are untouched; backups stay in Documents.")
        }
        .alert("Restore mis.db backup?", isPresented: $showRestoreConfirm) {
            Button("Cancel", role: .cancel) { pendingRestore = nil }
            Button("Restore", role: .destructive) {
                if let backup = pendingRestore { misdb.restore(from: backup.url) }
                pendingRestore = nil
            }
        } message: {
            if let backup = pendingRestore {
                Text("This overwrites the live mis.db at \(backup.path) with backup \(backup.name). A verified safety backup of the current database is taken first and rolled back automatically if the restore or verification fails.")
            } else {
                Text("This overwrites the live mis.db with the selected backup.")
            }
        }
    }

    private var relatedStoresCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("RELATED REVOCATION STORES · READ-ONLY")
                    .font(.vsMono(9.5, weight: .semibold))
                    .tracking(1.4)
                    .foregroundStyle(VColor.muted)
                Spacer()
                Text("\(relatedStores.count) found")
                    .font(.vsMono(9.5, weight: .semibold))
                    .foregroundStyle(VColor.muted)
            }
            ModHeaderText(text: "Vesper only inspects these locations. They are entitlement-protected, binary MobileAsset data, or migrated at startup, so they are never modified here.")
            if legacyProfileCount > 0 {
                KeyRow(label: "LEGACY PROFILES",
                       value: "\(legacyProfileCount) 36-char file(s) in ProvisioningProfiles — imported into mis.db at next start",
                       tint: VColor.copper)
            }
            if relatedStores.isEmpty && legacyProfileCount == 0 {
                ModHeaderText(text: "No legacy MobileIdentityData or trustd revocation stores were found or are accessible on this build.")
            } else {
                ForEach(relatedStores) { store in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(store.label)
                                .font(.vsMono(10, weight: .semibold))
                                .foregroundStyle(VColor.text)
                            Spacer()
                            Text(store.stateText + (store.sizeText.isEmpty ? "" : " · \(store.sizeText)"))
                                .font(.vsMono(9.5))
                                .foregroundStyle(store.writable ? VColor.signal : VColor.copper)
                        }
                        Text(store.path)
                            .font(.vsMono(9))
                            .foregroundStyle(VColor.muted.opacity(0.75))
                            .textSelection(.enabled)
                        Text(store.note)
                            .font(.vsMono(9))
                            .foregroundStyle(VColor.muted.opacity(0.9))
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(VColor.panel))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
    }

    @ViewBuilder
    private func locationCard(_ status: MisDBStatus) -> some View {
        let state: String = {
            if !access.isReady && !status.accessible { return "Locked" }
            if !status.exists { return "Not found" }
            if status.error != nil { return "Error" }
            return "Found · readable"
        }()
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(status.label.uppercased())
                    .font(.vsMono(9.5, weight: .semibold))
                    .tracking(1.4)
                    .foregroundStyle(VColor.muted)
                Spacer()
                Text(status.bypassInstalled ? "HARDENED" : (status.exists ? "NOT HARDENED" : "ABSENT"))
                    .font(.vsMono(9.5, weight: .semibold))
                    .foregroundStyle(status.bypassInstalled ? VColor.signal : VColor.copper)
            }
            Text(status.path)
                .font(.vsMono(9.5))
                .foregroundStyle(VColor.muted.opacity(0.8))
                .textSelection(.enabled)
            KeyRow(label: "DB", value: state, tint: status.bypassInstalled ? VColor.signal : VColor.text)
            KeyRow(label: "BYPASS",
                   value: status.bypassInstalled
                    ? "Installed (\(status.validTriggers.count)/\(status.expectedTriggerCount) triggers verified)"
                    : "Not installed (\(status.validTriggers.count)/\(status.expectedTriggerCount) verified)",
                   tint: status.bypassInstalled ? VColor.signal : VColor.copper)
            KeyRow(label: "SCHEMA", value: status.schemaVersion.map { "v\($0)" } ?? "—")
            KeyRow(label: "PROFILES", value: "\(status.profileCount) profile(s) · \(status.onlineAuthCount) auth row(s)")
            KeyRow(label: "REJECTED", value: "\(status.rejectedCount) rejected auth row(s)",
                   tint: status.rejectedCount > 0 ? VColor.danger : VColor.signal)
            KeyRow(label: "BANNED", value: "\(status.bannedUUIDCount) UUID(s) · \(status.bannedHashCount) hash(es)",
                   tint: (status.bannedUUIDCount + status.bannedHashCount) > 0 ? VColor.danger : VColor.signal)
            KeyRow(label: "TRIGGERS", value: status.triggers.isEmpty ? "None" : "\(status.totalTriggers) total · \(status.validTriggers.count) verified", tint: VColor.muted)
            if let error = status.error, !error.isEmpty, access.isReady || status.accessible {
                InsetNote(icon: "xmark.octagon.fill", tint: VColor.danger, text: error)
            }
            if !status.triggers.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(status.triggers.prefix(16), id: \.self) { name in
                        Text("· \(name)")
                            .font(.vsMono(10))
                            .foregroundStyle(status.validTriggers.contains(name) ? VColor.signal
                                : (MisDBSQL.managedTriggers.contains(name) ? VColor.copper : VColor.muted))
                    }
                    if status.triggers.count > 16 {
                        Text("+ \(status.triggers.count - 16) more")
                            .font(.vsMono(10))
                            .foregroundStyle(VColor.muted)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(VColor.panel))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
    }
}

// MARK: - OTA & Screen Time

struct LaunchdView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var launchd: LaunchdStore
    @State private var showScreenTimeConfirm = false
    @State private var showRestoreConfirm = false

    private func locked(_ value: String) -> String {
        access.isReady ? value : "Locked"
    }

    private var canEdit: Bool { access.isReady && !launchd.isBusy }

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("OTA & Screen Time")
                        .font(.system(size: 28, weight: .semibold, design: .serif))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "Adds daemon labels to launchd's disabled.plist. launchd reads the list at boot, so a reboot is required for either switch to take effect.")

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first. launchd's disabled.plist is outside the sandbox until then.")
                    }
                    if let error = launchd.status.error {
                        InsetNote(icon: "xmark.octagon.fill", tint: VColor.danger, text: error)
                    }

                    ModBanner(message: launchd.banner, isError: launchd.bannerIsError)

                    VStack(spacing: 9) {
                        KeyRow(label: "OTA", value: locked(launchd.status.otaDisabled ? "Disabled" : "Enabled"),
                               tint: launchd.status.otaDisabled ? VColor.copper : VColor.signal)
                        KeyRow(label: "SCREEN TIME", value: locked(launchd.status.screenTimeDisabled ? "Disabled" : "Enabled"),
                               tint: launchd.status.screenTimeDisabled ? VColor.copper : VColor.signal)
                        KeyRow(label: "PREFS", value: locked(launchd.status.screenTimePrefsExists ? "ScreenTimeAgent.plist present" : "ScreenTimeAgent.plist absent"),
                               tint: VColor.muted)
                        KeyRow(label: "BACKUP", value: launchd.status.backupExists ? "disabled.plist saved" : "Not saved yet",
                               tint: launchd.status.backupExists ? VColor.signal : VColor.muted)
                    }
                    .panel(padding: 14)

                    ActionButton(
                        title: launchd.isBusy ? "Working…" : (launchd.status.otaDisabled ? "Re-enable OTA updates" : "Disable OTA updates"),
                        icon: launchd.status.otaDisabled ? "arrow.clockwise" : "arrow.down.circle.fill",
                        tint: launchd.status.otaDisabled ? VColor.signal : VColor.copper,
                        enabled: canEdit
                    ) {
                        launchd.setOTA(!launchd.status.otaDisabled)
                    }

                    ActionButton(
                        title: launchd.isBusy ? "Working…" : (launchd.status.screenTimeDisabled ? "Re-enable Screen Time" : "Disable Screen Time"),
                        icon: launchd.status.screenTimeDisabled ? "arrow.clockwise" : "hourglass.badge.minus",
                        tint: launchd.status.screenTimeDisabled ? VColor.signal : VColor.copper,
                        enabled: canEdit
                    ) {
                        if launchd.status.screenTimeDisabled {
                            launchd.setScreenTime(false)
                        } else {
                            showScreenTimeConfirm = true
                        }
                    }

                    Button {
                        showRestoreConfirm = true
                    } label: {
                        SecondaryLabel(icon: "arrow.uturn.backward", title: "Restore original disabled.plist")
                    }
                    .buttonStyle(PressStyle())
                    .frame(maxWidth: .infinity)
                    .disabled(!canEdit || !launchd.status.backupExists)
                    .opacity(!canEdit || !launchd.status.backupExists ? 0.38 : 1)

                    VStack(alignment: .leading, spacing: 7) {
                        ModHeaderText(text: "OTA disables com.apple.mobile.softwareupdated, com.apple.OTATaskingAgent, com.apple.softwareupdateservicesd and com.apple.mobile.NRDUpdated.")
                        ModHeaderText(text: "Screen Time disables com.apple.ScreenTimeAgent and com.apple.UsageTrackingAgent, and backs up ScreenTimeAgent.plist under Documents/ModBackups/ScreenTime before removing it. Re-enabling restores the plist and removes the labels.")
                        Text(LaunchdOps.disabledPath)
                            .font(.vsMono(9.5))
                            .foregroundStyle(VColor.muted.opacity(0.85))
                            .textSelection(.enabled)
                        Text("Original plist saved to Documents/ModBackups/Launchd.")
                            .font(.system(size: 12))
                            .foregroundStyle(VColor.muted.opacity(0.85))
                    }
                    .padding(.top, 2)
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("OTA & Screen Time")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear { launchd.refresh() }
        .onChange(of: access.isReady) { _, _ in launchd.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .vesperBackupsDidChange)) { _ in
            launchd.refresh()
        }
        .alert("Disable Screen Time?", isPresented: $showScreenTimeConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Disable", role: .destructive) {
                launchd.setScreenTime(true)
            }
        } message: {
            Text("Vesper disables the ScreenTimeAgent and UsageTrackingAgent launchd labels and backs up com.apple.ScreenTimeAgent.plist to Documents/ModBackups/ScreenTime before removing it. Reboot to apply.")
        }
        .alert("Restore original disabled.plist?", isPresented: $showRestoreConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Restore", role: .destructive) { launchd.restoreDisabledBackup() }
        } message: {
            Text("Overwrites launchd's disabled.plist with Vesper's saved original, or removes it if Vesper created it. Other launchd labels disabled since the backup are lost. Reboot to apply.")
        }
    }
}

// MARK: - App install limit (3-app bypass)

struct AppLimitView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var appLimit: AppLimitStore
    @State private var showBypassConfirm = false

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("App install limit")
                        .font(.system(size: 28, weight: .semibold, design: .serif))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "Sideloaded apps signed with a free profile get the extended attribute com.apple.installd.validatedByFreeProfile. iOS counts those apps against the 3-app limit. Removing the attribute is lara's 3-App Bypass, done here through the sandbox escape.")

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first. Installed app bundles are hidden from the sandbox until then.")
                    }

                    ModBanner(message: appLimit.banner, isError: appLimit.bannerIsError)

                    VStack(spacing: 9) {
                        KeyRow(label: "SIDELOADED", value: !access.isReady ? "Locked" : (appLimit.isScanning ? "Scanning…" : (appLimit.scanned ? "\(appLimit.apps.count) app(s) with a profile" : "Scanning…")))
                        KeyRow(label: "MARKED", value: !access.isReady ? "Locked" : "\(appLimit.markedCount) app(s) count against the limit",
                               tint: !access.isReady ? VColor.muted : (appLimit.markedCount > 0 ? VColor.copper : VColor.signal))
                    }
                    .panel(padding: 14)

                    if !appLimit.apps.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(Array(appLimit.apps.enumerated()), id: \.element.id) { index, app in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(alignment: .center, spacing: 10) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(app.name)
                                                .font(.system(size: 14, weight: .semibold, design: .rounded))
                                                .foregroundStyle(VColor.text)
                                            Text(app.bundleID)
                                                .font(.vsMono(10.5))
                                                .foregroundStyle(VColor.muted)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 0)
                                        Text(app.error != nil ? "Error"
                                             : (app.hasValidationXattr ? "Marked" : "Clean"))
                                            .font(.vsMono(9.5, weight: .semibold))
                                            .foregroundStyle(app.error != nil ? VColor.danger
                                                             : (app.hasValidationXattr ? VColor.copper : VColor.signal))
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 4)
                                            .background(Capsule().fill((app.error != nil ? VColor.danger
                                                                        : (app.hasValidationXattr ? VColor.copper : VColor.signal)).opacity(0.13)))
                                    }
                                    if let err = app.error {
                                        Text(err)
                                            .font(.vsMono(9.5))
                                            .foregroundStyle(VColor.danger)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 11)
                                if index < appLimit.apps.count - 1 {
                                    Rectangle().fill(VColor.stroke).frame(height: 1)
                                }
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(VColor.inset))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
                    } else if appLimit.scanned && access.isReady {
                        InsetNote(icon: "info.circle", tint: VColor.info,
                                  text: "No sideloaded app bundles with an embedded.mobileprovision were found.")
                    }

                    ActionButton(
                        title: appLimit.isBusy ? "Working…" : "Remove marker from all apps",
                        icon: "wand.and.stars",
                        tint: VColor.copper,
                        enabled: access.isReady && appLimit.scanned && !appLimit.isBusy && appLimit.markedCount > 0
                    ) {
                        showBypassConfirm = true
                    }

                    Button {
                        appLimit.refresh()
                    } label: {
                        SecondaryLabel(icon: "arrow.clockwise", title: appLimit.isScanning ? "Scanning…" : "Rescan apps")
                    }
                    .buttonStyle(PressStyle())
                    .frame(maxWidth: .infinity)
                    .disabled(!access.isReady || appLimit.isBusy || appLimit.isScanning)
                    .opacity(!access.isReady || appLimit.isBusy || appLimit.isScanning ? 0.38 : 1)

                    ModHeaderText(text: "Reinstalling or refreshing an app can add the marker back, so rescan and run this again after a refresh. No app files are modified.")
                        .padding(.top, 2)
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("App install limit")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear {
            if access.isReady { appLimit.refresh() }
        }
        .onChange(of: access.isReady) { _, ready in
            if ready { appLimit.refresh() }
        }
        .alert("Remove validation marker?", isPresented: $showBypassConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                appLimit.bypassAll()
            }
        } message: {
            Text("Removes com.apple.installd.validatedByFreeProfile from \(appLimit.markedCount) sideloaded app bundle(s). App contents are not changed and the marker is re-added on reinstall or refresh.")
        }
    }
}
