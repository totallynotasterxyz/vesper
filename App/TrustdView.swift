import SwiftUI

/// trustd's certificate revocation caches: CRLite (valid.sqlite3) and the
/// OCSP response cache (private/ocspcache.sqlite3). Clearing empties the
/// revocation payload while keeping the CRLite admin metadata trustd needs to
/// treat the database as current, replaces both files with mobile-owned 0444
/// WAL-mode tombstones, and removes sidecars after a verified backup.
struct TrustdView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var trustd: TrustdStore
    @Environment(\.dismiss) private var dismiss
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
                VStack(alignment: .leading, spacing: 16) {
                    header
                        .vReveal(delay: 0.0)

                    ModHeaderText(text: "iOS caches certificate revocations in two trustd stores: the CRLite database at /private/var/protected/trustd/valid.sqlite3 and OCSP responses at /private/var/protected/trustd/private/ocspcache.sqlite3. Clearing both removes cached revocation entries that can block sideloaded apps; it does not remove mis.db rejections or MobileIdentityData plists.")
                        .vReveal(delay: 0.04)

                    if !access.isReady {
                        InsetNote(icon: "lock.fill", tint: VColor.copper,
                                  text: "Prepare access first. trustd lives behind /private/var/protected and stays locked until Terminus opens the sandbox.")
                            .vReveal(delay: 0.06)
                    }

                    ModBanner(message: trustd.banner, isError: trustd.bannerIsError)

                    if trustd.status.sanitized {
                        InsetNote(icon: "arrow.triangle.2.circlepath",
                                  tint: VColor.copper,
                                  text: "Caches are tombstoned. trustd may keep the old unlinked files open until it restarts — reboot or restart trustd before testing.")
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }

                    statusCard
                        .vReveal(delay: 0.08)

                    ActionButton(
                        title: trustd.isBusy ? "Working…" : (trustd.status.sanitized ? "Tombstone active" : "Clear trustd cache"),
                        icon: trustd.status.sanitized ? "checkmark.shield.fill" : "trash.fill",
                        tint: trustd.status.sanitized ? VColor.signal : VColor.danger,
                        enabled: canClear
                    ) {
                        showClearConfirm = true
                    }
                    .vReveal(delay: 0.12)

                    HStack(spacing: 10) {
                        Button {
                            VHaptic.tap()
                            trustd.backupNow()
                        } label: {
                            SecondaryLabel(icon: "square.and.arrow.down", title: "Backup")
                        }
                        .buttonStyle(PressStyle())
                        .disabled(!canOperate)
                        .opacity(canOperate ? 1 : 0.38)

                        Menu {
                            if trustd.backups.isEmpty {
                                Text("No trustd backups yet")
                            } else {
                                ForEach(trustd.backups) { backup in
                                    Button("Restore \(backup.name) · \(backup.label)\(backup.verified ? "" : " · unverified")") {
                                        pendingRestore = backup
                                        showRestoreConfirm = true
                                    }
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
                    .vReveal(delay: 0.14)

                    notesCard
                        .vReveal(delay: 0.18)
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("trustd cache")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Done") { dismiss() }
                    .font(.vsRounded(14, weight: .bold))
                    .foregroundStyle(VColor.copper)
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            }
        }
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
        .onChange(of: trustd.restartPrompt) { _, prompt in
            if prompt { VHaptic.warning() }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VTileIcon(icon: "checkmark.seal.fill", tint: stateTint, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text("TRUSTD // REVOCATION STORES")
                    .font(.vsMono(8.5, weight: .bold))
                    .tracking(1.45)
                    .foregroundStyle(VColor.muted)
                Text("trustd cache")
                    .font(.vsDisplay(28, weight: .heavy))
                    .foregroundStyle(VColor.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
            Spacer(minLength: 4)
            TagPill(text: stateLabel, tint: stateTint)
        }
        .padding(.top, 4)
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            VSectionHeading(title: "CRLite database",
                            tint: stateTint,
                            accessory: stateLabel)
            Text(TrustdPaths.main)
                .font(.vsMono(9.5))
                .foregroundStyle(VColor.muted.opacity(0.85))
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            VStack(spacing: 8) {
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
            }

            Rectangle()
                .fill(VColor.stroke.opacity(0.75))
                .frame(height: 1)
                .padding(.vertical, 2)

            VSectionHeading(title: "OCSP response cache", tint: VColor.info)
            Text(TrustdPaths.ocspMain)
                .font(.vsMono(9.5))
                .foregroundStyle(VColor.muted.opacity(0.85))
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            VStack(spacing: 8) {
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
            }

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
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vInsetSurface(cornerRadius: 22, tint: stateTint)
    }

    private var notesCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            VSectionHeading(title: "Field Notes", tint: VColor.muted)
            noteRow("Before any change Vesper saves valid.sqlite3, ocspcache.sqlite3 and every sidecar to Documents/ModBackups/Trustd/<timestamp>/ with SHA-256 and ownership metadata in manifest.plist. Restore validates the backups, takes a safety backup of the current caches, verifies read-back, and rolls back automatically on failure.")
            noteRow("Clearing removes every revocation row from the CRLite payload tables and empties the OCSP cache. It preserves the CRLite admin metadata (version, generation, schema/format and source) so trustd does not treat the database as stale and copy the system CRLite snapshot back in, removes stale .valid_replace flags, and removes -wal / -shm / -journal sidecars.")
            noteRow("Both remaining databases stay owned by mobile at mode 0444 so trustd cannot write or chmod rows back in, while the trustd and trustd/private folder owner and mode are restored after the operation. Restart trustd or reboot before testing; trustd can download a fresh list later.")
            noteRow("Triggers in mis.db are untouched by this screen, and trustd revocation policy itself is not modified.")

            VStack(alignment: .leading, spacing: 4) {
                Text(TrustdPaths.main)
                Text(TrustdPaths.ocspMain)
                Text(TrustdPaths.directory)
            }
            .font(.vsMono(9))
            .foregroundStyle(VColor.muted.opacity(0.72))
            .textSelection(.enabled)
            .padding(.top, 2)
        }
        .panel()
    }

    private func noteRow(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(VColor.copper.opacity(0.7))
                .frame(width: 2, height: 12)
                .padding(.top, 3)
            Text(text)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(VColor.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
