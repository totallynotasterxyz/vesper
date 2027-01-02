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
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Checks")
                            .font(.system(size: 30, weight: .semibold, design: .rounded))
                            .foregroundStyle(VColor.text)
                        Spacer()
                        Button("Done") { dismiss() }
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .foregroundStyle(VColor.copper)
                            .buttonStyle(.plain)
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    }
                    .padding(.top, 6)

                    Text("A read-only snapshot of the device, runtime state and revocation lists. Nothing here changes the device.")
                        .font(.system(size: 13))
                        .foregroundStyle(VColor.muted)
                        .fixedSize(horizontal: false, vertical: true)

                    if items.isEmpty && isRunning {
                        HStack(spacing: 10) {
                            ProgressView()
                                .tint(VColor.copper)
                            Text("Running checks…")
                                .font(.vsMono(11.5))
                                .foregroundStyle(VColor.muted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .panel(padding: 16)
                    } else if !items.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                CheckRow(item: item)
                                if index < items.count - 1 {
                                    Rectangle()
                                        .fill(VColor.stroke)
                                        .frame(height: 1)
                                }
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(VColor.panel))
                        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
                    }

                    ActionButton(title: isRunning ? "Checking…" : "Run checks again",
                                 icon: "arrow.clockwise",
                                 filled: false,
                                 enabled: !isRunning) {
                        refresh()
                    }
                }
                .padding(.horizontal, VMetric.gutter)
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
                items = collected
                isRunning = false
            }
        }
    }
}

struct CheckRow: View {
    let item: CheckItem

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 22)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.system(size: 14.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(VColor.text)
                Text(item.detail)
                    .font(.system(size: 12.5))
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
