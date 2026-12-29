import SwiftUI

/// Opt-in experimental RemoteCall panel. Reuses Vesper's existing panel,
/// typography, color and button tokens instead of introducing a new visual
/// language. Phase 1 exposes profile state, Connect & Test, Disconnect and the
/// confirmed one-way respring experiment.
struct RemoteCallPanel: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var remoteCall: RemoteCallController
    @EnvironmentObject private var remoteProfile: RemoteProfileStore

    @State private var showRespringConfirm = false
    @State private var showLog = false

    private var canConnect: Bool {
        remoteCall.optIn && access.isReady && remoteProfile.isApplied &&
            !remoteProfile.isBusy && !remoteCall.isBusy && !remoteCall.respringSent
    }

    private var canRefresh: Bool {
        !remoteProfile.isBusy && !remoteCall.blocksProfileRefresh && !remoteProfile.machine.isEmpty
    }

    private var optInLocked: Bool {
        remoteCall.isConnected || remoteCall.isConnecting ||
            remoteCall.isDisconnecting || remoteCall.isRespawning
    }

    private var statusTagText: String {
        if remoteCall.isRespawning { return "Respawning" }
        if remoteCall.isDisconnecting { return "Tearing down" }
        if remoteCall.isConnecting { return "Connecting" }
        if remoteCall.isConnected { return "Connected" }
        if remoteCall.respringSent { return "Relaunch required" }
        return remoteCall.optIn ? "Opted in" : "Off"
    }

    private var statusTagTint: Color {
        if remoteCall.isConnected { return VColor.signal }
        if remoteCall.lastError != nil { return VColor.danger }
        if remoteCall.respringSent { return VColor.info }
        if remoteCall.isBusy { return VColor.info }
        return VColor.copper
    }

    private var connectTitle: String {
        if remoteCall.isConnecting { return "Connecting…" }
        if remoteCall.isDisconnecting { return "Disconnecting…" }
        if remoteCall.isRespawning { return "Respawning…" }
        if remoteCall.respringSent { return "Relaunch required" }
        return "Connect & Test"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            intro
            optInCard
            profileRows
            statusNotes
            actions
            logDisclosure
        }
        .panel()
        .alert("Respring via RemoteCall?", isPresented: $showRespringConfirm) {
            Button("Send exit(0) to SpringBoard", role: .destructive) {
                remoteCall.respring()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Experimental and unproven: RemoteCall asks SpringBoard to call exit(0), so launchd should relaunch it and close apps. The session is abandoned without teardown because SpringBoard is expected to exit; if it does not, SpringBoard may be left with a broken session until a respring or reboot. Save anything important first.")
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("RemoteCall")
                .font(.system(size: 22, weight: .semibold, design: .serif))
                .foregroundStyle(VColor.text)
            Text("EXPERIMENTAL")
                .font(.vsMono(9, weight: .semibold))
                .tracking(1.3)
                .foregroundStyle(VColor.danger)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(VColor.danger.opacity(0.12)))
                .overlay(Capsule().strokeBorder(VColor.danger.opacity(0.35), lineWidth: 1))
            Spacer(minLength: 4)
            TagPill(text: statusTagText, tint: statusTagTint)
        }
    }

    private var intro: some View {
        Text("An opt-in, Terminus-backed RemoteCall session into SpringBoard using a verified lara-f2 signed offsets profile. This phase is transport only: any effect is memory-only and is lost on respring or reboot. The feature stays off until you enable it below.")
            .font(.system(size: 13))
            .foregroundStyle(VColor.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var optInCard: some View {
        Toggle(isOn: $remoteCall.optIn) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Enable experimental RemoteCall")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(VColor.text)
                Text("Off by default. Keeps a kernel-session lease only while a session is live.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(VColor.copper)
        .disabled(optInLocked)
        .opacity(optInLocked ? 0.7 : 1)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(VColor.inset))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
        .accessibilityHint("Off by default. Keeps a kernel-session lease only while a session is live.")
    }

    private var profileRows: some View {
        VStack(alignment: .leading, spacing: 9) {
            KeyRow(label: "DEVICE", value: remoteProfile.identityLine)
            KeyRow(label: "PROFILE", value: remoteProfile.stateLabel,
                   tint: remoteProfile.isApplied ? VColor.signal
                        : (remoteProfile.isBusy ? VColor.info : VColor.copper))
            KeyRow(label: "SOURCE", value: remoteProfile.sourceLabel)
            KeyRow(label: "CACHE", value: remoteProfile.cacheLabel,
                   tint: remoteProfile.cachePresent ? VColor.text : VColor.muted)
            if let summary = remoteProfile.lastRefreshSummary {
                KeyRow(label: "LAST FETCH", value: summary)
            }
            if remoteCall.isConnected || remoteCall.leaseHeld {
                KeyRow(label: "SESSION",
                       value: "SpringBoard · pid \(remoteCall.targetPID)",
                       tint: VColor.signal)
                KeyRow(label: "TASK", value: String(format: "0x%llx", remoteCall.targetTaskAddr))
            }
            if remoteCall.leaseHeld {
                KeyRow(label: "LEASE", value: "Kernel session held", tint: VColor.signal)
            }
            Text(remoteProfile.statusLine)
                .font(.system(size: 12))
                .foregroundStyle(VColor.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 1)
        }
    }

    @ViewBuilder
    private var statusNotes: some View {
        if !remoteProfile.isApplied && !remoteProfile.isBusy {
            InsetNote(icon: "checkmark.seal.fill",
                      tint: VColor.copper,
                      text: "No verified signed profile is applied for this build. Tap Refresh profile while online; Vesper checks the Ed25519 signature, machine/build identity and kernel UUID before caching or applying it.")
        }
        if !access.isReady {
            InsetNote(icon: "lock.fill",
                      tint: VColor.copper,
                      text: "Prepare Access first. RemoteCall acquires a persistent kernel-session lease and needs Terminus live.")
        }
        if remoteCall.blocksProfileRefresh && !remoteProfile.isBusy {
            Text("Disconnect RemoteCall before refreshing offsets.")
                .font(.system(size: 12))
                .foregroundStyle(VColor.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let error = remoteProfile.lastError, !error.isEmpty {
            InsetNote(icon: "exclamationmark.triangle.fill",
                      tint: VColor.danger,
                      text: error)
        }
        if let error = remoteCall.lastError, !error.isEmpty {
            InsetNote(icon: "exclamationmark.triangle.fill",
                      tint: VColor.danger,
                      text: error)
        }
        if remoteCall.respringSent {
            InsetNote(icon: "arrow.clockwise.circle.fill",
                      tint: VColor.info,
                      text: remoteCall.statusLine)
        } else if !remoteCall.isConnected && remoteCall.statusLine != "Not connected." &&
                    remoteCall.lastError == nil && !remoteCall.respringSent {
            Text(remoteCall.statusLine)
                .font(.system(size: 12.5))
                .foregroundStyle(VColor.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var actions: some View {
        if remoteCall.isConnected {
            ActionButton(
                title: "Disconnect",
                icon: "xmark.circle.fill",
                tint: VColor.danger,
                filled: false,
                enabled: !remoteCall.isDisconnecting
            ) {
                remoteCall.disconnect()
            }
            ActionButton(
                title: "Respring via RemoteCall",
                icon: "arrow.clockwise.circle.fill",
                tint: VColor.danger,
                enabled: remoteCall.canRespring
            ) {
                showRespringConfirm = true
            }
        } else {
            ActionButton(
                title: connectTitle,
                icon: "bolt.horizontal.circle.fill",
                tint: VColor.copper,
                enabled: canConnect && !remoteCall.isBusy
            ) {
                remoteCall.connect(access: access, profile: remoteProfile)
            }
        }

        HStack(spacing: 10) {
            Button {
                remoteProfile.refresh(blockedBy: remoteCall)
            } label: {
                SecondaryLabel(icon: "arrow.clockwise",
                               title: remoteProfile.isRefreshing ? "Refreshing…" : "Refresh profile")
            }
            .buttonStyle(PressStyle())
            .disabled(!canRefresh)
            .opacity(canRefresh ? 1 : 0.38)
            .accessibilityLabel("Refresh signed offsets profile")

            if remoteCall.isConnecting || remoteCall.isDisconnecting || remoteCall.isRespawning {
                Button {
                    remoteCall.disconnect()
                } label: {
                    SecondaryLabel(icon: "xmark",
                                   title: remoteCall.isConnecting ? "Cancel" : "Working…")
                }
                .buttonStyle(PressStyle())
                .disabled(!remoteCall.isConnecting)
                .opacity(remoteCall.isConnecting ? 1 : 0.38)
                .accessibilityLabel(remoteCall.isConnecting
                                    ? "Cancel RemoteCall connect"
                                    : "RemoteCall teardown in progress")
            }
        }
    }

    private var logDisclosure: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeOut(duration: 0.2)) { showLog.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showLog ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                    Text(showLog ? "Hide RemoteCall log" : "Show RemoteCall log (\(remoteCall.logs.count))")
                        .font(.vsMono(11, weight: .medium))
                }
                .foregroundStyle(VColor.muted)
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showLog ? "Hide RemoteCall log" : "Show RemoteCall log")

            if showLog {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if remoteCall.logs.isEmpty {
                            Text("No RemoteCall activity yet.")
                                .font(.vsMono(11))
                                .foregroundStyle(VColor.muted)
                        } else {
                            ForEach(Array(remoteCall.logs.enumerated()), id: \.offset) { item in
                                Text(item.element)
                                    .font(.vsMono(10.5))
                                    .foregroundStyle(VColor.muted)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(12)
                }
                .frame(maxHeight: 160)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(VColor.inset))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
                .textSelection(.enabled)
            }
        }
    }
}
