import Foundation
import SwiftUI
import UIKit

/// Access tab: the one-screen control surface for the Terminus link,
/// quick tools and compact device telemetry.
struct AccessTab: View {
    @EnvironmentObject private var access: AccessModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var didRestore = false
    @State private var showPrepareConfirm = false
    @State private var showChecks = false
    @State private var showSpringBoard = false
    @State private var showLog = false
    @State private var logCopied = false
    @State private var copyResetTask: Task<Void, Never>?

    private var canReset: Bool {
        access.lastError != nil || access.attemptsBlocked || access.ownershipGuardTripped
    }

    var body: some View {
        NavigationStack {
            ZStack {
                VBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        statusStrip
                            .vReveal(0)
                        accessPanel
                            .vReveal(1)
                        PendingRebootBanner()
                        devicePanel
                            .vReveal(2)
                        footer
                            .vReveal(3)
                    }
                    .padding(.horizontal, VMetric.gutter)
                    .padding(.top, 2)
                    .padding(.bottom, 28)
                }
                .scrollIndicators(.hidden)
            }
            .navigationTitle("Vesper")
            .navigationBarTitleDisplayMode(.large)
        }
        .onAppear {
            guard !didRestore else { return }
            didRestore = true
            access.restoreCachedIfPossible()
        }
        .onDisappear {
            copyResetTask?.cancel()
            if logCopied { logCopied = false }
        }
        .alert("Run Terminus?", isPresented: $showPrepareConfirm) {
            Button("Run Terminus", role: .destructive) {
                access.prepare()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Terminus uses the ANE bug to read and write kernel memory and issue sandbox tokens for / and /private/var. A failed run can restart the device, and two interrupted runs in a row pause the exploit until you reset attempts. Keep Vesper in the foreground until it finishes.")
        }
        .sheet(isPresented: $showChecks) {
            ChecksSheet()
        }
        .sheet(isPresented: $showSpringBoard) {
            SpringBoardQuickSheet()
        }
    }

    // MARK: - Status strip

    private var statusStrip: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(access.isReady ? VColor.signal : (access.isPreparing ? VColor.copper : VColor.muted.opacity(0.6)))
                .frame(width: 6, height: 6)
            Text("v\(AccessModel.appVersion) · \(access.deviceLine)")
                .font(.vsMono(10.5, weight: .medium))
                .foregroundStyle(VColor.muted)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Spacer(minLength: 0)
        }
    }

    // MARK: - Access

    private var accessPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            VSectionLabel(title: "Terminus access",
                          tint: access.isReady ? VColor.signal : VColor.copper,
                          trailing: access.isReady ? "Online" : (access.isPreparing ? "Working" : "Offline"),
                          trailingTint: access.isReady ? VColor.signal : (access.isPreparing ? VColor.copper : VColor.muted))

            HStack(alignment: .center, spacing: 16) {
                ProgressRing(progress: access.progress,
                             isReady: access.isReady,
                             isBusy: access.isPreparing)
                VStack(alignment: .leading, spacing: 4) {
                    Text(accessTitle)
                        .font(.system(size: 18, weight: .semibold))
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
                    withAnimation(reduceMotion ? nil : .vSoft) { showLog.toggle() }
                } label: {
                    QuickActionLabel(title: "Log",
                                     icon: showLog ? "chevron.up" : "terminal",
                                     active: showLog)
                        .vGlassControl(cornerRadius: 12)
                }
                .buttonStyle(PressStyle())
                .accessibilityLabel(showLog ? "Hide Terminus log" : "Show Terminus log")

                Button {
                    showChecks = true
                } label: {
                    QuickActionLabel(title: "Checks", icon: "checklist")
                        .vGlassControl(cornerRadius: 12)
                }
                .buttonStyle(PressStyle())
                .accessibilityLabel("Open device checks")

                Button {
                    showSpringBoard = true
                } label: {
                    QuickActionLabel(title: "SpringBoard", icon: "house")
                        .vGlassControl(cornerRadius: 12)
                }
                .buttonStyle(PressStyle())
                .accessibilityLabel("Open SpringBoard quick tweaks")
            }

            if canReset {
                Button {
                    access.resetAttempts()
                } label: {
                    SecondaryLabel(icon: "arrow.counterclockwise", title: "Reset Terminus attempts")
                }
                .buttonStyle(PressStyle())
                .accessibilityLabel("Reset Terminus attempts")
            }

            if showLog {
                logConsole
                    .transition(.opacity)
            }
        }
        .panel()
        .animation(reduceMotion ? nil : .vSpring, value: access.isReady)
        .animation(reduceMotion ? nil : .vSpring, value: access.isPreparing)
        .animation(reduceMotion ? nil : .vSpring, value: access.attemptsBlocked)
        .animation(reduceMotion ? nil : .vSpring, value: access.ownershipGuardTripped)
    }

    private var logConsole: some View {
        VStack(spacing: 0) {
            HStack {
                Text("TERMINUS LOG · \(access.logs.count)")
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
                            Text(logCopied ? "Copied" : "Copy")
                                .font(.vsMono(10.5, weight: .medium))
                        }
                        .foregroundStyle(logCopied ? VColor.signal : VColor.copper)
                        .padding(.vertical, 6)
                        .padding(.leading, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy diagnostics and log to clipboard")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .padding(.top, 6)
            .padding(.bottom, 4)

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
        withAnimation(reduceMotion ? nil : .vSoft) { logCopied = true }
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .vSoft) { logCopied = false }
        }
    }

    // MARK: - Device

    private var devicePanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            VSectionLabel(title: "Device", tint: VColor.info, trailing: profileTagText,
                          trailingTint: profileTagTint)

            LazyVGrid(columns: [
                GridItem(.flexible(), spacing: 10),
                GridItem(.flexible(), spacing: 10)
            ], spacing: 10) {
                VStatTile(label: "Device",
                          value: access.machine,
                          detail: "iOS \(access.osVersion)")
                VStatTile(label: "Build", value: access.build)
                VStatTile(label: "Profile",
                          value: access.profileSummary,
                          tint: access.supported ? VColor.copper : VColor.danger)
                VStatTile(label: "Tokens",
                          value: access.tokensCached ? "Cached" : "None",
                          detail: access.tokensCached ? "This boot" : "Not issued",
                          tint: access.tokensCached ? VColor.signal : VColor.muted)
            }

            Text("Profile comes from hw.machine + kern.osversion. Builds without a built-in row derive offsets on-device from the exact kernelcache; tokens are issued once per boot.")
                .font(.system(size: 11.5))
                .foregroundStyle(VColor.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .panel(padding: 14)
    }

    private var profileTagText: String {
        if !access.supported { return "Unsupported" }
        return access.profileIsStatic ? "Built-in" : "Kernelcache KPF"
    }

    private var profileTagTint: Color {
        if !access.supported { return VColor.danger }
        return access.profileIsStatic ? VColor.info : VColor.copper
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("VESPER \(AccessModel.appVersion) · TERMINUS ANE PRIMITIVE · AGPL-3.0")
            Text("Runs in-app only. Tokens and backups stay in this app's Documents folder.")
        }
        .font(.vsMono(10))
        .tracking(0.6)
        .foregroundStyle(VColor.muted)
        .padding(.top, 2)
    }
}

