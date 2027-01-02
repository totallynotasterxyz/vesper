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
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    accessPanel
                    PendingRebootBanner()
                    offsetsPanel
                    modsPanel
                    blacklistPanel
                    footer
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 10)
                .padding(.bottom, 40)
            }
            .scrollIndicators(.hidden)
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
                MisDBLocations.invalidateDiscoveryCache()
                blacklist.refresh()
                refreshModStates()
            }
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

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Vesper")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(VColor.text)
                    Text("v\(AccessModel.appVersion)")
                        .font(.vsMono(10, weight: .medium))
                        .foregroundStyle(VColor.muted)
                }
                Spacer()
                if access.isReady {
                    TagPill(text: "Access live", tint: VColor.signal)
                        .transition(.opacity)
                }
                TagPill(text: "iOS \(access.osVersion)", tint: VColor.copper)
            }
            Text(access.deviceLine)
                .font(.vsMono(10.5))
                .foregroundStyle(VColor.muted)
        }
        .padding(.top, 4)
    }

    // MARK: - Access

    private var accessPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            VSectionLabel(title: "Terminus access",
                          tint: access.isReady ? VColor.signal : VColor.copper,
                          trailing: access.isReady ? "Online" : (access.isPreparing ? "Working" : "Offline"))
            HStack(alignment: .center, spacing: 16) {
                ProgressRing(progress: access.progress,
                             isReady: access.isReady,
                             isBusy: access.isPreparing)
                VStack(alignment: .leading, spacing: 5) {
                    Text(accessTitle)
                        .font(.system(size: 17, weight: .semibold, design: .default))
                        .foregroundStyle(VColor.text)
                    Text(access.statusLine)
                        .font(.system(size: 13))
                        .foregroundStyle(access.lastError == nil ? VColor.muted : VColor.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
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
                Button {
                    withAnimation(.easeOut(duration: 0.22)) { showLog.toggle() }
                } label: {
                    UtilityButtonLabel(title: showLog ? "Hide log" : "Log (\(access.logs.count))",
                                       icon: showLog ? "chevron.up" : "chevron.down",
                                       tint: showLog ? VColor.copper : VColor.muted)
                }
                .buttonStyle(PressStyle())

                Button {
                    showChecks = true
                } label: {
                    UtilityButtonLabel(title: "Checks", icon: "checklist", tint: VColor.muted)
                }
                .buttonStyle(PressStyle())
                .accessibilityLabel("Open device checks")

                Spacer(minLength: 0)

                if access.lastError != nil || access.attemptsBlocked || access.ownershipGuardTripped {
                    Button {
                        access.resetAttempts()
                    } label: {
                        UtilityButtonLabel(title: "Reset", icon: "arrow.counterclockwise", tint: VColor.copper)
                    }
                    .buttonStyle(PressStyle())
                    .accessibilityLabel("Reset Terminus attempts")
                }
            }

            if showLog {
                VStack(spacing: 0) {
                    HStack {
                        Text("TERMINUS LOG")
                            .font(.vsMono(9.5, weight: .semibold))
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
                                        .font(.vsMono(10.5, weight: .medium))
                                }
                                .foregroundStyle(logCopied ? VColor.signal : VColor.copper)
                                .padding(.vertical, 5)
                                .padding(.leading, 10)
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
                        .fill(VColor.stroke)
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
                                            .foregroundStyle(item.element.hasPrefix("—") ? VColor.copper : VColor.muted)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .id(item.offset)
                                    }
                                }
                            }
                            .padding(12)
                        }
                        .frame(maxHeight: 170)
                        .onChange(of: access.logs.count) { _, count in
                            if count > 0 {
                                proxy.scrollTo(count - 1, anchor: .bottom)
                            }
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: VMetric.radiusInner, style: .continuous).fill(VColor.inset))
                .overlay(RoundedRectangle(cornerRadius: VMetric.radiusInner, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
                .textSelection(.enabled)
                .transition(.opacity)
            }
        }
        .panel()
    }

    private var accessTitle: String {
        if access.isReady { return "Access ready" }
        if access.isPreparing { return "Working…" }
        if access.supported && access.attemptsBlocked { return "Access paused" }
        return "Access not prepared"
    }

    private var accessButtonTitle: String {
        if access.isReady { return "Access Ready" }
        if access.isPreparing { return "Preparing…" }
        return "Prepare Access"
    }

    private func copyDiagnostics() {
        UIPasteboard.general.string = access.diagnosticsText()
        withAnimation(.easeOut(duration: 0.16)) { logCopied = true }
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { logCopied = false }
        }
    }

    // MARK: - Offsets

    private var offsetsPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            VSectionLabel(title: "Device", tint: VColor.info, trailing: profileTagText,
                          trailingTint: profileTagTint)
            VStack(spacing: 9) {
                KeyRow(label: "DEVICE", value: "\(access.machine) · iOS \(access.osVersion)")
                KeyRow(label: "BUILD", value: access.build)
                KeyRow(label: "PROFILE", value: access.profileSummary,
                       tint: access.supported ? VColor.copper : VColor.danger)
                KeyRow(label: "TOKENS",
                       value: access.tokensCached ? "Cached for this boot" : "None",
                       tint: access.tokensCached ? VColor.signal : VColor.muted)
            }
            Text("The profile is selected from hw.machine + kern.osversion. Builds without a built-in row are derived on-device from the exact kernelcache — no offsets to enter by hand. Tokens are issued once per boot and re-used on relaunch.")
                .font(.system(size: 12.5))
                .foregroundStyle(VColor.muted)
                .fixedSize(horizontal: false, vertical: true)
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
            VSectionLabel(title: "Mods", tint: VColor.copper,
                          trailing: modsActiveCount > 0 ? "\(modsActiveCount) active" : "Ready",
                          trailingTint: modsActiveCount > 0 ? VColor.signal : VColor.muted)
            Text("Mis.db bypass, trustd cache, Apps & Profiles, Plist Editor, Mod Presets, UI overrides and the 3-app limit. Originals are backed up to Documents/ModBackups first.")
                .font(.system(size: 12.5))
                .foregroundStyle(VColor.muted)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                miniTag("Apps")
                miniTag("Plist")
                miniTag("Tones")
                miniTag("Presets")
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
                showSpringBoard = true
            } label: {
                SecondaryLabel(icon: "house", title: "SpringBoard Tweaks")
            }
            .buttonStyle(PressStyle())
            .accessibilityLabel("Open SpringBoard Tweaks")
        }
        .panel()
    }

    private func miniTag(_ text: String) -> some View {
        Text(text)
            .font(.vsMono(9.5, weight: .medium))
            .foregroundStyle(VColor.muted)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(VColor.inset))
            .overlay(Capsule().strokeBorder(VColor.stroke, lineWidth: 1))
            .lineLimit(1)
    }

    // MARK: - Blacklist

    private var blacklistPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            VSectionLabel(title: "Blacklist", tint: VColor.danger,
                          trailing: "\(blacklist.totalEntries) \(blacklist.totalEntries == 1 ? "entry" : "entries")",
                          trailingTint: blacklist.totalEntries > 0 ? VColor.danger : VColor.signal)
            Text("MobileIdentityData revocation lists that block sideloaded apps. Clearing backs each file up to Documents/BlacklistBackups first, then empties and verifies it.")
                .font(.system(size: 12.5))
                .foregroundStyle(VColor.muted)
                .fixedSize(horizontal: false, vertical: true)

            if !access.isReady {
                InsetNote(icon: "lock.fill",
                          tint: VColor.copper,
                          text: "Prepare access first. Until then the sandbox hides the MobileIdentityData files, so they read as absent.")
            }

            if let banner = blacklist.banner {
                InsetNote(icon: blacklist.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                          tint: blacklist.bannerIsError ? VColor.danger : VColor.signal,
                          text: banner)
            }

            VStack(spacing: 0) {
                ForEach(blacklist.entries) { entry in
                    BlacklistRow(entry: entry,
                                 locked: !access.isReady,
                                 expanded: expandedID == entry.id) {
                        withAnimation(.easeOut(duration: 0.2)) {
                            expandedID = expandedID == entry.id ? nil : entry.id
                        }
                    }
                    if entry.id != blacklist.entries.last?.id {
                        Rectangle()
                            .fill(VColor.stroke)
                            .frame(height: 1)
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: VMetric.radiusInner, style: .continuous).fill(VColor.inset))
            .overlay(RoundedRectangle(cornerRadius: VMetric.radiusInner, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))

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
                showTrustd = true
            } label: {
                SecondaryLabel(icon: "checkmark.seal", title: "trustd revocation cache…")
            }
            .buttonStyle(PressStyle())
            .disabled(!access.isReady)
            .opacity(access.isReady ? 1 : 0.38)

            Text("Backups live in Documents/BlacklistBackups. File sharing is on, so they are visible in Files → On My iPhone → Vesper. trustd's revocation caches (valid.sqlite3 and private/ocspcache.sqlite3) back up to Documents/ModBackups/Trustd instead.")
                .font(.system(size: 11.5))
                .foregroundStyle(VColor.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .panel()
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("VESPER \(AccessModel.appVersion) · TERMINUS ANE PRIMITIVE · AGPL-3.0")
            Text("Runs in-app only. Tokens and backups stay in this app's Documents folder.")
        }
        .font(.vsMono(10))
        .tracking(0.6)
        .foregroundStyle(VColor.muted.opacity(0.85))
        .padding(.top, 4)
    }
}

