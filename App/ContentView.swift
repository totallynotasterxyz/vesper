import Foundation
import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var blacklist: BlacklistStore
    @EnvironmentObject private var misdb: MisDBStore
    @EnvironmentObject private var prefs: PrefsStore
    @EnvironmentObject private var launchd: LaunchdStore
    @State private var showClearConfirm = false
    @State private var showMods = false
    @State private var showTrustd = false
    @State private var showSpringBoard = false
    @State private var showDeleteBackupsConfirm = false
    @State private var pendingBlacklistRestore: BlacklistBackup?
    @State private var showPrepareConfirm = false
    @State private var showLog = false
    @State private var showChecks = false
    @State private var expandedID: String?
    @State private var logCopied = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            VBackground()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        topBar
                            .vReveal(delay: 0.00)
                        accessHero
                            .id("access")
                            .vReveal(delay: 0.05)
                        PendingRebootBanner()
                        telemetryPanel
                            .vReveal(delay: 0.10)
                        modsPanel
                            .vReveal(delay: 0.15)
                        blacklistPanel
                            .id("blacklist")
                            .vReveal(delay: 0.20)
                        footer
                            .vReveal(delay: 0.25)
                    }
                    .padding(.horizontal, VMetric.gutter)
                    .padding(.top, 8)
                    .padding(.bottom, 112)
                }
                .scrollIndicators(.hidden)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    quickDock(proxy: proxy)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 6)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            access.restoreCachedIfPossible()
            blacklist.refresh()
            refreshModStates()
        }
        .onChange(of: access.isReady) { _, ready in
            // Re-read lists and mod state the moment access opens.
            if ready {
                VHaptic.success()
                MisDBLocations.invalidateDiscoveryCache()
                blacklist.refresh()
                refreshModStates()
            }
        }
        .onChange(of: access.isPreparing) { _, busy in
            if busy { VHaptic.tap() }
        }
        .onDisappear {
            copyResetTask?.cancel()
        }
        .alert("Run Terminus?", isPresented: $showPrepareConfirm) {
            Button("Run Terminus", role: .destructive) {
                access.prepare()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Terminus uses the ANE bug to read and write kernel memory and issue sandbox tokens for / and /private/var. A failed run can restart the device, and two interrupted runs in a row pause the exploit until you reset attempts. Keep Vesper in the foreground until it finishes.")
        }
        .confirmationDialog(
            "Remove all blacklist entries?",
            isPresented: $showClearConfirm,
            titleVisibility: .visible
        ) {
            Button("Clear blacklist", role: .destructive) {
                blacklist.clearBlacklist()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every discovered blacklist plist under the MobileIdentityData directories is backed up to Documents/BlacklistBackups with a manifest first, then overwritten with an empty plist of the same kind and verified.")
        }
        .confirmationDialog(
            "Delete all backups?",
            isPresented: $showDeleteBackupsConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete \(blacklist.backups.count) backup folder(s)", role: .destructive) {
                blacklist.deleteAllBackups()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The saved copies of the original blacklist lists are removed from Documents. The live lists on the device are not touched.")
        }
        .confirmationDialog(
            "Restore blacklist backup?",
            isPresented: Binding(
                get: { pendingBlacklistRestore != nil },
                set: { if !$0 { pendingBlacklistRestore = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Restore backup", role: .destructive) {
                if let backup = pendingBlacklistRestore {
                    blacklist.restore(from: backup.url)
                }
                pendingBlacklistRestore = nil
            }
            Button("Cancel", role: .cancel) { pendingBlacklistRestore = nil }
        } message: {
            if let backup = pendingBlacklistRestore {
                Text("Writes the backed-up plist files from \(backup.name) (\(backup.fileLabel)) back into MobileIdentityData and verifies read-back.")
            } else {
                Text("Restores the selected blacklist backup.")
            }
        }
        .sheet(isPresented: $showChecks) {
            ChecksSheet()
        }
        .sheet(isPresented: $showMods, onDismiss: refreshModStates) {
            ModsSheet()
        }
        .sheet(isPresented: $showTrustd) {
            NavigationStack { TrustdView() }
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showSpringBoard, onDismiss: refreshModStates) {
            SpringBoardQuickSheet()
        }
    }

    private func refreshModStates() {
        misdb.refresh()
        prefs.refresh()
        launchd.refresh()
    }

    private var modsActiveCount: Int {
        var count = 0
        if misdb.allHardened { count += 1 }
        count += prefs.states.values.filter { $0.loaded && $0.values.values.contains(true) }.count
        if launchd.status.otaDisabled { count += 1 }
        if launchd.status.screenTimeDisabled { count += 1 }
        return count
    }

    private var statusTint: Color {
        if access.isReady { return VColor.signal }
        if access.isPreparing { return VColor.info }
        if access.lastError != nil || access.attemptsBlocked || access.ownershipGuardTripped { return VColor.danger }
        return VColor.copper
    }

    // MARK: - Top bar

    private var topBar: some View {
        HStack(alignment: .center, spacing: 12) {
            VLogoMark(size: 46)

            VStack(alignment: .leading, spacing: 2) {
                Text("VESPER")
                    .font(.system(size: 21, weight: .black, design: .rounded))
                    .tracking(2.6)
                    .foregroundStyle(VColor.text)
                Text("KERNEL CONSOLE // \(AccessModel.appVersion)")
                    .font(.vsMono(8.5, weight: .semibold))
                    .tracking(1.35)
                    .foregroundStyle(VColor.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 5) {
                TagPill(text: access.isReady ? "Link live" : "Standby",
                        tint: access.isReady ? VColor.signal : VColor.copper)
                Text("iOS \(access.osVersion)")
                    .font(.vsMono(9, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(VColor.muted)
            }
        }
        .padding(.top, 4)
    }

    // MARK: - Access reactor

    private var accessHero: some View {
        VStack(alignment: .leading, spacing: 16) {
            VSectionHeading(title: "Terminus Link",
                            tint: statusTint,
                            accessory: "ANE primitive")

            HStack(alignment: .center, spacing: 18) {
                ProgressRing(progress: access.progress,
                             isReady: access.isReady,
                             isBusy: access.isPreparing)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        VStatusDot(tint: statusTint,
                                   pulsing: access.isReady || access.isPreparing,
                                   size: 6)
                        Text(accessTitle.uppercased())
                            .font(.vsMono(9.5, weight: .semibold))
                            .tracking(1.35)
                            .foregroundStyle(statusTint)
                            .contentTransition(.opacity)
                    }
                    Text(accessTitle)
                        .font(.vsDisplay(26, weight: .heavy))
                        .foregroundStyle(VColor.text)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                    Text(access.statusLine)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(access.lastError == nil ? VColor.textDim : VColor.danger)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(access.deviceLine)
                        .font(.vsMono(9.5, weight: .medium))
                        .foregroundStyle(VColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let reason = access.unsupportedReason {
                InsetNote(icon: "exclamationmark.triangle.fill",
                          tint: VColor.danger,
                          text: reason)
            }

            if !access.isReady && access.attemptsBlocked {
                InsetNote(icon: "pause.circle.fill",
                          tint: VColor.danger,
                          text: "Terminus is paused after \(access.interruptedRuns) interrupted runs in a row. Reboot the device, wait a minute, then tap Reset attempts before trying again.")
            }

            if access.ownershipGuardTripped {
                InsetNote(icon: "exclamationmark.octagon.fill",
                          tint: VColor.danger,
                          text: "APFS ownership changes are paused because the device restarted during one. Root-owned files cannot be unlocked until you tap Reset attempts (or delete Documents/.terminus_own_attempt).")
            }

            if access.isPreparing {
                InsetNote(icon: "iphone",
                          tint: VColor.info,
                          text: "Keep Vesper in the foreground. The screen stays awake while Terminus works — downloading the kernelcache can take a minute on a slow connection.")
            }

            ActionButton(
                title: accessButtonTitle,
                icon: access.isReady ? "checkmark.shield.fill" : "bolt.fill",
                tint: access.isReady ? VColor.signal : VColor.copper,
                enabled: !access.isReady && !access.isPreparing && access.supported && !access.attemptsBlocked,
                dimWhenDisabled: !access.isReady
            ) {
                showPrepareConfirm = true
            }

            HStack(spacing: 8) {
                controlPill(title: showLog ? "Hide log" : "Log · \(access.logs.count)",
                            icon: showLog ? "chevron.up" : "chevron.down",
                            tint: showLog ? VColor.copper : VColor.muted,
                            active: showLog) {
                    withAnimation(.vSpring) { showLog.toggle() }
                }

                controlPill(title: "Checks",
                            icon: "checklist",
                            tint: VColor.muted,
                            active: false) {
                    showChecks = true
                }

                Spacer(minLength: 0)

                if access.lastError != nil || access.attemptsBlocked || access.ownershipGuardTripped {
                    controlPill(title: "Reset",
                                icon: "arrow.counterclockwise",
                                tint: VColor.copper,
                                active: true) {
                        access.resetAttempts()
                    }
                    .accessibilityLabel("Reset Terminus attempts")
                }
            }

            if showLog {
                logConsole
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .move(edge: .top)),
                        removal: .opacity
                    ))
            }
        }
        .panel()
    }

    private var accessTitle: String {
        if access.isReady { return "Link online" }
        if access.isPreparing { return "Establishing link" }
        if access.supported && access.attemptsBlocked { return "Link paused" }
        return "Link offline"
    }

    private var accessButtonTitle: String {
        if access.isReady { return "Access Ready" }
        if access.isPreparing { return "Preparing…" }
        return "Prepare Access"
    }

    private func controlPill(title: String, icon: String, tint: Color, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            VHaptic.tap()
            action()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .heavy))
                Text(title)
                    .font(.vsMono(10.5, weight: .semibold))
                    .tracking(0.4)
                    .lineLimit(1)
            }
            .foregroundStyle(active ? tint : VColor.textDim)
            .padding(.horizontal, 11)
            .frame(minHeight: 44)
            .background {
                Capsule()
                    .fill(active ? tint.opacity(0.14) : Color.white.opacity(0.045))
            }
            .overlay {
                Capsule()
                    .strokeBorder(active ? tint.opacity(0.42) : VColor.stroke.opacity(0.85), lineWidth: 1)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
    }

    private var logConsole: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                VStatusDot(tint: access.isPreparing ? VColor.info : VColor.copper, pulsing: access.isPreparing, size: 5)
                Text("TERMINUS LOG")
                    .font(.vsMono(9, weight: .semibold))
                    .tracking(1.5)
                    .foregroundStyle(VColor.muted)
                Spacer()
                if !access.logs.isEmpty {
                    Button {
                        copyDiagnostics()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: logCopied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10, weight: .bold))
                            Text(logCopied ? "Copied" : "Copy log")
                                .font(.vsMono(10, weight: .semibold))
                        }
                        .foregroundStyle(logCopied ? VColor.signal : VColor.copper)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy diagnostics and log to clipboard")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .padding(.top, 8)
            .padding(.bottom, 6)

            Rectangle()
                .fill(VColor.stroke.opacity(0.8))
                .frame(height: 1)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if access.logs.isEmpty {
                            Text("No log lines yet. Prepare access to see Terminus work.")
                                .font(.vsMono(11))
                                .foregroundStyle(VColor.muted)
                        } else {
                            ForEach(Array(access.logs.enumerated()), id: \.offset) { item in
                                Text(item.element)
                                    .font(.vsMono(10.5))
                                    .foregroundStyle(item.element.hasPrefix("—") ? VColor.copper : VColor.textDim.opacity(0.82))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .id(item.offset)
                            }
                        }
                    }
                    .padding(12)
                }
                .frame(maxHeight: 176)
                .onChange(of: access.logs.count) { _, count in
                    if count > 0 {
                        withAnimation(.vSnap) {
                            proxy.scrollTo(count - 1, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .vInsetSurface(cornerRadius: 18)
        .textSelection(.enabled)
    }

    private func copyDiagnostics() {
        UIPasteboard.general.string = access.diagnosticsText()
        VHaptic.tap()
        withAnimation(.vSnap) { logCopied = true }
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.vSnap) { logCopied = false }
        }
    }

    // MARK: - Telemetry

    private var telemetryPanel: some View {
        VStack(alignment: .leading, spacing: 13) {
            VSectionHeading(title: "Platform Telemetry",
                            tint: VColor.info,
                            accessory: profileTagText)

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10)
                ],
                spacing: 10
            ) {
                VTelemetryTile(label: "DEVICE",
                               value: access.machine,
                               detail: "iOS \(access.osVersion)",
                               icon: "iphone.gen3",
                               tint: VColor.info)
                VTelemetryTile(label: "BUILD",
                               value: access.build,
                               detail: "kern.osversion",
                               icon: "number",
                               tint: VColor.text)
                VTelemetryTile(label: "PROFILE",
                               value: profileTagText,
                               detail: access.profileSummary,
                               icon: "cpu",
                               tint: profileTagTint)
                VTelemetryTile(label: "TOKENS",
                               value: access.tokensCached ? "Cached" : "None",
                               detail: access.tokensCached ? "valid for this boot" : "issued on prepare",
                               icon: "key.horizontal.fill",
                               tint: access.tokensCached ? VColor.signal : VColor.muted)
            }

            Text("The profile is selected from hw.machine + kern.osversion. Builds without a built-in row are derived on-device from the exact kernelcache — no offsets to enter by hand. Tokens are issued once per boot and re-used on relaunch.")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(VColor.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
        }
        .panel()
    }

    private var profileTagText: String {
        if !access.supported { return "Unsupported" }
        return access.profileIsStatic ? "Built-in" : "Kernelcache KPF"
    }

    private var profileTagTint: Color {
        if !access.supported { return VColor.danger }
        return access.profileIsStatic ? VColor.info : VColor.copper
    }

    // MARK: - Mods

    private var modsPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            VSectionHeading(title: "Module Bay",
                            tint: VColor.copper,
                            accessory: modsActiveCount > 0 ? "\(modsActiveCount) active" : "Standby")

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Mods & Tweaks")
                        .font(.vsDisplay(25, weight: .heavy))
                        .foregroundStyle(VColor.text)
                    Text("Triggers, inspectors, plists, tones and UI overrides — each with a verified original in Documents/ModBackups.")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(VColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                TagPill(text: modsActiveCount > 0 ? "\(modsActiveCount) live" : "Ready",
                        tint: modsActiveCount > 0 ? VColor.signal : VColor.muted)
            }

            HStack(spacing: 6) {
                miniTag("Apps", icon: "app.badge")
                miniTag("Plist", icon: "doc.text")
                miniTag("Tones", icon: "waveform")
                miniTag("Presets", icon: "square.stack.3d.up")
            }

            ActionButton(
                title: "Open Mods",
                icon: "slider.horizontal.3",
                tint: VColor.copper,
                enabled: true
            ) {
                showMods = true
            }

            Button {
                VHaptic.tap()
                showSpringBoard = true
            } label: {
                SecondaryLabel(icon: "house.fill", title: "SpringBoard Tweaks")
            }
            .buttonStyle(PressStyle())
            .accessibilityLabel("Open SpringBoard Tweaks")
        }
        .panel()
        .overlay(alignment: .topTrailing) {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 84, weight: .black))
                .foregroundStyle(VColor.copper.opacity(0.055))
                .offset(x: 14, y: -10)
                .allowsHitTesting(false)
        }
    }

    private func miniTag(_ text: String, icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 8.5, weight: .bold))
            Text(text)
                .font(.vsMono(9, weight: .semibold))
                .tracking(0.5)
        }
        .foregroundStyle(VColor.textDim)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.white.opacity(0.045)))
        .overlay(Capsule().strokeBorder(VColor.stroke.opacity(0.9), lineWidth: 1))
        .lineLimit(1)
    }

    // MARK: - Blacklist

    private var blacklistPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            VSectionHeading(title: "Revocation Blacklist",
                            tint: blacklist.totalEntries > 0 ? VColor.danger : VColor.signal,
                            accessory: blacklist.hasExistingFiles ? "MobileIdentityData" : "No files")

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Remove Blacklist")
                        .font(.vsDisplay(25, weight: .heavy))
                        .foregroundStyle(VColor.text)
                    Text("Three revocation lists block sideloaded apps. Clearing backs each file up first, empties it, and verifies read-back.")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(VColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: -2) {
                    Text("\(blacklist.totalEntries)")
                        .font(.system(size: 36, weight: .black, design: .rounded))
                        .foregroundStyle(blacklist.totalEntries > 0 ? VColor.danger : VColor.signal)
                        .contentTransition(.numericText())
                    Text(blacklist.totalEntries == 1 ? "ENTRY" : "ENTRIES")
                        .font(.vsMono(8, weight: .semibold))
                        .tracking(1.4)
                        .foregroundStyle(VColor.muted)
                }
                .padding(.trailing, 2)
            }

            if !access.isReady {
                InsetNote(icon: "lock.fill",
                          tint: VColor.copper,
                          text: "Prepare access first. Until then the sandbox hides the MobileIdentityData files, so they read as absent.")
            }

            if let banner = blacklist.banner {
                InsetNote(icon: blacklist.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                          tint: blacklist.bannerIsError ? VColor.danger : VColor.signal,
                          text: banner)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            VStack(spacing: 0) {
                ForEach(blacklist.entries) { entry in
                    BlacklistRow(entry: entry,
                                 locked: !access.isReady,
                                 expanded: expandedID == entry.id) {
                        VHaptic.tap()
                        withAnimation(.vSpring) {
                            expandedID = expandedID == entry.id ? nil : entry.id
                        }
                    }
                    if entry.id != blacklist.entries.last?.id {
                        Rectangle()
                            .fill(VColor.stroke.opacity(0.75))
                            .frame(height: 1)
                            .padding(.leading, 34)
                    }
                }
            }
            .vInsetSurface(cornerRadius: 20)

            ActionButton(
                title: blacklist.isBusy ? "Working…" : "Clear blacklist",
                icon: "trash.fill",
                tint: VColor.danger,
                enabled: access.isReady && !blacklist.isBusy && blacklist.hasExistingFiles
            ) {
                showClearConfirm = true
            }

            HStack(spacing: 10) {
                Button {
                    VHaptic.tap()
                    blacklist.refresh()
                } label: {
                    SecondaryLabel(icon: "arrow.clockwise", title: "Refresh")
                }
                .buttonStyle(PressStyle())
                .disabled(blacklist.isBusy)
                .opacity(blacklist.isBusy ? 0.38 : 1)
                .accessibilityLabel("Refresh blacklist files")

                Menu {
                    if blacklist.backups.isEmpty {
                        Text("No backups yet")
                    } else {
                        ForEach(blacklist.backups) { backup in
                            Button("Restore \(backup.name) · \(backup.fileLabel)") {
                                pendingBlacklistRestore = backup
                            }
                        }
                        Divider()
                        Button(role: .destructive) {
                            showDeleteBackupsConfirm = true
                        } label: {
                            Label("Delete all backups", systemImage: "trash")
                        }
                    }
                } label: {
                    SecondaryLabel(icon: "clock.arrow.circlepath",
                                   title: "Backups",
                                   badge: blacklist.backups.isEmpty ? nil : "\(blacklist.backups.count)")
                }
                .frame(maxWidth: .infinity)
                .disabled(blacklist.isBusy || !access.isReady || blacklist.backups.isEmpty)
                .opacity(blacklist.isBusy || !access.isReady || blacklist.backups.isEmpty ? 0.38 : 1)
                .accessibilityLabel(blacklist.backups.isEmpty
                    ? "Restore blacklist backup — no backups yet"
                    : "Restore or delete \(blacklist.backups.count) blacklist backups")
            }

            Button {
                VHaptic.tap()
                showTrustd = true
            } label: {
                SecondaryLabel(icon: "checkmark.seal.fill",
                               title: "trustd revocation cache",
                               badge: access.isReady ? "Open" : "Locked")
            }
            .buttonStyle(PressStyle())
            .disabled(!access.isReady)
            .opacity(access.isReady ? 1 : 0.42)
            .accessibilityLabel("Open trustd revocation cache")

            Text("Backups live in Documents/BlacklistBackups. File sharing is on, so they are visible in Files → On My iPhone → Vesper. trustd's revocation caches (valid.sqlite3 and private/ocspcache.sqlite3) back up to Documents/ModBackups/Trustd instead.")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(VColor.muted.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
        }
        .panel()
    }

    // MARK: - Dock

    private func quickDock(proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 2) {
            dockButton(title: "Mods", icon: "slider.horizontal.3", active: false) {
                showMods = true
            }
            dockButton(title: "trustd", icon: "checkmark.seal.fill", active: false) {
                showTrustd = true
            }
            dockButton(title: "Checks", icon: "checklist", active: false) {
                showChecks = true
            }
            dockButton(title: "Log", icon: "terminal.fill", active: showLog) {
                withAnimation(.vSpring) { showLog.toggle() }
                if showLog {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        withAnimation(.vSoft) {
                            proxy.scrollTo("access", anchor: .top)
                        }
                    }
                }
            }
        }
        .padding(6)
        .vGlassSurface(cornerRadius: 34, interactive: false)
        .shadow(color: Color.black.opacity(0.45), radius: 18, x: 0, y: 8)
    }

    private func dockButton(title: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            VHaptic.tap()
            action()
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .symbolEffect(.bounce, value: active)
                Text(title.uppercased())
                    .font(.vsMono(8, weight: .bold))
                    .tracking(0.9)
            }
            .foregroundStyle(active ? VColor.copper : VColor.textDim)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 50)
            .background {
                if active {
                    Capsule()
                        .fill(VColor.copper.opacity(0.15))
                        .overlay(Capsule().strokeBorder(VColor.copper.opacity(0.4), lineWidth: 1))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(title)
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                VStatusDot(tint: VColor.signal, size: 4)
                Text("VESPER \(AccessModel.appVersion) · TERMINUS ANE PRIMITIVE · AGPL-3.0")
            }
            Text("Runs in-app only. Tokens and backups stay in this app's Documents folder.")
        }
        .font(.vsMono(9.5, weight: .medium))
        .tracking(0.55)
        .foregroundStyle(VColor.muted.opacity(0.82))
        .padding(.top, 2)
        .padding(.horizontal, 2)
    }
}