// MARK: - Components

struct ProgressRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let progress: Double
    let isReady: Bool
    let isBusy: Bool

    var body: some View {
        let pct = Int((progress * 100).rounded())
        let tint = isReady ? VColor.signal : VColor.copper
        ZStack {
            Circle()
                .stroke(VColor.stroke, lineWidth: 6)
            Circle()
                .trim(from: 0, to: isReady ? 1 : CGFloat(max(0.015, min(progress, 1))))
                .stroke(tint, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .shadow(color: tint.opacity(isReady || isBusy ? 0.38 : 0), radius: 7)
                .animation(reduceMotion ? nil : .vSpring, value: progress)

            if isReady {
                Image(systemName: "checkmark")
                    .font(.system(size: 24, weight: .heavy))
                    .foregroundStyle(VColor.signal)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    Text("\(pct)")
                        .font(.vsMono(21, weight: .semibold))
                        .foregroundStyle(VColor.text)
                        .contentTransition(.numericText())
                    Text("%")
                        .font(.vsMono(10, weight: .medium))
                        .foregroundStyle(VColor.muted)
                }
                .animation(reduceMotion ? nil : .vSnap, value: pct)
            }
        }
        .frame(width: VMetric.ring, height: VMetric.ring)
        .animation(reduceMotion ? nil : .vSpring, value: isReady)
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
                            .foregroundStyle(VColor.muted)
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
