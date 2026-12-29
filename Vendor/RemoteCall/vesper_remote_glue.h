//
//  vesper_remote_glue.h
//  Vesper RemoteCall integration glue
//
//  Thin Objective-C wrapper around the ported TaskRop RemoteCall session so
//  Swift never has to deal with its C/ObjC method signatures directly.
//

#ifndef vesper_remote_glue_h
#define vesper_remote_glue_h

#import <Foundation/Foundation.h>
#import <sys/types.h>

NS_ASSUME_NONNULL_BEGIN

/// Experimental RemoteCall session bound to a target process (SpringBoard).
/// Every call must be serialized by the caller; RemoteCall is not reentrant.
@interface VSRCTransport : NSObject

@property (nonatomic, readonly) BOOL isBroken;
@property (nonatomic, readonly) BOOL isTargetAlive;
@property (nonatomic, readonly) pid_t pid;
@property (nonatomic, readonly) uint64_t taskAddr;
@property (nonatomic, readonly, nullable) NSString *lastErrorDetail;

/// Returns the last init error recorded by RemoteCall (or nil).
+ (nullable NSString *)lastInitError;

/// Clears RemoteCall's quarantine blocks. Only safe after the old target has
/// exited/resprung; Vesper intentionally does not expose this in its UI.
+ (void)clearQuarantine;

/// Creates a RemoteCall session for the named process. Returns nil on failure.
- (nullable instancetype)initWithProcessName:(NSString *)process
                                   migBypass:(BOOL)migBypass NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Runs a getpid() remote call and checks it matches the target pid.
- (BOOL)selfTest;

/// One-way respring experiment: invokes exit(0) inside the target process.
/// Returns YES once the exit(0) reply was handed to the target (the expected
/// outcome is a timeout/break because the target dies). Returns NO when the
/// session was already broken/dead or the call failed before delivery, in
/// which case normal destroySession teardown is safe.
- (BOOL)respringViaExit;

/// Normal teardown. Restores target thread state or quarantines a broken
/// session. Safe to call once; subsequent calls return 0.
- (int)destroySession;

/// Intentionally leaks the underlying RemoteCall object so its deallocator
/// never calls destroyRemoteCall against a dead/respawning target.
- (void)abandonSession;

@end

NS_ASSUME_NONNULL_END

#endif /* vesper_remote_glue_h */