// MARK: - Components

struct ProgressRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let progress: Double
    let isReady: Bool
    let isBusy: Bool
    @State private var glow = false
    @State private var spin = false

    private var tint: Color {
        if isReady { return VColor.signal }
        if isBusy { return VColor.info }
        return VColor.copper
    }

    var body: some View {
        let pct = Int((progress * 100).rounded())
        let clamped = isReady ? 1 : CGFloat(max(0.015, min(progress, 1)))

        ZStack {
            Circle()
                .fill(RadialGradient(
                    colors: [tint.opacity(0.22), .clear],
                    center: .center, startRadius: 4, endRadius: 72
                ))
                .frame(width: 142, height: 142)
                .opacity(glow ? 1 : 0.55)
                .animation(reduceMotion ? nil : .easeInOut(duration: 2.2).repeatForever(autoreverses: true), value: glow)

            Circle()
                .stroke(style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [1.1, 6.4]))
                .foregroundStyle(Color.white.opacity(0.20))
                .frame(width: VMetric.ring + 18, height: VMetric.ring + 18)
                .rotationEffect(.degrees(spin ? 360 : 0))
                .animation(reduceMotion ? nil : .linear(duration: 11).repeatForever(autoreverses: false), value: spin)

            Circle()
                .fill(VColor.inkDeep.opacity(0.62))
                .padding(11)

            Circle()
                .stroke(VColor.stroke.opacity(0.95), lineWidth: 8)

            Circle()
                .trim(from: 0, to: clamped)
                .stroke(
                    AngularGradient(
                        colors: [tint.opacity(0.55), tint, Color.white.opacity(0.92), tint],
                        center: .center,
                        startAngle: .degrees(0),
                        endAngle: .degrees(360)
                    ),
                    style: StrokeStyle(lineWidth: 8, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .shadow(color: tint.opacity(0.62), radius: 10)
                .animation(reduceMotion ? nil : .spring(response: 0.62, dampingFraction: 0.84), value: progress)
                .animation(reduceMotion ? nil : .spring(response: 0.62, dampingFraction: 0.84), value: isReady)

            if isReady {
                Image(systemName: "checkmark")
                    .font(.system(size: 27, weight: .heavy))
                    .foregroundStyle(VColor.signal)
                    .shadow(color: VColor.signal.opacity(0.65), radius: 8)
                    .symbolEffect(.bounce, value: isReady)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    Text("\(pct)")
                        .font(.system(size: 24, weight: .heavy, design: .rounded))
                        .foregroundStyle(VColor.text)
                        .contentTransition(.numericText())
                    Text("%")
                        .font(.vsMono(10, weight: .bold))
                        .foregroundStyle(VColor.muted)
                }
                .animation(reduceMotion ? nil : .vSpring, value: progress)
            }
        }
        .frame(width: VMetric.ring, height: VMetric.ring)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isReady ? "Access ready" : (isBusy ? "Preparing, \(pct) percent" : "Access not prepared"))
        .onAppear {
            guard !reduceMotion else { return }
            glow = true
            spin = true
        }
    }
}

