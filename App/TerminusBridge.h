// TerminusBridge.h — Vesper
// Objective-C surface over the vendored Terminus ANE kernel R/W engine.

#import <Foundation/Foundation.h>
#import <stdbool.h>
#import <stddef.h>
#import <stdint.h>

NS_ASSUME_NONNULL_BEGIN

/// YES when this machine/build pair is an arm64e iPhone/iPad on a release
/// 24A/24B build (iOS 27.0–27.2.1). Beta suffixes fail closed.
FOUNDATION_EXPORT bool vesper_build_supported(void);

/// Human-readable offset profile status for the running machine + build.
/// Either "<profile> · built-in" or "<machine>-<build> · kernelcache KPF".
FOUNDATION_EXPORT NSString *vesper_target_summary(void);

/// YES when a static KRWTargetProfile row already covers this build.
FOUNDATION_EXPORT bool vesper_profile_is_static(void);

/// Receives every Terminus log line on the thread that produced it.
FOUNDATION_EXPORT void vesper_set_log_handler(void (^ _Nullable handler)(NSString *line));

/// Re-consume the sandbox tokens cached for the current boot, if any.
FOUNDATION_EXPORT bool vesper_consume_cached_tokens(void);

/// YES when sandbox tokens for the current boot are cached in Documents.
FOUNDATION_EXPORT bool vesper_tokens_cached_for_boot(void);

/// Number of runs of this build that were interrupted (panic or kill) and
/// never reached cleanup. Two in a row pause the exploit.
FOUNDATION_EXPORT NSInteger vesper_interrupted_run_count(void);

/// YES when the exploit is paused until the user resets the attempt counter.
FOUNDATION_EXPORT bool vesper_attempts_blocked(void);

/// Last recorded status line from a previous run, or nil when none exists.
FOUNDATION_EXPORT NSString * _Nullable vesper_persisted_status(void);

/// Run the full Terminus bring-up: kernelcache download (if needed), KPF
/// offset derivation (if no static row), KASLR slide resolution, ANE
/// primitive init, then in-place zeroing of this process's own read-write
/// sandbox extension length (no cred/label/list/path writes). While widened,
/// "/", "/private/var" and the exact mis.db directory tokens are issued and
/// cached for later launches. If ProvisioningProfiles still returns EPERM
/// with the tokens live, a temporary directory-vnode path window is probed
/// and remembered for mis.db operations. Returns 0 on success.
FOUNDATION_EXPORT int vesper_sandbox_escape(void);

/// Last one-line status, safe to display in the UI.
FOUNDATION_EXPORT NSString *vesper_last_status(void);

/// Live check: can this process write outside its container and reach the
/// protected MobileDevice paths without a sandbox denial right now?
FOUNDATION_EXPORT bool vesper_has_sandbox_access(void);

/// One-line live write-probe report for /private/var/mobile,
/// /private/var/MobileDevice and .../ProvisioningProfiles (plus mis.db
/// O_RDWR, ownership/mode/flags and the validated path window). Each entry
/// is writable, traversable, dac-blocked, sandbox-blocked, missing,
/// read-only-fs or error with the errno, separated by "; ".
FOUNDATION_EXPORT NSString *vesper_sandbox_probe_summary(void);

/// YES when writes to mis.db's directory need the directory-vnode path
/// window (a validated window is remembered for this boot/build).
FOUNDATION_EXPORT bool vesper_misdb_window_available(void);

/// Human-readable window state: "none", "ProvisioningProfiles",
/// "MobileDevice" or another directory name.
FOUNDATION_EXPORT NSString *vesper_misdb_window_state(void);

/// Last path-window error, or an empty string.
FOUNDATION_EXPORT NSString *vesper_misdb_window_error(void);

/// Wrap a mis.db operation. Returns 1 when a path window is open for the
/// caller (must pair with vesper_misdb_window_leave), 0 when direct writes
/// already work or tokens are not live, -1 when the window could not open.
/// Calls may nest; the window is restored when the outermost call leaves.
FOUNDATION_EXPORT int vesper_misdb_window_enter(void);
FOUNDATION_EXPORT void vesper_misdb_window_leave(void);

