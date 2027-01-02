// TerminusBridge.h — Vesper
// Objective-C surface over the vendored Terminus ANE kernel R/W engine.

#import <Foundation/Foundation.h>
#import <stdbool.h>
#import <sys/types.h>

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

/// Emit one line to the Terminus log (in-app log and NSLog).
FOUNDATION_EXPORT void vesper_note(NSString *line);

/// Re-consume the sandbox tokens cached for the current boot, if any.
FOUNDATION_EXPORT bool vesper_consume_cached_tokens(void);

/// YES when sandbox tokens for the current boot are cached in Documents.
FOUNDATION_EXPORT bool vesper_tokens_cached_for_boot(void);

/// Fallback for paths whose sandbox tokens could not be issued (for example
/// trustd/private/ocspcache.sqlite3): keep a zero-length read-write extension
/// active in this process so the sandbox stops denying those paths until the
/// process exits. Requires the kernel session to be ready.
FOUNDATION_EXPORT bool vesper_widen_sandbox_access(void);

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

/// Wrap a trustd mutation. Trustd lives under /private/var/protected, which
/// can stay sandbox-blocked (EPERM) even while the cached root tokens are
/// live. Returns 1 when a path window is open (must pair with
/// vesper_trustd_window_leave), 0 when direct writes work without one, -1
/// when the window could not open. Calls may nest.
FOUNDATION_EXPORT int vesper_trustd_window_enter(void);
FOUNDATION_EXPORT void vesper_trustd_window_leave(void);

/// Last trustd path-window error, or an empty string.
FOUNDATION_EXPORT NSString *vesper_trustd_window_error(void);

/// True while a trustd path window is open; realpath() reports redirected
/// paths under the stand-in directory for the duration.
FOUNDATION_EXPORT bool vesper_trustd_window_active(void);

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

/// Hand each APFS file or directory in `paths` back to a recorded owner and
/// group (for example trustd's parent directory after a temporary ownership
/// change). Same restart guard and journal as vesper_take_ownership.
FOUNDATION_EXPORT int vesper_restore_ownership(NSArray<NSString *> *paths,
                                                uid_t owner, gid_t group);

/// Last ownership error, or an empty string.
FOUNDATION_EXPORT NSString *vesper_ownership_error(void);

/// YES when a previous boot restarted during an ownership change.
FOUNDATION_EXPORT bool vesper_ownership_guard_tripped(void);

/// Clears the ownership panic marker and last error.
FOUNDATION_EXPORT void vesper_reset_ownership_guard(void);

/// Clears data-vault/restricted/immutable/append/nounlink BSD flags on the
/// given APFS inodes through Terminus kernel R/W. Paths whose lstat() is
/// refused because of those flags are resolved through the direct parent
/// directory or root name cache; accessible paths are validated against
/// lstat before any write. Returns a dictionary keyed by path holding the
/// original uid, gid, mode, flags and ino (NSNumber), or nil on failure (the
/// batch is rolled back). Uses the same restart guard/journal as ownership.
FOUNDATION_EXPORT NSDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> * _Nullable
vesper_clear_apfs_blocking_flags(NSArray<NSString *> *paths);

/// Restores one APFS inode's BSD flags through Terminus kernel R/W. Used as
/// a fallback when lchflags() cannot restore protected flags. Returns YES on
/// verified write, NO on failure (see vesper_flags_error).
FOUNDATION_EXPORT BOOL vesper_set_apfs_flags(NSString *path, uint32_t flags);

/// Last APFS flag error, or an empty string.
FOUNDATION_EXPORT NSString *vesper_flags_error(void);

NS_ASSUME_NONNULL_END
