import SwiftUI

/// Blacklist tab: the MobileIdentityData revocation lists plus the related
/// trustd certificate revocation shortcut.
struct BlacklistTab: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var blacklist: BlacklistStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showClearConfirm = false
    @State private var showDeleteBackupsConfirm = false
    @State private var pendingBlacklistRestore: BlacklistBackup?
    @State private var expandedID: String?

    var body: some View {
        NavigationStack {
            ZStack {
                VBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        blacklistPanel
                            .vReveal(0)
                        footer
                            .vReveal(1)
                    }
                    .padding(.horizontal, VMetric.gutter)
                    .padding(.top, 2)
                    .padding(.bottom, 28)
                }
                .scrollIndicators(.hidden)
            }
            .navigationTitle("Blacklist")
            .navigationBarTitleDisplayMode(.large)
        }
        .onAppear {
            blacklist.refresh()
        }
        .onChange(of: access.isReady) { _, ready in
            if ready {
                blacklist.refresh()
            }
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
    }

    private var blacklistPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            VSectionLabel(title: "Revocation lists", tint: VColor.danger,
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
                        withAnimation(reduceMotion ? nil : .vSnap) {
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

            NavigationLink {
                TrustdView()
            } label: {
                SecondaryLabel(icon: "checkmark.seal", title: "trustd revocation cache…")
            }
            .buttonStyle(PressStyle())
            .disabled(!access.isReady)
            .opacity(access.isReady ? 1 : 0.38)
            .accessibilityLabel("Open trustd revocation cache")

            Text("Backups live in Documents/BlacklistBackups (Files → On My iPhone → Vesper). trustd's valid.sqlite3 and private/ocspcache.sqlite3 back up to Documents/ModBackups/Trustd instead.")
                .font(.system(size: 11.5))
                .foregroundStyle(VColor.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .panel()
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("VESPER \(AccessModel.appVersion) · MOBILEIDENTITYDATA")
            Text("Every clear takes a manifest-backed backup before touching a live list.")
        }
        .font(.vsMono(10))
        .tracking(0.6)
        .foregroundStyle(VColor.muted)
        .padding(.top, 2)
    }
}
