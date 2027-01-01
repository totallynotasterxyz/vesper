# Security and safety

Vesper is a research/customization tool for **arm64e iPhones and iPads on iOS 27.0–27.2.1 release builds (`24A` / `24B`)**. It is provided without warranty; using it can restart your device or leave it unbootable. Keep a backup and understand the risks before running the kernel exploit.

## Reporting

Open a private security advisory on the GitHub repository (or a minimal issue if advisories are unavailable) with the device (`hw.machine`), build (`kern.osversion`), Vesper version/build, and the diagnostics text copied from **Device Info → Copy report** or the Logs drawer. Logs contain paths and build information; review them before posting publicly.

## MIE / kernel-write surface

Vesper deliberately avoids cross-allocation kernel writes and prefers user-space file/plist work under `/var`. Every mod backs up originals under `Documents/ModBackups`, verifies read-back, and is restorable.

| Path | Kernel memory touched | Guard / recovery |
| --- | --- | --- |
| Prepare Access (sandbox escape) | Zero-clears the length of this process's own read-write sandbox extension via the zero carrier; issues tokens; optionally swaps `v_name` of a pinned directory vnode through the single `vnode+0xb8` pointer | Token cache per boot/build; interrupted-run counter pauses after two failures; Reset attempts clears it |
| APFS ownership fallback | Rewrites the APFS inode uid/gid of a specific file or directory to `mobile` through `krw_apfs_take_ownership` | Journal in `Documents/terminus_owned.txt`; `Documents/.terminus_own_attempt` marker pauses further changes after an interrupted run until **Reset attempts**; refuses `/System` |
| Mods (plists, SQLite triggers, file overwrites, deletion) | None beyond the ownership fallback above | Per-mod backups and read-back verification; confirmations for destructive actions |
| trustd cache clear/restore (`/private/var/protected/trustd/valid.sqlite3` + sidecars) | Temporary APFS ownership of the database, sidecars and trustd directory via the fallback above; trustd directory restored to its recorded owner/group, tombstone left owned by mobile at mode `0444` | Verified backup with SHA-256 and ownership manifest in `Documents/ModBackups/Trustd`; sanitized empty WAL-mode tombstone; restore validates backup, returns the original owner/mode from the manifest, and takes a safety backup + rollback; metadata restore failure is reported |

## Not supported by design

`/System` sealed-volume writes (fonts, color assets, material overrides), SpringBoard RemoteCall/Fluidity/Cylinder runtime hooks, app decryption, JIT/ptrace injection and WebKit respring hacks are intentionally omitted.
