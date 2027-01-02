import SwiftUI

struct ChecksSheet: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var blacklist: BlacklistStore
    @Environment(\.dismiss) private var dismiss
    @State private var items: [CheckItem] = []
    @State private var isRunning = false
    @State private var runGeneration = 0

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                        .vReveal(delay: 0.0)

                    Text("A read-only snapshot of the device, runtime state and revocation lists. Nothing here changes the device.")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(VColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .vReveal(delay: 0.04)

                    if !items.isEmpty {
                        HStack(spacing: 7) {
                            statChip(count(.pass), label: "PASS", tint: VColor.signal)
                            statChip(count(.warn), label: "WARN", tint: VColor.copper)
                            statChip(count(.fail), label: "FAIL", tint: VColor.danger)
                            statChip(count(.info), label: "INFO", tint: VColor.info)
                            Spacer(minLength: 0)
                        }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }

                    if items.isEmpty && isRunning {
                        HStack(spacing: 12) {
                            ProgressView()
                                .tint(VColor.copper)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("RUNNING DIAGNOSTICS")
                                    .font(.vsMono(9, weight: .bold))
                                    .tracking(1.4)
                                    .foregroundStyle(VColor.copper)
                                Text("Sampling device, runtime and revocation state…")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(VColor.muted)
                            }
                            Spacer(minLength: 0)
                        }
                        .panel(padding: 16)
                        .transition(.opacity)
                    } else if !items.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                CheckRow(item: item)
                                if index < items.count - 1 {
                                    Rectangle()
                                        .fill(VColor.stroke.opacity(0.75))
                                        .frame(height: 1)
                                        .padding(.leading, 60)
                                }
                            }
                        }
                        .panel(padding: 0)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }

                    ActionButton(title: isRunning ? "Checking…" : "Run checks again",
                                 icon: "arrow.clockwise",
                                 tint: VColor.info,
                                 filled: false,
                                 enabled: !isRunning) {
                        refresh()
                    }
                    .vReveal(delay: 0.08)
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .onAppear { refresh() }
        .onDisappear { runGeneration += 1 }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VTileIcon(icon: "checklist", tint: VColor.info, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text("DIAGNOSTICS // READ-ONLY")
                    .font(.vsMono(8.5, weight: .bold))
                    .tracking(1.45)
                    .foregroundStyle(VColor.muted)
                Text("Checks")
                    .font(.vsDisplay(28, weight: .heavy))
                    .foregroundStyle(VColor.text)
            }
            Spacer(minLength: 4)
            VCloseButton(title: "Done", icon: "chevron.down") {
                dismiss()
            }
        }
        .padding(.top, 4)
    }

    private func count(_ status: CheckItem.Status) -> Int {
        items.reduce(0) { total, item in
            let match: Bool
            switch (item.status, status) {
            case (.pass, .pass), (.warn, .warn), (.fail, .fail), (.info, .info):
                match = true
            default:
                match = false
            }
            return total + (match ? 1 : 0)
        }
    }

    private func statChip(_ value: Int, label: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Text("\(value)")
                .font(.system(size: 13.5, weight: .heavy, design: .rounded))
                .contentTransition(.numericText())
            Text(label)
                .font(.vsMono(8, weight: .bold))
                .tracking(1.1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Capsule().fill(tint.opacity(0.12)))
        .overlay(Capsule().strokeBorder(tint.opacity(0.35), lineWidth: 1))
    }

    private func refresh() {
        guard !isRunning else { return }
        runGeneration += 1
        let gen = runGeneration
        isRunning = true
        let snapshot = DeviceChecks.AccessSnapshot(access: access)
        blacklist.refresh()
        DispatchQueue.global(qos: .userInitiated).async {
            let collected = DeviceChecks.collect(snapshot: snapshot)
            DispatchQueue.main.async {
                guard runGeneration == gen else { return }
                withAnimation(.vSoft) {
                    items = collected
                    isRunning = false
                }
            }
        }
    }
}

struct CheckRow: View {
    let item: CheckItem

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(tint.opacity(0.13))
                    .frame(width: 32, height: 32)
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(tint)
                    .shadow(color: tint.opacity(0.45), radius: 4)
            }
            .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.vsRounded(14.5, weight: .bold))
                    .foregroundStyle(VColor.text)
                Text(item.detail)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(VColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }

    private var icon: String {
        switch item.status {
        case .pass: return "checkmark.circle.fill"
        case .warn: return "exclamationmark.triangle.fill"
        case .fail: return "xmark.octagon.fill"
        case .info: return "info.circle.fill"
        }
    }

    private var tint: Color {
        switch item.status {
        case .pass: return VColor.signal
        case .warn: return VColor.copper
        case .fail: return VColor.danger
        case .info: return VColor.info
        }
    }
}