struct InsetNote: View {
    let icon: String
    let tint: Color
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(tint)
                .padding(.top, 1)
                .shadow(color: tint.opacity(0.5), radius: 4)
            Text(text)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(VColor.textDim)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(tint.opacity(0.09))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.white.opacity(0.06), .clear],
                                startPoint: .top,
                                endPoint: .center
                            )
                        )
                }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(tint.opacity(0.30), lineWidth: 1)
        }
    }
}

struct SecondaryLabel: View {
    let icon: String
    let title: String
    var badge: String? = nil

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VColor.copper)
            Text(title)
                .font(.vsRounded(14, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if let badge {
                Text(badge)
                    .font(.vsMono(9, weight: .semibold))
                    .foregroundStyle(VColor.copper)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(VColor.copper.opacity(0.15)))
                    .overlay(Capsule().strokeBorder(VColor.copper.opacity(0.3), lineWidth: 0.75))
            }
        }
        .foregroundStyle(VColor.text)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .frame(height: 48)
        .background {
            RoundedRectangle(cornerRadius: VMetric.radiusInner, style: .continuous)
                .fill(Color.white.opacity(0.05))
                .overlay {
                    RoundedRectangle(cornerRadius: VMetric.radiusInner, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.white.opacity(0.08), .clear],
                                startPoint: .top,
                                endPoint: .center
                            )
                        )
                }
        }
        .overlay {
            RoundedRectangle(cornerRadius: VMetric.radiusInner, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.18), VColor.stroke.opacity(0.85)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        }
        .contentShape(RoundedRectangle(cornerRadius: VMetric.radiusInner, style: .continuous))
    }
}