/// Clears panic/failure counters so the user can retry after a reboot.
FOUNDATION_EXPORT void vesper_reset_attempts(void);

/// Hand each APFS file or directory in `paths` to the current user (uid)
/// by rewriting its in-memory APFS inode through Terminus kernel R/W, so
/// POSIX permissions no longer block writes to root-owned or immutable
/// system files. Opens one short kernel session. Returns the number of
/// paths changed, 0 when nothing needed changing, or -1 on failure (see
/// vesper_ownership_error). A device restart during a change arms a guard
/// that disables further ownership changes until vesper_reset_ownership_guard.
FOUNDATION_EXPORT int vesper_take_ownership(NSArray<NSString *> *paths);

/// Last ownership error, or an empty string.
FOUNDATION_EXPORT NSString *vesper_ownership_error(void);

/// YES when a previous boot restarted during an ownership change.
FOUNDATION_EXPORT bool vesper_ownership_guard_tripped(void);

/// Clears the ownership panic marker and last error.
FOUNDATION_EXPORT void vesper_reset_ownership_guard(void);

// MARK: - Experimental RemoteCall kernel lease and locked R/W bridge

/// Acquire one reference to the live Terminus kernel session. The caller
/// must hold it across a RemoteCall session so path-window/ownership cleanup
/// cannot tear the kernel transport down mid-operation. Returns 0 on success
/// (the session is ready), or a negative error/status code. Requires a
/// verified signed offsets profile. Pair every successful acquire with
/// vesper_kernel_lease_release().
FOUNDATION_EXPORT int vesper_kernel_lease_acquire(void);
FOUNDATION_EXPORT void vesper_kernel_lease_release(void);
FOUNDATION_EXPORT NSInteger vesper_kernel_lease_count(void);

/// Live state probes safe to call from any thread.
FOUNDATION_EXPORT bool vesper_kernel_ready(void);
FOUNDATION_EXPORT uint64_t vesper_kernel_slide(void);
FOUNDATION_EXPORT uint64_t vesper_kernel_base(void);

/// Serialized, profile-validated kernel R/W used only by the experimental
/// RemoteCall compatibility layer. Addresses are validated against the
/// signed profile's wide-VA rules before reaching Terminus. All return 0 on
/// success and a negative value on failure.
FOUNDATION_EXPORT int vesper_krw_read_bytes(uint64_t address, void *out,
                                            size_t size);
FOUNDATION_EXPORT int vesper_krw_write_bytes(uint64_t address,
                                             const void *in, size_t size);
FOUNDATION_EXPORT int vesper_krw_write64_exact(uint64_t address,
                                               uint64_t value);
FOUNDATION_EXPORT int vesper_krw_write32_exact(uint64_t address,
                                               uint32_t value);

/// Serialize signed-profile application with Terminus kernel operations and
/// reject it while any RemoteCall lease is held, so applied offset globals
/// cannot change underneath a live RemoteCall session. Returns true only when
/// the full signed-profile validation succeeded and the profile is applied.
FOUNDATION_EXPORT bool vesper_kernel_apply_remote_profile(char * _Nullable err,
                                                           size_t errsz);
FOUNDATION_EXPORT void vesper_kernel_clear_remote_profile_state(void);

/// Verify a candidate signed profile or the cached profile completely without
/// disturbing the applied profile state, serialized under the kernel lock so
/// temporary validation state is never observed by kernel operations.
FOUNDATION_EXPORT bool vesper_kernel_verify_signed_profile_structural(
    const uint8_t * _Nullable bytes, size_t len, const char *machine,
    const char *build, char * _Nullable err, size_t errsz);
FOUNDATION_EXPORT bool vesper_kernel_load_cached_signed_profile_structural(
    const char *machine, const char *build, char * _Nullable err,
    size_t errsz);

NS_ASSUME_NONNULL_END
