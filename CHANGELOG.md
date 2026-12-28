# Changelog

## 1.4.9 — build 14

### Added
- **Multi-location mis.db hardening**: Vesper discovers mis.db at the primary path plus alternate `ProvisioningProfiles`, `MobileDevice` and `MobileIdentityData` locations (bounded, read-only scan that rejects symlinks and non-SQLite files), reads each database's actual schema and generates triggers only for the tables/columns present. The UI lists every discovered location with per-location status and can harden, clean, back up, remove or restore across all of them.
- **Backup manifests**: every mis.db backup is stored under `Documents/ModBackups/MisDB/<timestamp>-<location>/` with a `manifest.plist` recording the original path, label, schema version and format. Restore validates the backup path and manifest target, refuses unknown locations or mismatched page sizes, and restores legacy backups to the primary path only after strict verification.
- **Broader blacklist discovery**: Remove Blacklist now scans the three known files plus other ban/rejection blacklist plists under the MobileIdentityData directories, validates regular non-symlink plist files, writes a manifest into each backup folder, and clears/restores with per-file backup verification and rollback.

### Fixed & hardened (mis.db + blacklist)
- **Trigger correctness**: `online_auth` insert/update triggers are recursion-safe (`WHEN` guards + `RAISE(IGNORE)`, no partial-write `FAIL`), `online_auth` delete protection is unconditional so foreign-key cascades cannot delete auth rows, profile replacement no longer weakens delete protection, and a new `BEFORE UPDATE ON profiles` trigger blocks expiry updates. Installed trigger SQL is compared against the generated definition after normalisation, so stale or tampered triggers are not reported as installed.
- **Safer writes**: window entry failure now skips the operation body entirely (never changes ownership or opens SQLite after a failed path window), live databases are never opened with `SQLITE_OPEN_CREATE`, every `BEGIN IMMEDIATE`/trigger install/remove/commit/rollback result is checked, and status/backup/install/remove/restore are serialized behind one lock.
- **Strict verification and backups**: backups use only SQLite's online backup API and are verified with `quick_check`, schema/column checks, schema version range and readability; raw file-copy fallback is removed (the compatibility method now uses the locked backup API), journal-mode/checkpoint results are checked, source read-only failures retry read-write, backup size uses `lstat`, restore rollback is verified, and restore in the UI now asks for confirmation.
- **Ownership safety**: APFS ownership changes are restricted to an explicit allowlist of protected subtrees (never `/private/var`, `/private/var/MobileDevice`, `/private/var/mobile`, `/private/var/db` or other system ancestors), non-forced repairs only trigger on `EACCES`, forced repairs accumulate flag/mode errors and re-check inode identity before path-based repair.
- **Terminus bridge**: path-window open/close/save failures keep window tracking so leave can retry and never tear down an active kernel session; state files are written atomically with fsync + directory fsync; probes use unique names and report unlink-blocked directories; sandbox escape refuses to run while a path window is active, skips bring-up when already live, fails closed when stale-window recovery fails, and `vesper_take_ownership` only deinitialises a kernel session it created.
- **Device checks**: reports all discovered mis.db locations, verified trigger ratios and per-location errors; blacklist checks use dynamic discovered file counts. Mod badge/active count only show active when every existing location is hardened.

## 1.4.8 — build 13

### Added
- **Device Info** dashboard (Mods → Device): read-only hardware, OS, CPU, memory, uptime, battery/thermal/low-power, storage, container size, Terminus token/window/ownership status and a shareable diagnostics report.
- **Backup Browser** (Mods → System): browse every saved original in `Documents/ModBackups` grouped by mod with size, date and count; delete individual backups or a whole group after confirmation.
- `App/PrivacyInfo.xcprivacy` privacy manifest declaring required-reason APIs (disk space, file timestamps, system boot time).

