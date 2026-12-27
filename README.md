# Vesper

A small iOS 27 toolbox for **Terminus** (ANE kernel R/W) with one job done properly: **Remove Blacklist**.

- **Prepare Access** — asks for confirmation first, keeps the screen awake and takes a short background-task assertion while it works, then downloads the exact-build kernelcache (if there is no static profile), derives the ANE geometry with the in-tree KPF patchfinder, resolves the KASLR slide, runs the Terminus ANE primitive, and consumes sandbox extensions for `/` and `/private/var`. Tokens are cached per boot: relaunching the app restores access instantly without re-running the exploit.
- **Remove Blacklist** — lists the three `MobileIdentityData` revocation plists (`Rejections.plist`, `AuthListBannedUpps.plist`, `AuthListBannedCdHashes.plist`), shows entry counts, file paths and plist previews (refreshing automatically as soon as access opens). Clearing writes a verified copy of each original into a unique `Documents/BlacklistBackups/<timestamp>/` folder, overwrites the live list in place with an empty XML plist, and verifies the read-back. If the overwrite or verification fails, the original bytes are rolled back immediately and the failure is reported. Backups show their file count in the Backups menu, restore validates the plist and recreates a missing destination, and all backups can be deleted. Clearing is disabled until sandbox access is live.
- **Device checks** — a read-only Checks sheet verifies the support gate, interrupted-run counter, a live sandbox write test, the boot token cache, readability/emptiness of the three lists, backups, free storage for the kernelcache and the last recorded run.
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
- Backups stay in the app container. Clearing the blacklist is reversible from the app as long as the container is not deleted.
- Blacklist files are identified by path; if a future iOS build moves them, the UI shows "not present on this build" rather than guessing.

## Credits and licenses

This project is **GPL-3.0** (`LICENSE`). It vendors and adapts work from:

- **Terminus** — ANE kernel R/W primitive, KASLR resolver, KPF kernelcache patchfinder, sandbox-token issuance (`Vendor/Terminus/`). Copyright the Revealer team, GPL-3.0 with exceptions. Credits: 0xjohnny (ANE exploit), ecc521 (KASLR), forcequit (RemoteCall), htrowii, weezerOSINT, Zword.
- **FilzaJailed27** by 34306 (GPL-3.0) — Terminus bring-up bridge structure, panic/failure attempt gating, launch-time token cache.
- **L1ght** by jaycetheog081-ux (AGPL-3.0) — packaging of the vendored Terminus tree (`VENDORED.md`).
- **libgrabkernel2** by Alfie CG (MIT) and **partial** by Dhinak G (MIT) — kernelcache download and partial ZIP reads.
- **lara-f2** (AGPL-3.0) and **lara** by rooootdev — the Remove Blacklist workflow this app reimplements with backups, verification and restore.

See `Vendor/Terminus/VENDORED.md`, `Vendor/Terminus/LICENSE.txt`, `Vendor/Terminus/partial/LICENSE` and `Vendor/Terminus/libgrabkernel2/LICENSE` for the full upstream notices.
