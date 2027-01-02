import SwiftUI

/// trustd's certificate revocation caches: CRLite (valid.sqlite3) and the
/// OCSP response cache (private/ocspcache.sqlite3). Clearing empties the
/// revocation payload while keeping the CRLite admin metadata trustd needs to
/// treat the database as current, replaces both files with mobile-owned 0444
/// WAL-mode tombstones, and removes sidecars after a verified backup.
struct TrustdView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var trustd: TrustdStore
    @State private var showClearConfirm = false
    @State private var showRestoreConfirm = false
    @State private var pendingRestore: TrustdBackup?

    private var canOperate: Bool {
        access.isReady && !trustd.isBusy && trustd.status.exists &&
            trustd.status.accessible &&
            (!trustd.status.ocspExists || trustd.status.ocspAccessible)
    }

    private var canClear: Bool {
        canOperate && !trustd.status.sanitized
    }

    private var errorText: String? {
        if let error = trustd.status.error, !error.isEmpty { return error }
        if let error = trustd.status.ocspError, !error.isEmpty { return error }
        return nil
    }

    private var stateLabel: String {
        if !trustd.status.checked { return "Scanning" }
        if errorText != nil { return "Error" }
        if !trustd.status.exists { return "Absent" }
        return trustd.status.sanitized ? "Tombstoned" : "Active cache"
    }

    private var stateTint: Color {
        if !access.isReady && !trustd.status.accessible { return VColor.muted }
        if errorText != nil { return VColor.danger }
        if trustd.status.sanitized { return VColor.signal }
        return trustd.status.exists ? VColor.copper : VColor.muted
    }

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("trustd cache")
                            .font(.system(size: 28, weight: .bold))
                            .foregroundStyle(VColor.text)
                        Text("Certificate revocation stores")
                            .font(.vsMono(10, weight: .medium))
                            .foregroundStyle(VColor.muted)
                    }
                    .padding(.top, 4)
                    ModHeaderText(text: "iOS caches certificate revocations in two trustd stores: the CRLite database at /private/var/protected/trustd/valid.sqlite3 and OCSP responses at /private/var/protected/trustd/private/ocspcache.sqlite3. Clearing both removes cached revocation entries that can block sideloaded apps; it does not remove mis.db rejections or MobileIdentityData plists.")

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
                        ModHeaderText(text: "• Before any change Vesper saves valid.sqlite3, ocspcache.sqlite3 and every sidecar to Documents/ModBackups/Trustd/<timestamp>/ with SHA-256 and ownership metadata in manifest.plist. Restore validates the backups, takes a safety backup of the current caches, verifies read-back, and rolls back automatically on failure.")
                        ModHeaderText(text: "• Clearing removes every revocation row from the CRLite payload tables and empties the OCSP cache. It preserves the CRLite admin metadata (version, generation, schema/format and source) so trustd does not treat the database as stale and copy the system CRLite snapshot back in, removes stale .valid_replace flags, and removes -wal / -shm / -journal sidecars.")
                        ModHeaderText(text: "• Both remaining databases stay owned by mobile at mode 0444 so trustd cannot write or chmod rows back in, while the trustd and trustd/private folder owner and mode are restored after the operation. Restart trustd or reboot before testing; trustd can download a fresh list later.")
                        ModHeaderText(text: "• Triggers in mis.db are untouched by this screen, and trustd revocation policy itself is not modified.")
                        Text(TrustdPaths.main)
                            .font(.vsMono(9.5))
                            .foregroundStyle(VColor.muted)
                            .textSelection(.enabled)
                        Text(TrustdPaths.ocspMain)
                            .font(.vsMono(9.5))
                            .foregroundStyle(VColor.muted)
                            .textSelection(.enabled)
                        Text(TrustdPaths.directory)
                            .font(.vsMono(9.5))
                            .foregroundStyle(VColor.muted)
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
            Text("Vesper first saves a verified backup of valid.sqlite3, ocspcache.sqlite3 and their sidecars, then empties revocation rows in both stores, preserves the CRLite admin metadata, removes sidecars and stale .valid_replace, and leaves mobile-owned 0444 tombstones before restoring the trustd folder owners. Restart trustd or reboot before testing.")
        }
        .alert("Restore trustd backup?", isPresented: $showRestoreConfirm) {
            Button("Cancel", role: .cancel) { pendingRestore = nil }
            Button("Restore", role: .destructive) {
                if let backup = pendingRestore { trustd.restore(from: backup.url) }
                pendingRestore = nil
            }
        } message: {
            if let backup = pendingRestore {
                Text("This overwrites the live trustd caches with backup \(backup.name). A verified safety backup of the current caches is taken first and restored automatically if verification fails.")
            } else {
                Text("This overwrites the live trustd caches with the selected backup.")
            }
        }
        .alert("Restart required", isPresented: Binding(
            get: { trustd.restartPrompt },
            set: { if !$0 { trustd.dismissRestartPrompt() } }
        )) {
            Button("OK", role: .cancel) { trustd.dismissRestartPrompt() }
        } message: {
            Text("trustd may keep the old revocation caches open until it restarts. Reboot the device (or restart trustd) before testing.")
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("TRUSTD REVOCATION STORES")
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
                   value: trustd.status.validSanitized
                    ? "Revocation tables empty · admin metadata valid · mode \(trustd.status.modeText)"
                    : (trustd.status.exists ? "Mode \(trustd.status.modeText) · owner \(trustd.status.ownerText)" : "—"),
                   tint: trustd.status.validSanitized ? VColor.signal : stateTint)
            KeyRow(label: "SCHEMA",
                   value: trustd.status.tableCount > 0
                    ? "\(trustd.status.tableCount) table(s) · \(trustd.status.revocationRowCount) revocation row(s) · \(trustd.status.metadataRowCount) metadata row(s)"
                    : "—")
            KeyRow(label: "SIZE",
                   value: trustd.status.exists
                    ? ByteCountFormatter.string(fromByteCount: trustd.status.byteCount, countStyle: .file)
                    : "—")
            KeyRow(label: "SIDECARS",
                   value: trustd.status.sidecarNames.isEmpty ? "None" : trustd.status.sidecarNames.joined(separator: " · "),
                   tint: trustd.status.sidecarNames.isEmpty ? VColor.muted : VColor.copper)

            Divider().overlay(VColor.stroke)

            Text("OCSP RESPONSE CACHE")
                .font(.vsMono(9.5, weight: .semibold))
                .tracking(1.4)
                .foregroundStyle(VColor.muted)
            Text(TrustdPaths.ocspMain)
                .font(.vsMono(9.5))
                .foregroundStyle(VColor.muted.opacity(0.8))
                .textSelection(.enabled)
            KeyRow(label: "STATE",
                   value: !trustd.status.ocspExists
                    ? "Absent"
                    : (trustd.status.ocspSanitized
                        ? "Empty tombstone · mode \(trustd.status.ocspModeText)"
                        : "\(trustd.status.ocspRowCount) row(s) · mode \(trustd.status.ocspModeText) · owner \(trustd.status.ocspOwnerText)"),
                   tint: trustd.status.ocspSanitized ? VColor.signal : VColor.copper)
            KeyRow(label: "SCHEMA",
                   value: trustd.status.ocspTableCount > 0
                    ? "\(trustd.status.ocspTableCount) table(s) · \(trustd.status.ocspRowCount) row(s)"
                    : "—")
            KeyRow(label: "SIDECARS",
                   value: trustd.status.ocspSidecarNames.isEmpty ? "None" : trustd.status.ocspSidecarNames.joined(separator: " · "),
                   tint: trustd.status.ocspSidecarNames.isEmpty ? VColor.muted : VColor.copper)

            if let error = errorText,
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
        .background(RoundedRectangle(cornerRadius: VMetric.radius, style: .continuous).fill(VColor.panel))
        .overlay(RoundedRectangle(cornerRadius: VMetric.radius, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
    }
}
