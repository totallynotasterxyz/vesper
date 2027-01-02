import Foundation
import SwiftUI

/// Tracks which system domains were modified during the current app session
/// and what reload step is recommended (reboot, respring, or app relaunch).
enum PendingReloadKind: Int, Comparable, Sendable {
    case appRelaunch = 1
    case respring = 2
    case reboot = 3

    static func < (lhs: PendingReloadKind, rhs: PendingReloadKind) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var label: String {
        switch self {
        case .appRelaunch: return "relaunch app"
        case .respring: return "respring"
        case .reboot: return "reboot"
        }
    }
}

struct PendingChange: Identifiable, Hashable, Sendable {
    let id: String
    let subsystem: String
    let kind: PendingReloadKind

    static let notificationName = Notification.Name("VesperPendingReloadDidChange")

    nonisolated static func post(subsystem: String, kind: PendingReloadKind) {
        NotificationCenter.default.post(
            name: notificationName,
            object: nil,
            userInfo: ["subsystem": subsystem, "kind": kind.rawValue]
        )
    }
}

@MainActor
final class PendingRebootStore: ObservableObject {
    @Published private(set) var changes: [PendingChange] = []
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(
            forName: PendingChange.notificationName,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let subsystem = note.userInfo?["subsystem"] as? String,
                  let raw = note.userInfo?["kind"] as? Int,
                  let kind = PendingReloadKind(rawValue: raw) else { return }
            Task { @MainActor [weak self] in
                self?.record(subsystem: subsystem, kind: kind)
            }
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    var highestKind: PendingReloadKind? {
        changes.map(\.kind).max()
    }

    var summaryText: String {
        guard let highest = highestKind, !changes.isEmpty else { return "" }
        let names = changes.map(\.subsystem).joined(separator: ", ")
        return "\(changes.count) edit(s) waiting for \(highest.label) · \(names)"
    }

    func record(subsystem: String, kind: PendingReloadKind) {
        if let idx = changes.firstIndex(where: { $0.subsystem == subsystem }) {
            let existing = changes[idx]
            if kind > existing.kind {
                changes[idx] = PendingChange(id: subsystem, subsystem: subsystem, kind: kind)
            }
        } else {
            changes.append(PendingChange(id: subsystem, subsystem: subsystem, kind: kind))
        }
    }

    func dismissAll() {
        changes.removeAll()
    }
}

struct PendingRebootBanner: View {
    @EnvironmentObject private var pending: PendingRebootStore

    var body: some View {
        Group {
            if !pending.changes.isEmpty {
                HStack(alignment: .center, spacing: 11) {
                    ZStack {
                        Circle()
                            .fill(VColor.copper.opacity(0.16))
                            .frame(width: 34, height: 34)
                        Image(systemName: pending.highestKind == .reboot ? "arrow.triangle.2.circlepath" : "sparkles")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(VColor.copper)
                            .symbolEffect(.bounce, value: pending.changes.count)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("RELOAD PENDING")
                            .font(.vsMono(8.5, weight: .bold))
                            .tracking(1.5)
                            .foregroundStyle(VColor.copper)
                        Text(pending.summaryText)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(VColor.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    Button {
                        VHaptic.tap()
                        withAnimation(.vSpring) { pending.dismissAll() }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .heavy))
                            .foregroundStyle(VColor.textDim)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(Color.white.opacity(0.07)))
                            .overlay(Circle().strokeBorder(VColor.stroke.opacity(0.9), lineWidth: 1))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss pending reload reminder")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .vInsetSurface(cornerRadius: 18, tint: VColor.copper)
                .shadow(color: VColor.copper.opacity(0.16), radius: 14, x: 0, y: 6)
                .transition(.asymmetric(
                    insertion: .move(edge: .top).combined(with: .opacity),
                    removal: .opacity.combined(with: .scale(scale: 0.96))
                ))
            }
        }
        .animation(.vSpring, value: pending.changes)
    }
}