### Changed
- Project license corrected to **AGPL-3.0** to match AGPL-3.0-derived code from lara-f2 and L1ght; added `THIRD_PARTY_NOTICES.md`, `CHANGELOG.md` and `SECURITY.md`.
- `Info.plist`: added `ITSAppUsesNonExemptEncryption=false` and `UIRequiredDeviceCapabilities` (`arm64`).
- `project.yml`: simulator slice builds as arm64, `ONLY_ACTIVE_ARCH=NO` for Release, privacy manifest included as a resource, version 1.4.8 (13).
- CI: 30-minute timeout, per-ref concurrency, deterministic timestamp-normalised zip (`zip -X`), artifact overwrite.
- `VENDORED.md`: replaced stale project name with Vesper and documented the AGPL-3.0/GPL-3.0 combination.

### Fixed & hardened (MIE robustness)
- Path window: the crash-recovery record must be written and verified before the directory vnode name is swapped; `krw_path_window` aborts otherwise. Failed opens/closes keep the window marked open so the close is retried instead of stranding a renamed directory, nested `withWindow` calls propagate the outer enter failure, stale-window repair failures abort the sandbox escape, and unsupported builds are refused before probing.
- Kernel session: failed `krw_init` bring-up now tears the context down and clears `ready`; `krw_deinit` failures no longer leave a half-torn-down session marked ready.
- Tokens: consumed sandbox extension handles are cached so re-consumption never leaks handles; stale-window recovery runs under the window lock and only when no window is open.
- APFS ownership: the restart guard stays armed until the ownership journal is written and verified.
- mis.db: Read-only status reads a private snapshot before asking for ownership; restore aborts if the safety backup fails and rolls back from it on write/verification failure.
- File writes: `writeOnce` uses `O_NOFOLLOW|O_CLOEXEC`, rejects non-regular targets, fsyncs and verifies the read-back bytes; ownership repair uses descriptor-based `fchmod`/`fchflags` with an owner path fallback; `/System` refusal checks symlink-resolved paths.
- Preferences & launchd: apply writes only changed toggles onto a freshly read plist, verifies backups/markers and flushes cfprefsd; empty plists can be serialized; restore validates backups and clears markers; OTA re-enable writes `SUQueryCustomerBuilds=true` to both update plists and posts `SUPreferencesChangedNotification`; Screen Time enable restores only a validated backup and clears the optional `homed`/`familycircled` disabled labels.
- System tweaks: Deactivate/Clear/Remove now revert only Vesper's keys instead of restoring stale full snapshots (full snapshots remain in the explicit Restore actions); Watch compatibility-index backups are tracked and restorable; call-recording and hidden-icon states honour `.missing` markers; confirmations added for restore/deactivate/clear/remove actions; Watch stepper fields no longer get overwritten by unrelated refreshes.
- Passcode Theme: keypad filename matching is anchored to real TelephonyUI names, backups are recorded in the map only after verification, and rendered glyphs keep the screen scale (no more flattened 1x output).
- Card Overwrite: backup maps are verified, cache cleanup handles files/symlinks/directories, scans and previews run off the main thread, and restoring pass.json asks for confirmation.
- VarClean: JSON rules are validated with readable errors, exact-name `include` rules are honoured, already-missing paths are not counted as deleted, and the Select all/Clear all label matches the actual selection.
- Cache Cleaner: running apps and incomplete/large scans are marked unselectable, container paths are canonicalised and UUID-validated, symlinks are unlinked rather than followed, and listing/permission failures are reported instead of being counted as cleared.
- Access: cached-token restore runs off the main thread.

## 1.4.7 — build 12
- Added Passcode Theme, Card Overwrite, Supervision, Watch Pairing Override, Call Recording Sound, Lock Screen Duration, Show Hidden Icons, VarClean, Daemon Manager, Cache Cleaner and additional hidden preference toggles.
- Hardened mis.db path window, ownership fallback, backup verification and attempt/ownership guards.

## 1.4.6 — build 11
- Added directory-vnode path-window fallback for protected mis.db writes and clearer diagnostics.
