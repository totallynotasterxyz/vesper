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
| RemoteCall (experimental, opt-in) | Holds a persistent kernel-session lease; TaskRop parks a SpringBoard thread, redirects exception replies, reads/writes SpringBoard and kernel memory (task/thread/IPC/vm_map fields, synthetic exception thread) and invokes remote functions such as `getpid()` and `exit(0)` | Off by default; requires a verified signed offsets profile for the exact machine/build/kernel UUID (fail-closed structural invariants, Ed25519 signature and wide-VA checks) and a prepared Terminus session; serialized R/W validates wide-VA pointers on every call; broken sessions are quarantined until SpringBoard exits/resprings; manual profile Refresh is disabled while connecting/live; respring is confirmed, one-way, abandons the session and is unproven on iOS 27; memory-only effects are lost on respring/reboot |

## Experimental RemoteCall

RemoteCall is not part of the stable mis.db/ownership/backup path. It stays disabled unless the user enables the persisted opt-in toggle, never fetches or applies offsets on launch without a valid cached signed profile, and only reads the network on an explicit Refresh. Cached profiles live at `Library/Caches/offsets_profiles/<machine>-<build>.signed.v4.json`; cached source/ETag/metadata/negative markers sit next to them. A connect that fails after the synthetic exception session is created can leave SpringBoard quarantined; follow any `respring before reinitializing` message by respringing or rebooting before trying again. The experimental respring asks SpringBoard to call `exit(0)` through RemoteCall and deliberately leaks/abandons the session object instead of calling `destroyRemoteCall` against a dying process. Phase 1 exposes transport only; no persistent SpringBoard tweaks are installed.

## Not supported by design

`/System` sealed-volume writes (fonts, color assets, material overrides), other SpringBoard Fluidity/Cylinder runtime hooks beyond the explicitly opt-in experimental RemoteCall session, app decryption, JIT/ptrace injection and WebKit respring hacks are intentionally omitted.
