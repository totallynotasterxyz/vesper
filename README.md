# Vesper

A compact iOS 27 customization toolbox built on **Terminus** (ANE kernel R/W): remove the revocation blacklist, bypass the iOS 26+ `mis.db` expiry/revocation rules, and unlock the file-based tweaks from lara-f2 in one app.

- **Prepare Access** — asks for confirmation first, keeps the screen awake and takes a short background-task assertion while it works, then downloads the exact-build kernelcache (if there is no static profile), derives the ANE geometry with the in-tree KPF patchfinder, resolves the KASLR slide, runs the Terminus ANE primitive, and consumes sandbox extensions for `/` and `/private/var`. Tokens are cached per boot: relaunching the app restores access instantly without re-running the exploit.
- **Ownership fallback for root-owned / immutable files** — the sandbox extensions bypass the sandbox (MAC), not POSIX permissions. When a write, delete, SQLite open or xattr removal returns `EPERM`/`EACCES` (for example MobileGestalt, `mis.db`, launchd's `disabled.plist`, blacklist plists or root-owned app bundles), Vesper opens one short Terminus session, rewrites the APFS inode uid/gid to `mobile` (ported from FilzaJailed27's `krw_apfs_take_ownership`), clears `UF_IMMUTABLE`/`UF_APPEND`, adds the owner mode bits, and retries once. Transient kernel bring-up or guard failures are not cached as permanent refusals, and forced retries bypass earlier refusal entries. The restart marker is armed only once kernel R/W is ready, immediately before the inode writes, and removed after the session closes. Every changed path is journaled to `Documents/terminus_owned.txt`. A marker (`Documents/.terminus_own_attempt`) pauses ownership changes if the device goes down mid-change; **Reset attempts** clears it.
- **Remove Blacklist** — lists the three `MobileIdentityData` revocation plists (`Rejections.plist`, `AuthListBannedUpps.plist`, `AuthListBannedCdHashes.plist`), shows entry counts, file paths and plist previews (refreshing automatically as soon as access opens). Clearing writes a verified copy of each original into a unique `Documents/BlacklistBackups/<timestamp>/` folder, overwrites the live list in place with an empty XML plist, and verifies the read-back. If the overwrite or verification fails, the original bytes are rolled back immediately and the failure is reported. Backups show their file count in the Backups menu, restore validates the plist and recreates a missing destination, and all backups can be deleted. Clearing is disabled until sandbox access is live.
- **Mods sheet** — a scrollable hub of on-device tweaks that use the sandbox escape (`/` and `/private/var`) plus the ownership fallback when POSIX permissions block a system file, each with a verified first-time backup in `Documents/ModBackups`:
  - **Mis.db bypass** — installs/removes SQLite triggers in `/private/var/MobileDevice/ProvisioningProfiles/mis.db` that ignore ban inserts, keep `online_auth` rows trusted, block expiry and profile deletion, and auto-trust non-enterprise teams. Can also clear existing banned UUID/hash rows and rejected `online_auth` rows. Writes open the database read-write and reject SQLite's silent read-only fallback (`sqlite3_db_readonly`), then force APFS ownership of the file, its `-wal`/`-shm`/`-journal` sidecars and folder before retrying once; failure text includes the ownership note plus uid/gid/mode/flags/writability for each path. Backups use SQLite's online backup API (safe on a live WAL database) with retries for locks/permission errors and a verified WAL-aware raw snapshot fallback; read-only backups no longer fail on root-owned files, the exact backup error is shown if it still fails, restores verify `quick_check`, and the guarded delete trigger from LiveSimBooter's notes avoids the foreign-key failure on profile replacement. Notes cover the remaining time-rollback requirement for already-expired certs and the OCSP blacklist limitation.
  - **App install limit (3-app bypass)** — scans sideloaded bundles under `/private/var/containers/Bundle/Application` and removes `com.apple.installd.validatedByFreeProfile` from every marked app.
  - **Liquid Glass & Global Preferences** — Solarium fallback, disable Liquid Glass, specular motion, outer refraction, build-check ignore, Lock Screen clock and Dock glass, hidden icons (`SBIconVisibility`), status bar build number, RTL, keyboard flick, Metal HUD and diagnostics flags.
  - **SpringBoard / Pasteboard / App Store / Notes / BackBoard** — hidden UI and debug switches from the same preference files lara writes.
  - **MobileGestalt** — Dynamic Island, Always On Display/vibrancy, Charge Limit, Boot Chime, Liquid Glass LPM, Camera Control, Action Button, Crash Detection, PWM, Tap to Wake, Security Research Device UI, region restrictions, Apple Intelligence, iPadOS apps, Apple Pencil, Stage Manager, internal flags — with a risk confirmation, binary plist validation, deep-copy edits and a one-tap restore.
  - **OTA & Screen Time** — toggles launchd's `disabled.plist` labels for OTA daemons and for Screen Time (saving/restoring `ScreenTimeAgent.plist` to `.bak`), with a restore-original button.
