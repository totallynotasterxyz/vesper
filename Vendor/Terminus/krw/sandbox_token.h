#import <Foundation/Foundation.h>

#import "krw.h"

NS_ASSUME_NONNULL_BEGIN

/// Opens this process's sandbox for its lifetime on top of an initialized
/// Terminus session (krw_init must have returned KRWStatusOK).
///
/// The process consumes an ordinary read-write extension for its own
/// container. That extension's kernel record is located through
/// allproc -> proc -> proc_ro -> ucred -> label -> sandbox -> extension set.
/// Only its length field is cleared in place, using the zero carrier: a
/// zero-length extension matches every path prefix, so it covers every path.
/// The unsigned-max carrier is never used on this small heap record (its
/// side read crosses into a neighbouring MTE-tagged allocation and faults on
/// H18/A19). No cred, ucred, label, list pointer, class pointer or path
/// pointer is written, so A19 MTE tag stores and read-only kernel zones are
/// left untouched. Unix permissions and APFS flags still apply after the
/// sandbox opens.
///
/// While the widened extension is active the function issues path -> token
/// entries for `paths` (e.g. "/" and "/private/var"). If at least one token is
/// issued, it releases the widened handle so the patched record does not
/// outlive the call; the caller consumes the tokens in this process and can
/// cache them so a later launch in the same boot restores access without the
/// exploit. If no token could be issued, the widened own extension is proved
/// with a live write probe and its handle is kept active until exit instead.
/// Returns a non-nil dictionary (possibly empty) on success, or nil and sets
/// `failure` on error.
FOUNDATION_EXPORT NSDictionary<NSString *, NSString *> *_Nullable
krw_sandbox_issue_tokens(NSArray<NSString *> *paths,
                         krw_log_block_t _Nullable logger,
                         NSString *_Nullable *_Nullable failure);

/// Makes `owner` the owner of each path by rewriting the uid in the file's
/// in-memory APFS inode. With `group` (gid_t)-1 the group is kept, except
/// group 0, which follows the owner; any other value is set as given. Needs an initialized session. Paths on a read-only volume, symlinks
/// and paths already owned by `owner` are skipped. Returns the paths now owned
/// by `owner`; `failure` is set when the batch stopped early.
FOUNDATION_EXPORT NSArray<NSString *> *krw_apfs_take_ownership(
    NSArray<NSString *> *paths, uid_t owner, gid_t group,
    krw_log_block_t _Nullable logger,
    NSString *_Nullable *_Nullable failure);

NS_ASSUME_NONNULL_END