struct BlacklistRow: View {
    let entry: BlacklistEntry
    let locked: Bool
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 11) {
                    ZStack {
                        Circle()
                            .fill(statusColor.opacity(0.14))
                            .frame(width: 22, height: 22)
                        Circle()
                            .fill(statusColor)
                            .frame(width: 7, height: 7)
                            .shadow(color: statusColor.opacity(0.85), radius: 4)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name)
                            .font(.vsMono(12, weight: .semibold))
                            .foregroundStyle(VColor.text)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Text(subtitle)
                            .font(.vsMono(10, weight: .medium))
                            .foregroundStyle(VColor.muted)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9.5, weight: .heavy))
                        .foregroundStyle(expanded ? VColor.copper : VColor.muted)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.white.opacity(0.05)))
                        .overlay(Circle().strokeBorder(VColor.stroke.opacity(0.8), lineWidth: 1))
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows or hides the file's plist contents")

            if expanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(entry.path)
                            .font(.vsMono(9.5))
                            .foregroundStyle(VColor.muted.opacity(0.78))
                        Text(entry.preview.isEmpty ? "(no content to preview)" : entry.preview)
                            .font(.vsMono(10))
                            .foregroundStyle(VColor.textDim.opacity(0.9))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .padding(.horizontal, 13)
                    .padding(.bottom, 12)
                }
                .frame(maxHeight: 160)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var statusColor: Color {
        if !entry.exists { return VColor.muted.opacity(0.5) }
        if entry.readError != nil { return VColor.danger }
        return entry.entryCount > 0 ? VColor.danger : VColor.signal
    }

    private var subtitle: String {
        if let error = entry.readError { return "unreadable · \(error)" }
        if !entry.exists {
            return locked ? "hidden until access is prepared" : "not present on this build"
        }
        if entry.entryCount == 0 { return "empty · \(formattedBytes)" }
        return "\(entry.entryCount) \(entry.entryCount == 1 ? "entry" : "entries") · \(formattedBytes)"
    }

    private var formattedBytes: String {
        if entry.byteCount < 1024 { return "\(entry.byteCount) B" }
        return String(format: "%.1f KB", Double(entry.byteCount) / 1024)
    }
}