- **Device checks** — a read-only Checks sheet verifies the support gate, interrupted-run counter, a live sandbox write test, the boot token cache, the APFS ownership guard/journal, readability/emptiness of the three lists, blacklist and mod backups, mis.db bypass state, free storage for the kernelcache and the last recorded run.
- **Persistent state** — the last status line is saved to `Documents/terminus_status.txt` (visible in Files) and shown after a relaunch, and an interrupted-run lockout is surfaced at launch instead of only after tapping Prepare.
- **Diagnostics** — the log drawer shows live Terminus output, and **Copy log** puts the device/build/profile/attempt state plus every log line on the clipboard for bug reports.
- **Settings are automatic** — the device (`hw.machine`), build (`kern.osversion`), offset profile and per-boot token cache are detected on launch. Builds without a built-in row get their geometry derived on-device from the downloaded kernelcache; there are no offsets to enter by hand.

No app name, device or build needs to be configured.

## Supported devices

Terminus covers arm64e iPhones/iPads on **iOS 27.0–27.2.1 release builds** (build prefixes `24A` / `24B`). Beta builds and earlier iOS versions are rejected before `krw_init` runs.

## Build

The repository ships a GitHub Actions workflow (`.github/workflows/build.yml`) that builds an **unsigned IPA** on `macos-15-intel` with `xcodegen` and `xcodebuild` (no signing identity required). Download `Vesper-unsigned-ipa` from the workflow run. To build locally on a Mac: `xcodegen generate`, then build the `Vesper` scheme for `iphoneos` with code signing disabled.

On-device, `Vesper.app` must be compiled with the arm64e ABI and the entitlements/entitlement-free context the exploit expects; sideload the unsigned IPA with your usual tooling (the app is not signed or notarised).

## Safety

- The exploit touches kernel memory and can panic the device. After two interrupted runs in a row, Vesper disables itself; reboot, wait for the counter to be reset with **Reset attempts**, then retry.
- Ownership changes also touch kernel memory (the APFS inode uid/gid). The inode layout and sanity checks are verified against iOS 27.0–27.2.1 by FilzaJailed27, but this is still the riskiest write path: if the device restarts during a change, ownership stays disabled until **Reset attempts** clears `Documents/.terminus_own_attempt`. Restore-original in Vesper restores file contents and permissions it changed, but does not hand ownership back to the original uid; changed paths are listed with timestamps in `Documents/terminus_owned.txt`. A reboot is recommended after edits since system daemons (`cfprefsd`, `misagent`, `online-auth-agent`, `launchd`) cache their files.
- Backups stay in the app container. Clearing the blacklist and every mod edit is reversible from the app as long as the container is not deleted.
- MobileGestalt changes are the riskiest part of Vesper: wrong combinations can bootloop or break Face ID. Vesper refuses empty/zero-byte plists, validates the binary output, writes in place, and keeps the original for restore.
- `mis.db` is backed up before every install/clear/restore. The bypass does not bypass OCSP blacklists, does not auto-trust enterprise certificates, and already-expired certs still need the system date set back to install or launch them (per MissedRevoke's notes).
- Blacklist files are identified by path; if a future iOS build moves them, the UI shows "not present on this build" rather than guessing.

## Credits and licenses

This project is **GPL-3.0** (`LICENSE`). It vendors and adapts work from:

- **Terminus** — ANE kernel R/W primitive, KASLR resolver, KPF kernelcache patchfinder, sandbox-token issuance (`Vendor/Terminus/`). Copyright the Revealer team, GPL-3.0 with exceptions. Credits: 0xjohnny (ANE exploit), ecc521 (KASLR), forcequit (RemoteCall), htrowii, weezerOSINT, Zword.
- **FilzaJailed27** by 34306 (GPL-3.0) — Terminus bring-up bridge structure, panic/failure attempt gating, launch-time token cache, and the APFS inode ownership implementation (`krw_apfs_take_ownership`) ported into `Vendor/Terminus/krw/sandbox_token.m`.
- **L1ght** by jaycetheog081-ux (AGPL-3.0) — packaging of the vendored Terminus tree (`VENDORED.md`).
- **libgrabkernel2** by Alfie CG (MIT) and **partial** by Dhinak G (MIT) — kernelcache download and partial ZIP reads.
- **lara-f2** (AGPL-3.0) and **lara** by rooootdev — the Remove Blacklist workflow and the file formats/keys for the Liquid Glass, MobileGestalt, hidden icons, 3-app bypass, OTA, Screen Time and preference tweaks; Vesper reimplements them in its own code with backups, verification and restore.
- **MissedRevoke** by khanhduytran0 (gist `e3ae92673a1acfe85ce5a50b59d28361`) — the mis.db SQL trigger approach for iOS 26+ revoke/expiry bypass.
- **LiveSimBooter** by khanhduytran0 — the guarded `online_auth` delete trigger that keeps profile replacement from failing a foreign-key check.

See `Vendor/Terminus/VENDORED.md`, `Vendor/Terminus/LICENSE.txt`, `Vendor/Terminus/partial/LICENSE` and `Vendor/Terminus/libgrabkernel2/LICENSE` for the full upstream notices.