// MARK: - Components

struct UtilityButtonLabel: View {
    let title: String
    let icon: String
    var tint: Color = VColor.muted

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .bold))
            Text(title)
                .font(.vsMono(10.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(VColor.raised)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(VColor.stroke, lineWidth: 1)
        )
    }
}

struct ProgressRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let progress: Double
    let isReady: Bool
    let isBusy: Bool

    var body: some View {
        let pct = Int((progress * 100).rounded())
        ZStack {
            Circle()
                .stroke(VColor.stroke, lineWidth: 6)
            Circle()
                .trim(from: 0, to: isReady ? 1 : CGFloat(max(0.015, min(progress, 1))))
                .stroke(isReady ? VColor.signal : VColor.copper,
                        style: StrokeStyle(lineWidth: 6, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.45), value: progress)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.45), value: isReady)

            if isReady {
                Image(systemName: "checkmark")
                    .font(.system(size: 22, weight: .heavy))
                    .foregroundStyle(VColor.signal)
                    .transition(.scale.combined(with: .opacity))
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    Text("\(pct)")
                        .font(.vsMono(19, weight: .semibold))
                        .foregroundStyle(VColor.text)
                    Text("%")
                        .font(.vsMono(10, weight: .medium))
                        .foregroundStyle(VColor.muted)
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: progress)
            }
        }
        .frame(width: VMetric.ring, height: VMetric.ring)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isReady ? "Access ready" : (isBusy ? "Preparing, \(pct) percent" : "Access not prepared"))
    }
}

