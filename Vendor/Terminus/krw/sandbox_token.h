#import <Foundation/Foundation.h>

#import "krw.h"

NS_ASSUME_NONNULL_BEGIN

/// Opens this process's sandbox for its lifetime on top of an initialized
/// Terminus session (krw_init must have returned KRWStatusOK).
///
/// The process consumes an ordinary read-write extension for its own
/// container. That extension's kernel record is located through
/// allproc -> proc -> proc_ro -> ucred -> label -> sandbox -> extension set.
/// Only its own data and length fields are rewritten in place: the path
/// becomes "/" and the length becomes 1, so the extension covers every path.
/// The handle is kept until the process exits. No cred, ucred, label, list
/// pointer or class pointer is written, so A19 MTE tag stores and read-only
/// kernel zones are left untouched. Unix permissions and APFS flags still
/// apply after the sandbox opens.
///
/// The active extension is what opens this process. The function may also
/// issue path -> token entries for `paths` while the extension is active;
/// passing such a token to sandbox_extension_consume() in a later process
/// restores access without the exploit (e.g. for "/"). Returns a non-nil
/// dictionary (possibly empty) on success, or nil and sets `failure` on error.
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
