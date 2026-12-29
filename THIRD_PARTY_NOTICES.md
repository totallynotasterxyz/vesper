# Third-party notices

Vesper is licensed under the **GNU Affero General Public License v3.0** (`LICENSE`), because it adapts AGPL-3.0 code from lara-f2 and L1ght. Terminus is GPL-3.0 with exceptions; GPLv3 section 13 permits combining these works.

## Vendored components (`Vendor/Terminus`)

| Component | Author / source | License | Notes |
| --- | --- | --- | --- |
| Terminus | The Revealer team (0xjohnny, ecc521, forcequit, htrowii, weezerOSINT, Zword) | GPL-3.0 with Terminus exceptions (`Vendor/Terminus/LICENSE.txt`) | ANE kernel R/W, KASLR resolver, KPF kernelcache patchfinder, sandbox-token issuance |
| FilzaJailed27 | 34306 | GPL-3.0 | Enhanced Terminus integration: exact-build patchfinder, dynamic target-profile derivation, MTE-aware stores, `krw_apfs_take_ownership`, directory-vnode name window (adapted into `krw/sandbox_token.m` and `App/TerminusBridge.m`) |
| L1ght | jaycetheog081-ux | AGPL-3.0 | Packaging of the vendored Terminus tree |
| libgrabkernel2 | Alfie CG | MIT (`Vendor/Terminus/libgrabkernel2/LICENSE`) | Exact-build kernelcache downloader |
| partial | Dhinak G | MIT (`Vendor/Terminus/partial/LICENSE`) | Partial ZIP reader |

## Adapted tweak formats and code

### lara-f2 and lara (AGPL-3.0)

lara-f2 (by rooootdev and contributors) and lara provide the Remove Blacklist workflow, preference keys and file formats for Liquid Glass, MobileGestalt, hidden icons, 3-app bypass, OTA, Screen Time and related tweaks, and the source material for Passcode Theme, Card Overwrite, Supervision, Watch Pairing Override, Call Recording Sound, Lock Screen Duration, Show Hidden Icons, the Daemon Manager catalog (ported from Cyanide's `daemon_catalog.m`, based on Nugget's daemon list), the Cache Cleaner targets and the VarClean ruleset. Vesper reimplements the file/plist-only operations in its own code with backups, verification and restore.

### RemoteCall and signed offsets profile (`Vendor/RemoteCall`)

Vesper's opt-in experimental RemoteCall layer adapts lara-f2's `TaskRop` RemoteCall implementation (`RemoteCall.m`, `thread.m`, `vm.m`, `exc.m`, `pac.m`, headers; original RemoteCall helper by seo, with Terminus exception-reply session work and other upstream credits from lara-f2), its signed remote offsets profile parser/verifier (`offsets_profile.m`, `offsets_pubkey.h`; profile data from the lara-f2 signed profile service) and lara's compatibility `ds_*` kernel-helper semantics, rewritten onto Vesper's vendored Terminus engine. All of `Vendor/RemoteCall/` is distributed under AGPL-3.0 as part of Vesper and carries its upstream attribution in the source headers. The Swift profile fetch/cache flow in `App/RemoteProfileStore.swift` is adapted from lara-f2's `RemoteProfileUpdater.swift`. Other kernel/VFS-only lara features, `/System`-sealed writes and JIT/decrypt features remain omitted.

### VarClean rules (`App/VarCleanRules.json`)

Adapted from lara-f2's `VarCleanRules.json` (credits: m1337v). Distributed under AGPL-3.0 as part of Vesper.

### MissedRevoke

khanhduytran0 — `mis.db` SQL trigger approach for the iOS 26+ revoke/expiry bypass (gist `e3ae92673a1acfe85ce5a50b59d28361`).

### LiveSimBooter

khanhduytran0 — guarded `online_auth` delete trigger that avoids the foreign-key failure on profile replacement.

### Full license texts

- Vesper: `LICENSE` (AGPL-3.0)
- Terminus: `Vendor/Terminus/LICENSE.txt` (GPL-3.0 with Terminus exceptions)
- libgrabkernel2: `Vendor/Terminus/libgrabkernel2/LICENSE` (MIT)
- partial: `Vendor/Terminus/partial/LICENSE` (MIT)