struct InsetNote: View {
    let icon: String
    let tint: Color
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(VColor.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(tint.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(tint.opacity(0.30), lineWidth: 1))
    }
}

struct SecondaryLabel: View {
    let icon: String
    let title: String
    var badge: String? = nil

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(VColor.muted)
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if let badge {
                Text(badge)
                    .font(.vsMono(9.5, weight: .semibold))
                    .foregroundStyle(VColor.copper)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(VColor.copper.opacity(0.14)))
            }
        }
        .foregroundStyle(VColor.text)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .frame(height: 44)
        .background(RoundedRectangle(cornerRadius: VMetric.radiusInner, style: .continuous).fill(VColor.raised))
        .overlay(RoundedRectangle(cornerRadius: VMetric.radiusInner, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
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
                HStack(spacing: 10) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name)
                            .font(.vsMono(12, weight: .semibold))
                            .foregroundStyle(VColor.text)
                        Text(subtitle)
                            .font(.vsMono(10.5))
                            .foregroundStyle(VColor.muted)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(VColor.muted)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows or hides the file's plist contents")

            if expanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(entry.path)
                            .font(.vsMono(9.5))
                            .foregroundStyle(VColor.muted.opacity(0.75))
                        Text(entry.preview.isEmpty ? "(no content to preview)" : entry.preview)
                            .font(.vsMono(10))
                            .foregroundStyle(VColor.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                }
                .frame(maxHeight: 160)
                .transition(.opacity)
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
