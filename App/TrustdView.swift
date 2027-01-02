import SwiftUI

/// trustd's CRLite certificate revocation cache. Clearing replaces
/// valid.sqlite3 with an empty WAL-mode database (same schema, zero rows,
/// mode 0444) and removes its sidecars, after a verified backup.
struct TrustdView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var trustd: TrustdStore
    @State private var showClearConfirm = false
    @State private var showRestoreConfirm = false
    @State private var pendingRestore: TrustdBackup?

    private var canOperate: Bool {
        access.isReady && !trustd.isBusy && trustd.status.exists && trustd.status.accessible
    }

    private var canClear: Bool {
        canOperate && !trustd.status.sanitized
    }

    private var stateLabel: String {
        if !trustd.status.checked { return "Scanning" }
        if let error = trustd.status.error, !error.isEmpty { return "Error" }
        if !trustd.status.exists { return "Absent" }
        return trustd.status.sanitized ? "Tombstoned" : "Active cache"
    }

    private var stateTint: Color {
        if !access.isReady && !trustd.status.accessible { return VColor.muted }
        if let error = trustd.status.error, !error.isEmpty { return VColor.danger }
        if trustd.status.sanitized { return VColor.signal }
        return trustd.status.exists ? VColor.copper : VColor.muted
    }

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("trustd cache")
                        .font(.system(size: 28, weight: .semibold, design: .serif))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "iOS also caches certificate revocations in trustd's CRLite database at /private/var/protected/trustd/valid.sqlite3. Emptying it removes cached revocation rows that can block sideloaded apps; it does not remove mis.db rejections or MobileIdentityData plists.")

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first. trustd lives behind /private/var/protected and stays locked until Terminus opens the sandbox.")
                    }

                    ModBanner(message: trustd.banner, isError: trustd.bannerIsError)

                    statusCard

                    ActionButton(
                        title: trustd.isBusy ? "Working…" : (trustd.status.sanitized ? "Tombstone active" : "Clear trustd cache"),
                        icon: trustd.status.sanitized ? "checkmark.shield.fill" : "trash.fill",
                        tint: trustd.status.sanitized ? VColor.signal : VColor.danger,
                        enabled: canClear
                    ) {
                        showClearConfirm = true
                    }

                    HStack(spacing: 10) {
                        Button {
                            trustd.backupNow()
                        } label: {
                            SecondaryLabel(icon: "square.and.arrow.down", title: "Backup")
                        }
                        .buttonStyle(PressStyle())
                        .disabled(!canOperate)
                        .opacity(canOperate ? 1 : 0.38)

                        Menu {
                            ForEach(trustd.backups) { backup in
                                Button("Restore \(backup.name) · \(backup.label)\(backup.verified ? "" : " · unverified")") {
                                    pendingRestore = backup
                                    showRestoreConfirm = true
                                }
                            }
                        } label: {
                            SecondaryLabel(icon: "clock.arrow.circlepath", title: "Restore",
                                           badge: trustd.backups.isEmpty ? nil : "\(trustd.backups.count)")
                        }
                        .frame(maxWidth: .infinity)
                        .disabled(!canOperate || trustd.backups.isEmpty)
                        .opacity(!canOperate || trustd.backups.isEmpty ? 0.38 : 1)
                    }

                    VStack(alignment: .leading, spacing: 7) {
                        Text("NOTES")
                            .font(.vsMono(9.5, weight: .semibold))
                            .tracking(1.4)
                            .foregroundStyle(VColor.muted)
                        ModHeaderText(text: "• Before any change Vesper saves valid.sqlite3 and every sidecar to Documents/ModBackups/Trustd/<timestamp>/ with SHA-256 and ownership metadata in manifest.plist. Restore validates the backup, takes a safety backup of the current cache, verifies read-back, and rolls back automatically on failure.")
                        ModHeaderText(text: "• Clearing replaces valid.sqlite3 with a valid empty WAL-mode SQLite database that keeps the original schema, removes -wal / -shm / -journal sidecars, leaves the file owned by mobile at mode 0444 so trustd cannot rewrite it, and restores the trustd folder's original owner and mode.")
                        ModHeaderText(text: "• The tombstone is a cached revocation list: trustd treats it as clean until a fresh list is downloaded. Pair this with Remove Blacklist and Mis.db bypass. Reboot or relaunch scoped apps after clearing.")
                        ModHeaderText(text: "• Triggers in mis.db are untouched by this screen, and trustd revocation policy itself is not modified.")
                        Text(TrustdPaths.main)
                            .font(.vsMono(9.5))
                            .foregroundStyle(VColor.muted.opacity(0.75))
                            .textSelection(.enabled)
                        Text(TrustdPaths.directory)
                            .font(.vsMono(9.5))
                            .foregroundStyle(VColor.muted.opacity(0.75))
                            .textSelection(.enabled)
                    }
                    .padding(.top, 2)
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("trustd cache")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear { if access.isReady { trustd.refresh() } }
        .onChange(of: access.isReady) { _, ready in
            if ready { trustd.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vesperBackupsDidChange)) { _ in
            if access.isReady { trustd.refresh() }
        }
        .alert("Clear trustd cache?", isPresented: $showClearConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) {
                trustd.clear()
            }
        } message: {
            Text("Vesper first saves a verified backup of valid.sqlite3 and its sidecars, then replaces it with an empty WAL-mode database (zero rows, mobile-owned mode 0444, trustd folder owner restored) and removes the -wal / -shm / -journal files. The live cache's revocation rows are discarded and trustd will download a fresh list later.")
        }
        .alert("Restore trustd backup?", isPresented: $showRestoreConfirm) {
            Button("Cancel", role: .cancel) { pendingRestore = nil }
            Button("Restore", role: .destructive) {
                if let backup = pendingRestore { trustd.restore(from: backup.url) }
                pendingRestore = nil
            }
        } message: {
            if let backup = pendingRestore {
                Text("This overwrites the live trustd cache with backup \(backup.name). A verified safety backup of the current cache is taken first and restored automatically if verification fails.")
            } else {
                Text("This overwrites the live trustd cache with the selected backup.")
            }
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("TRUSTD CRLITE STORE")
                    .font(.vsMono(9.5, weight: .semibold))
                    .tracking(1.4)
                    .foregroundStyle(VColor.muted)
                Spacer()
                Text(stateLabel.uppercased())
                    .font(.vsMono(9.5, weight: .semibold))
                    .foregroundStyle(stateTint)
            }
            Text(TrustdPaths.main)
                .font(.vsMono(9.5))
                .foregroundStyle(VColor.muted.opacity(0.8))
                .textSelection(.enabled)
            KeyRow(label: "FILE",
                   value: trustd.status.exists ? "Present"
                    : (trustd.status.error == nil ? "Not found" : "Unavailable"),
                   tint: trustd.status.exists ? VColor.text : VColor.muted)
            KeyRow(label: "STATE",
                   value: trustd.status.sanitized
                    ? "Empty tombstone · mode \(trustd.status.modeText)"
                    : (trustd.status.exists ? "Mode \(trustd.status.modeText) · owner \(trustd.status.ownerText)" : "—"),
                   tint: stateTint)
            KeyRow(label: "SCHEMA",
                   value: trustd.status.tableCount > 0 ? "\(trustd.status.tableCount) table(s) · \(trustd.status.rowCount) row(s)" : "—")
            KeyRow(label: "SIZE",
                   value: trustd.status.exists
                    ? ByteCountFormatter.string(fromByteCount: trustd.status.byteCount, countStyle: .file)
                    : "—")
            KeyRow(label: "SIDECARS",
                   value: trustd.status.sidecarNames.isEmpty ? "None" : trustd.status.sidecarNames.joined(separator: " · "),
                   tint: trustd.status.sidecarNames.isEmpty ? VColor.muted : VColor.copper)
            if let error = trustd.status.error, !error.isEmpty,
               access.isReady || trustd.status.exists {
                InsetNote(icon: "xmark.octagon.fill", tint: VColor.danger, text: error)
            }
            if trustd.status.checked && !trustd.isBusy && access.isReady &&
                !trustd.status.exists &&
                (trustd.status.error == nil || trustd.status.error?.isEmpty == true) {
                InsetNote(icon: "questionmark.folder", tint: VColor.copper,
                          text: "valid.sqlite3 was not found at the canonical path. Nothing to clear on this build.")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(VColor.panel))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
    }
}
