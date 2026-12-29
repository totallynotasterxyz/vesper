//
//  vesper_remote_glue.m
//  Vesper RemoteCall integration glue
//

#import "vesper_remote_glue.h"
#import "RemoteCall.h"
#import <dlfcn.h>

static char kVSGetPidName[] = "getpid";
static char kVSExitName[] = "exit";

@implementation VSRCTransport {
    RemoteCall *_rc;
    NSString *_lastError;
}

+ (nullable NSString *)lastInitError {
    return [RemoteCall lastInitError];
}

+ (void)clearQuarantine {
    rc_term_quarantine_clear_all();
}

- (nullable instancetype)initWithProcessName:(NSString *)process
                                   migBypass:(BOOL)migBypass {
    self = [super init];
    if (!self) return nil;
    RemoteCall *rc = [[RemoteCall alloc] initWithProcess:process useMigFilterBypass:migBypass];
    if (!rc) {
        _lastError = [RemoteCall lastInitError];
        return nil;
    }
    _rc = rc;
    return self;
}

- (BOOL)isBroken {
    return _rc ? _rc.isBroken : NO;
}

- (BOOL)isTargetAlive {
    return _rc ? _rc.isTargetAlive : NO;
}

- (pid_t)pid {
    return _rc ? _rc.pid : 0;
}

- (uint64_t)taskAddr {
    return _rc ? _rc.taskAddr : 0;
}

- (nullable NSString *)lastErrorDetail {
    NSString *live = _rc.lastError;
    if (live.length) return live;
    return _lastError;
}

- (BOOL)selfTest {
    if (!_rc) {
        _lastError = @"RemoteCall session is not initialized.";
        return NO;
    }
    if (_rc.isBroken) {
        _lastError = _rc.lastError ?: @"RemoteCall session is marked broken.";
        return NO;
    }
    if (!_rc.isTargetAlive || _rc.pid <= 0) {
        _lastError = @"RemoteCall target is not alive.";
        return NO;
    }
    void *fn = dlsym(RTLD_DEFAULT, "getpid");
    if (!fn) {
        _lastError = @"getpid symbol not found.";
        return NO;
    }
    uint64_t args[1] = {0};
    _rc.lastError = nil;
    // RemoteCall enforces a 10s minimum timeout (milliseconds).
    uint64_t ret = (uint64_t)[_rc doRemoteCallStableWithTimeout:10000
                                                   functionName:kVSGetPidName
                                                functionPointer:fn
                                                           args:args
                                                       argCount:0];
    if (_rc.isBroken || _rc.lastError != nil) {
        _lastError = _rc.lastError ?: @"RemoteCall self-test failed.";
        return NO;
    }
    if ((pid_t)ret != _rc.pid || ret <= 0) {
        _lastError = [NSString stringWithFormat:
            @"RemoteCall self-test returned pid %lld for target pid %d.",
            (long long)ret, _rc.pid];
        return NO;
    }
    return YES;
}

- (BOOL)respringViaExit {
    if (!_rc) {
        _lastError = @"RemoteCall session is not initialized.";
        return NO;
    }
    if (_rc.isBroken) {
        _lastError = _rc.lastError ?: @"RemoteCall session is already broken.";
        return NO;
    }
    if (!_rc.isTargetAlive || _rc.pid <= 0) {
        _lastError = @"RemoteCall target is not alive.";
        return NO;
    }
    void *fn = dlsym(RTLD_DEFAULT, "exit");
    if (!fn) {
        _lastError = @"exit symbol not found.";
        return NO;
    }
    uint64_t args[1] = {0};
    _rc.lastError = nil;
    // exit(0) never returns when it runs in SpringBoard; the exception wait
    // times out because the target dies. This is strictly one-way.
    // RemoteCall enforces a 10s minimum timeout (milliseconds).
    (void)[_rc doRemoteCallStableWithTimeout:10000
                                 functionName:kVSExitName
                              functionPointer:fn
                                         args:args
                                     argCount:1];
    NSString *detail = _rc.lastError;
    if (!_rc.lastCallDelivered) {
        // The target was never resumed with exit(0); let the caller tear the
        // session down (quarantining it if the failure marked it broken).
        _lastError = detail ?: @"exit(0) was not delivered to SpringBoard.";
        return NO;
    }
    // Delivered: a missing reply is expected because exit(0) should terminate
    // SpringBoard. Never tear the session down against that target.
    _lastError = detail ?: @"exit(0) dispatched to SpringBoard; no reply expected.";
    return YES;
}

- (int)destroySession {
    if (!_rc) return 0;
    int result = [_rc destroyRemoteCall];
    _rc = nil;
    return result;
}

- (void)abandonSession {
    if (!_rc) return;
    // Keep the RemoteCall alive forever: its -dealloc calls
    // destroyRemoteCall, which must never run against a target that was asked
    // to exit via respringViaExit. The process exits soon anyway.
    static NSMutableArray *abandoned;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        abandoned = [NSMutableArray new];
    });
    @synchronized (abandoned) {
        [abandoned addObject:_rc];
    }
    _rc = nil;
}

@end
