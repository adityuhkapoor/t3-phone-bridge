#import "T3InProcessAutomation.h"
#import <LocalAuthentication/LocalAuthentication.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <unistd.h>

// Clean-room runtime forward declarations for Xcode's embedded/DDI XCTest classes.
@interface NSObject (T3XCTRuntime)
+ (void)initiateSharedSessionWithCompletion:(void (^)(id _Nullable session, NSError * _Nullable error))completion;
- (void)registerInvalidationHandler:(void (^)(void))handler;
- (id _Nullable)daemonProxy;
- (id _Nullable)remoteInterfaceCapabilities;
+ (id _Nullable)sharedInstance;
- (BOOL)isAutomationModeEnabled;
- (BOOL)automationModeRequiresAuthentication;

- (instancetype)initWithUniformTypeIdentifier:(NSString *)uti compressionQuality:(CGFloat)quality;
- (instancetype)initWithScreenID:(NSInteger)screenID rect:(CGRect)rect encoding:(id)encoding;
- (NSData * _Nullable)data;

- (instancetype)initForTouchAtPoint:(CGPoint)point offset:(NSTimeInterval)offset;
- (void)moveToPoint:(CGPoint)point atOffset:(NSTimeInterval)offset;
- (void)liftUpAtOffset:(NSTimeInterval)offset;
- (instancetype)initWithName:(NSString *)name interfaceOrientation:(NSInteger)orientation;
- (void)addPointerEventPath:(id)path;

+ (id)deviceEventWithPage:(NSUInteger)page usage:(NSUInteger)usage duration:(NSTimeInterval)duration;

- (void)_XCT_loadAccessibilityWithTimeout:(NSTimeInterval)timeout reply:(void (^)(BOOL loaded, NSError * _Nullable error))reply;
- (void)_XCT_setAXTimeout:(NSTimeInterval)timeout reply:(void (^)(NSError * _Nullable error))reply;
- (void)launchApplicationWithPath:(NSString * _Nullable)path
                         bundleID:(NSString *)bundleID
                        arguments:(NSArray<NSString *> *)arguments
                      environment:(NSDictionary<NSString *, NSString *> *)environment
                       completion:(void (^)(BOOL ok, NSError * _Nullable error))completion;
+ (id)sharedDevice;
- (id _Nullable)accessibilityInterface;
- (NSArray * _Nullable)activeApplications;
- (NSArray * _Nullable)activeForegroundApplications;
- (id _Nullable)systemApplication;
- (NSDictionary * _Nullable)defaultParameters;
- (id _Nullable)requestSnapshotForElement:(id)element
                               attributes:(NSArray<NSString *> * _Nullable)attributes
                               parameters:(NSDictionary * _Nullable)parameters
                                    error:(NSError * _Nullable * _Nullable)error;
+ (id)mainScreen;
- (long long)displayID;

- (id _Nullable)automationModeInterface;
- (BOOL)enableAutomationModeWithError:(NSError * _Nullable * _Nullable)error;
- (BOOL)synthesizeWithError:(NSError * _Nullable * _Nullable)error;
- (void)_XCT_requestScreenshot:(id)request withReply:(void (^)(id _Nullable image, NSError * _Nullable error))reply;
- (void)_XCT_requestScreenshotWithReply:(void (^)(NSData * _Nullable data, NSError * _Nullable error))reply;
- (void)_XCT_requestScreenshotOfScreenWithID:(NSInteger)screenID
                                    withRect:(CGRect)rect
                                         uti:(NSString *)uti
                          compressionQuality:(CGFloat)quality
                                   withReply:(void (^)(NSData * _Nullable data, NSError * _Nullable error))reply;
- (void)_XCT_synthesizeEvent:(id)record completion:(void (^)(NSError * _Nullable error))completion;
- (void)_XCT_performDeviceEvent:(id)event completion:(void (^)(NSError * _Nullable error))completion;
- (void)_XCT_sendString:(NSString *)string maximumFrequency:(NSUInteger)frequency completion:(void (^)(NSError * _Nullable error))completion;
- (void)_XCT_launchApplicationWithBundleID:(NSString *)bundleID
                                 arguments:(NSArray<NSString *> *)arguments
                               environment:(NSDictionary<NSString *, NSString *> *)environment
                                completion:(void (^)(NSError * _Nullable error))completion;
- (void)_XCT_requestElementAtPoint:(CGPoint)point reply:(void (^)(id _Nullable element, NSError * _Nullable error))reply;
- (void)_XCT_fetchSnapshotForElement:(id)element
                          attributes:(NSArray<NSString *> *)attributes
                          parameters:(NSDictionary *)parameters
                               reply:(void (^)(id _Nullable snapshot, NSError * _Nullable error))reply;
@end

typedef NS_ENUM(NSInteger, T3SessionState) {
    T3SessionStateIdle = 0,
    T3SessionStateInitiating = 1,
    T3SessionStateOpen = 2,
    T3SessionStateInvalidated = 3,
};

static id gRetainedSession = nil;
static id gRetainedProxy = nil;
static BOOL gFrameworksLoaded = NO;
static BOOL gAuthProbed = NO;
static BOOL gIsAuthorized = NO;
static NSString *gLastAuthError = @"";
static NSString *gLastAuthErrorDomain = @"";
static NSInteger gLastAuthErrorCode = 0;
static NSString *gSessionUUID = @"";
static NSString *gLastDetail = @"uninitialized";
static NSLock *gStateLock = nil;

// Process-wide session state machine (confined strictly to gSessionQueue).
static dispatch_queue_t gSessionQueue = nil;
static T3SessionState gSessionState = T3SessionStateIdle;
static BOOL gDidEverInitiateSharedSession = NO;
static NSError *gSessionTerminalError = nil;
static NSMutableArray<T3AutoVoidCompletion> *gPendingSessionCompletions = nil;

// Single-flight automation mode coordinator (gAutoModeCoordQueue) + blocking worker (gAutoModeWorkQueue).
static dispatch_queue_t gAutoModeCoordQueue = nil;
static dispatch_queue_t gAutoModeWorkQueue = nil;
static BOOL gAutoModeInFlight = NO;
static NSMutableArray<T3AutoVoidCompletion> *gPendingAutoModeCompletions = nil;
static CFAbsoluteTime gAutoModeCooldownUntil = 0;
static NSError *gAutoModeCooldownError = nil;
static const NSTimeInterval kAutoModeErrorCooldownSec = 5.0;

// Cached UI metrics for deadlock-free off-main-thread reads.
static NSInteger gCachedOrientation = 1;
static CGRect gCachedScreenBounds = {{0, 0}, {393, 852}};

static NSError *T3MakeError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"dev.t3bridge.inprocess"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSString *T3FormatNSError(NSError * _Nullable error) {
    if (!error) return @"";
    return [NSString stringWithFormat:@"%@(%ld): %@",
            error.domain ?: @"?",
            (long)error.code,
            error.localizedDescription ?: @"unknown"];
}

static BOOL T3IsNotAuthorizedError(NSError * _Nullable error) {
    return (error != nil &&
            [error.domain isEqualToString:@"XCTDaemonErrorDomain"] &&
            error.code == 41);
}

static BOOL T3ErrorHasLAErrorCode(NSError * _Nullable error, NSInteger code) {
    NSError *cur = error;
    for (int depth = 0; cur != nil && depth < 6; depth++) {
        if (([cur.domain isEqualToString:LAErrorDomain] ||
             [cur.domain isEqualToString:@"com.apple.LocalAuthentication"]) &&
            cur.code == code) {
            return YES;
        }
        id underlying = cur.userInfo[NSUnderlyingErrorKey];
        cur = [underlying isKindOfClass:NSError.class] ? (NSError *)underlying : nil;
    }
    return NO;
}

static BOOL T3IsNotInteractiveError(NSError * _Nullable error) {
    return T3ErrorHasLAErrorCode(error, LAErrorNotInteractive);
}

static BOOL T3IsUserCancelError(NSError * _Nullable error) {
    return T3ErrorHasLAErrorCode(error, LAErrorUserCancel);
}

static BOOL T3ShouldCooldownAutoModeError(NSError * _Nullable error) {
    return T3IsUserCancelError(error) || T3IsNotInteractiveError(error);
}

static void T3AppendDetailLocked(NSString *tag) {
    if (tag.length == 0) return;
    NSString *base = gLastDetail ?: @"";
    if ([base containsString:tag]) return;
    NSString *next = base.length > 0 ? [NSString stringWithFormat:@"%@ %@", base, tag] : tag;
    if (next.length > 512) {
        next = [next substringFromIndex:next.length - 512];
    }
    gLastDetail = next;
}

static void T3RecordAuthorizedOK(void) {
    [gStateLock lock];
    gAuthProbed = YES;
    gIsAuthorized = YES;
    gLastAuthError = @"";
    gLastAuthErrorDomain = @"";
    gLastAuthErrorCode = 0;
    [gStateLock unlock];
}

static void T3RecordAuthFailure(NSError * _Nullable error) {
    if (!error) return;
    NSString *desc = T3FormatNSError(error);
    id underlyingObj = error.userInfo[NSUnderlyingErrorKey];
    NSError *rootErr = [underlyingObj isKindOfClass:NSError.class] ? (NSError *)underlyingObj : error;
    [gStateLock lock];
    gAuthProbed = YES;
    gIsAuthorized = NO;
    gLastAuthError = desc;
    gLastAuthErrorDomain = rootErr.domain ?: (error.domain ?: @"");
    gLastAuthErrorCode = rootErr ? rootErr.code : error.code;
    if (T3IsNotAuthorizedError(error)) {
        T3AppendDetailLocked(@"auth=DENIED(41)");
    }
    [gStateLock unlock];
}

static void T3RecordDaemonError(NSError * _Nullable error) {
    if (!error) return;
    if (T3IsNotAuthorizedError(error)) {
        T3RecordAuthFailure(error);
    }
}

static void T3RecordAutoHealAttempt(void) {
    [gStateLock lock];
    T3AppendDetailLocked(@"autoHeal41=retry");
    [gStateLock unlock];
}

static NSError *T3CombineAuth41Error(NSError *originalError, NSError * _Nullable autoErr) {
    NSString *hint = @"";
    if (T3IsNotInteractiveError(autoErr)) {
        hint = @" (device locked or interactive authentication required)";
    } else if (T3IsUserCancelError(autoErr)) {
        hint = @" (user cancelled interactive authentication)";
    }
    NSString *msg = [NSString stringWithFormat:@"%@; enableAutomationMode failed: %@%@",
                     T3FormatNSError(originalError),
                     autoErr ? T3FormatNSError(autoErr) : @"unknown error",
                     hint];
    NSMutableDictionary *userInfo = [NSMutableDictionary dictionary];
    userInfo[NSLocalizedDescriptionKey] = msg;
    if (autoErr) {
        userInfo[NSUnderlyingErrorKey] = autoErr;
    }
    return [NSError errorWithDomain:originalError.domain ?: @"XCTDaemonErrorDomain"
                               code:originalError.code
                           userInfo:userInfo];
}

static void T3RetryAfterEnableAutomationMode(NSError *originalError,
                                             void (^retryBlock)(void),
                                             void (^failBlock)(NSError *combinedError)) {
    T3RecordAutoHealAttempt();
    [T3InProcessAutomation enableAutomationModeWithCompletion:^(NSError * _Nullable autoErr) {
        if (autoErr == nil) {
            retryBlock();
        } else {
            NSError *combined = T3CombineAuth41Error(originalError, autoErr);
            T3RecordAuthFailure(combined);
            failBlock(combined);
        }
    }];
}

static NSString *T3XMLEscape(NSString *input) {
    if (!input) return @"";
    NSMutableString *out = [input mutableCopy];
    [out replaceOccurrencesOfString:@"&" withString:@"&amp;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@"\"" withString:@"&quot;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@"<" withString:@"&lt;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@">" withString:@"&gt;" options:0 range:NSMakeRange(0, out.length)];
    return out;
}

static void T3RunOnMainBounded(NSTimeInterval timeoutSec, dispatch_block_t block) {
    if (NSThread.isMainThread) {
        block();
        return;
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        block();
        dispatch_semaphore_signal(sem);
    });
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeoutSec * NSEC_PER_SEC)));
}

static NSInteger T3CurrentInterfaceOrientation(void) {
    T3RunOnMainBounded(0.25, ^{
        NSInteger detected = 0;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:UIWindowScene.class]) {
                detected = (NSInteger)((UIWindowScene *)scene).interfaceOrientation;
                break;
            }
        }
        if (detected > 0) {
            [gStateLock lock];
            gCachedOrientation = detected;
            [gStateLock unlock];
        }
    });
    [gStateLock lock];
    NSInteger orient = gCachedOrientation;
    [gStateLock unlock];
    return orient > 0 ? orient : 1;
}

static CGPoint T3MainScreenCenter(void) {
    T3RunOnMainBounded(0.25, ^{
        CGRect bounds = UIScreen.mainScreen.bounds;
        if (!CGRectIsEmpty(bounds)) {
            [gStateLock lock];
            gCachedScreenBounds = bounds;
            [gStateLock unlock];
        }
    });
    [gStateLock lock];
    CGRect bounds = gCachedScreenBounds;
    [gStateLock unlock];
    return CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
}

static id _Nullable T3SharedXAMObserver(void) {
    static dispatch_once_t onceToken;
    static BOOL gLoaded = NO;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen("/System/Library/PrivateFrameworks/AutomationMode.framework/AutomationMode", RTLD_LAZY);
        gLoaded = (handle != NULL) || (NSClassFromString(@"XAMObserver") != Nil);
    });
    if (!gLoaded) {
        return nil;
    }
    @try {
        Class observerCls = NSClassFromString(@"XAMObserver");
        if (observerCls && [observerCls respondsToSelector:@selector(sharedInstance)]) {
            return [observerCls sharedInstance];
        }
    } @catch (__unused NSException *ex) {}
    return nil;
}

@implementation T3InProcessAutomation

+ (void)initialize {
    if (self == [T3InProcessAutomation class]) {
        gStateLock = [[NSLock alloc] init];
        gSessionQueue = dispatch_queue_create("dev.t3bridge.xct.session", DISPATCH_QUEUE_SERIAL);
        gPendingSessionCompletions = [NSMutableArray array];
        gAutoModeCoordQueue = dispatch_queue_create("dev.t3bridge.xct.automode.coord", DISPATCH_QUEUE_SERIAL);
        gAutoModeWorkQueue = dispatch_queue_create("dev.t3bridge.xct.automode.work", DISPATCH_QUEUE_SERIAL);
        gPendingAutoModeCompletions = [NSMutableArray array];
    }
}

+ (BOOL)loadFrameworksIfNeeded {
    [gStateLock lock];
    if (gFrameworksLoaded) {
        [gStateLock unlock];
        return YES;
    }

    NSString *fwRoot = NSBundle.mainBundle.privateFrameworksPath ?: @"";
    int flags = RTLD_LAZY | RTLD_GLOBAL;

    BOOL (^loadFirst)(NSArray<NSString *> *) = ^BOOL(NSArray<NSString *> *paths) {
        for (NSString *p in paths) {
            if (p.length == 0) continue;
            if (dlopen(p.UTF8String, flags) != NULL) return YES;
        }
        return NO;
    };

    // Load /System/Developer versions first to avoid duplicate ObjC classes.
    BOOL sup = loadFirst(@[
        @"/System/Developer/Library/PrivateFrameworks/XCTAutomationSupport.framework/XCTAutomationSupport",
        [fwRoot stringByAppendingPathComponent:@"XCTAutomationSupport.framework/XCTAutomationSupport"]
    ]);
    BOOL xctSup = loadFirst(@[
        @"/System/Developer/Library/PrivateFrameworks/XCTestSupport.framework/XCTestSupport",
        [fwRoot stringByAppendingPathComponent:@"XCTestSupport.framework/XCTestSupport"]
    ]);
    BOOL interop = loadFirst(@[[fwRoot stringByAppendingPathComponent:@"lib_TestingInterop.dylib"]]);
    BOOL testing = loadFirst(@[
        [fwRoot stringByAppendingPathComponent:@"Testing.framework/Testing"],
        @"/System/Developer/Library/Frameworks/Testing.framework/Testing"
    ]);
    BOOL core = loadFirst(@[
        [fwRoot stringByAppendingPathComponent:@"XCTestCore.framework/XCTestCore"],
        @"/System/Developer/Library/PrivateFrameworks/XCTestCore.framework/XCTestCore"
    ]);
    BOOL ui = loadFirst(@[
        [fwRoot stringByAppendingPathComponent:@"XCUIAutomation.framework/XCUIAutomation"],
        @"/System/Developer/Library/Frameworks/XCUIAutomation.framework/XCUIAutomation"
    ]);

    gFrameworksLoaded = (core && sup);
    gLastDetail = [NSString stringWithFormat:@"interop=%@ xctSup=%@ sup=%@ test=%@ core=%@ ui=%@",
                   interop ? @"OK" : @"FAIL",
                   xctSup ? @"OK" : @"FAIL",
                   sup ? @"OK" : @"FAIL",
                   testing ? @"OK" : @"FAIL",
                   core ? @"OK" : @"FAIL",
                   ui ? @"OK" : @"FAIL"];
    BOOL ok = gFrameworksLoaded;
    [gStateLock unlock];
    return ok;
}

+ (BOOL)isSessionOpen {
    [gStateLock lock];
    BOOL open = (gRetainedSession != nil && gRetainedProxy != nil);
    [gStateLock unlock];
    return open;
}

+ (BOOL)isSessionInvalidated {
    __block BOOL invalidated = NO;
    dispatch_sync(gSessionQueue, ^{
        invalidated = (gSessionState == T3SessionStateInvalidated);
    });
    return invalidated;
}

+ (BOOL)isAuthorized {
    [gStateLock lock];
    BOOL ok = (gRetainedSession != nil && gRetainedProxy != nil && gAuthProbed && gIsAuthorized);
    [gStateLock unlock];
    return ok;
}

+ (BOOL)hasProbedAuthorization {
    [gStateLock lock];
    BOOL probed = gAuthProbed;
    [gStateLock unlock];
    return probed;
}

+ (NSString *)lastAuthError {
    [gStateLock lock];
    NSString *err = gLastAuthError ?: @"";
    [gStateLock unlock];
    return err;
}

+ (NSString *)lastAuthErrorDomain {
    [gStateLock lock];
    NSString *domain = gLastAuthErrorDomain ?: @"";
    [gStateLock unlock];
    return domain;
}

+ (NSInteger)lastAuthErrorCode {
    [gStateLock lock];
    NSInteger code = gLastAuthErrorCode;
    [gStateLock unlock];
    return code;
}

+ (NSNumber * _Nullable)automationModeEnabled {
    id obs = T3SharedXAMObserver();
    if (!obs) return nil;
    @try {
        if ([obs respondsToSelector:@selector(isAutomationModeEnabled)]) {
            return @([obs isAutomationModeEnabled]);
        }
    } @catch (__unused NSException *ex) {}
    return nil;
}

+ (NSNumber * _Nullable)automationModeRequiresAuthentication {
    id obs = T3SharedXAMObserver();
    if (!obs) return nil;
    @try {
        if ([obs respondsToSelector:@selector(automationModeRequiresAuthentication)]) {
            return @([obs automationModeRequiresAuthentication]);
        }
    } @catch (__unused NSException *ex) {}
    return nil;
}

+ (int)currentPID {
    return (int)getpid();
}

+ (void)resetAuthorizationState {
    [gStateLock lock];
    gAuthProbed = NO;
    gIsAuthorized = NO;
    gLastAuthError = @"";
    gLastAuthErrorDomain = @"";
    gLastAuthErrorCode = 0;
    [gStateLock unlock];
}

+ (NSString *)sessionIdentifier {
    [gStateLock lock];
    NSString *sid = gSessionUUID ?: @"";
    [gStateLock unlock];
    return sid;
}

+ (NSError * _Nullable)performEnableAutomationModeOnWorkQueue {
    [self loadFrameworksIfNeeded];
    Class devCls = NSClassFromString(@"XCUIDevice");
    if (!devCls || ![devCls respondsToSelector:@selector(sharedDevice)]) {
        NSError *err = T3MakeError(-70, @"XCUIDevice unavailable");
        T3RecordAuthFailure(err);
        return err;
    }
    @try {
        id device = [devCls sharedDevice];
        id modeIface = [device respondsToSelector:@selector(automationModeInterface)] ? [device automationModeInterface] : nil;
        if (!modeIface || ![modeIface respondsToSelector:@selector(enableAutomationModeWithError:)]) {
            NSError *err = T3MakeError(-71, @"automationModeInterface unavailable");
            T3RecordAuthFailure(err);
            return err;
        }
        NSError *autoErr = nil;
        BOOL ok = [modeIface enableAutomationModeWithError:&autoErr];
        NSNumber *xamEnabled = [self automationModeEnabled];
        NSNumber *xamReqAuth = [self automationModeRequiresAuthentication];
        NSMutableString *xamInfo = [NSMutableString string];
        if (xamEnabled != nil) {
            [xamInfo appendFormat:@" xamEnabled=%@", xamEnabled.boolValue ? @"Y" : @"N"];
        }
        if (xamReqAuth != nil) {
            [xamInfo appendFormat:@" xamReqAuth=%@", xamReqAuth.boolValue ? @"Y" : @"N"];
        }

        if (ok) {
            [gStateLock lock];
            gLastAuthError = @"";
            gLastAuthErrorDomain = @"";
            gLastAuthErrorCode = 0;
            T3AppendDetailLocked([NSString stringWithFormat:@"autoMode=OK%@", xamInfo]);
            [gStateLock unlock];
            return nil;
        }

        NSError *finalErr = autoErr ?: T3MakeError(-73, @"enableAutomationModeWithError returned NO");
        T3RecordAuthFailure(finalErr);
        [gStateLock lock];
        T3AppendDetailLocked([NSString stringWithFormat:@"autoMode=ERR(%@:%ld)%@",
                              finalErr.domain ?: @"?",
                              (long)finalErr.code,
                              xamInfo]);
        [gStateLock unlock];
        return finalErr;
    } @catch (NSException *ex) {
        NSError *err = T3MakeError(-72, [NSString stringWithFormat:@"NSException %@: %@", ex.name, ex.reason ?: @""]);
        T3RecordAuthFailure(err);
        return err;
    }
}

+ (void)enableAutomationModeWithCompletion:(T3AutoVoidCompletion)completion {
    T3AutoVoidCompletion cb = [completion copy];
    dispatch_async(gAutoModeCoordQueue, ^{
        if (gAutoModeInFlight) {
            [gPendingAutoModeCompletions addObject:cb];
            return;
        }
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (gAutoModeCooldownUntil > now && gAutoModeCooldownError != nil) {
            NSError *cooldownErr = gAutoModeCooldownError;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                cb(cooldownErr);
            });
            return;
        }

        gAutoModeInFlight = YES;
        [gPendingAutoModeCompletions addObject:cb];

        dispatch_async(gAutoModeWorkQueue, ^{
            NSError *resultErr = [self performEnableAutomationModeOnWorkQueue];
            dispatch_async(gAutoModeCoordQueue, ^{
                gAutoModeInFlight = NO;
                if (resultErr == nil) {
                    gAutoModeCooldownUntil = 0;
                    gAutoModeCooldownError = nil;
                } else if (T3ShouldCooldownAutoModeError(resultErr)) {
                    gAutoModeCooldownUntil = CFAbsoluteTimeGetCurrent() + kAutoModeErrorCooldownSec;
                    gAutoModeCooldownError = resultErr;
                }
                NSArray<T3AutoVoidCompletion> *waiters = [gPendingAutoModeCompletions copy];
                [gPendingAutoModeCompletions removeAllObjects];
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    for (T3AutoVoidCompletion waiter in waiters) {
                        waiter(resultErr);
                    }
                });
            });
        });
    });
}

+ (BOOL)enableAutomationMode:(NSError * _Nullable * _Nullable)error {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSError *capturedErr = nil;
    [self enableAutomationModeWithCompletion:^(NSError * _Nullable err) {
        capturedErr = err;
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (error) {
        *error = capturedErr;
    }
    return capturedErr == nil;
}

+ (NSString *)lastStatusDetail {
    [gStateLock lock];
    NSString *detail = gLastDetail ?: @"";
    [gStateLock unlock];
    return detail;
}

+ (void)ensureSessionWithTimeout:(NSTimeInterval)timeout completion:(T3AutoVoidCompletion)completion {
    if ([self isSessionOpen]) {
        completion(nil);
        return;
    }
    if (![self loadFrameworksIfNeeded]) {
        completion(T3MakeError(-1, [NSString stringWithFormat:@"Frameworks failed: %@", [self lastStatusDetail]]));
        return;
    }

    T3AutoVoidCompletion userCompletion = [completion copy];
    NSTimeInterval clampedTimeout = MAX(1.0, timeout);

    dispatch_async(gSessionQueue, ^{
        if (gSessionState == T3SessionStateOpen && [self currentProxy] != nil) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                userCompletion(nil);
            });
            return;
        }
        if (gSessionState == T3SessionStateInvalidated) {
            NSError *termErr = gSessionTerminalError ?: T3MakeError(-5, @"XCTRunnerDaemonSession invalidated");
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                userCompletion(termErr);
            });
            return;
        }

        // Per-caller one-shot completion guarded strictly on gSessionQueue so timeout and drain never race.
        __block BOOL callerCompleted = NO;
        T3AutoVoidCompletion wrapped = ^(NSError * _Nullable err) {
            if (callerCompleted) return;
            callerCompleted = YES;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                userCompletion(err);
            });
        };
        [gPendingSessionCompletions addObject:[wrapped copy]];

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(clampedTimeout * NSEC_PER_SEC)),
                       gSessionQueue, ^{
            wrapped(T3MakeError(-4, @"testmanagerd session timeout"));
        });

        if (gSessionState == T3SessionStateInitiating) {
            // Coalesce onto the single in-flight initiation.
            return;
        }

        // Belt-and-suspenders guard: NEVER invoke initiateSharedSessionWithCompletion: twice in process lifetime.
        if (gDidEverInitiateSharedSession) {
            NSError *err = gSessionTerminalError ?: T3MakeError(-5, @"XCTRunnerDaemonSession cannot be re-initiated in-process");
            NSArray<T3AutoVoidCompletion> *waiters = [gPendingSessionCompletions copy];
            [gPendingSessionCompletions removeAllObjects];
            for (T3AutoVoidCompletion w in waiters) { w(err); }
            return;
        }

        // Bind XCTestSessionIdentifier before XCTRunnerDaemonSession connects so testmanagerd
        // can associate our own PID with the DTX test session UUID.
        const char *existingEnv = getenv("XCTestSessionIdentifier");
        if (existingEnv == NULL || existingEnv[0] == '\0') {
            NSString *sid = [NSUUID UUID].UUIDString;
            setenv("XCTestSessionIdentifier", sid.UTF8String, 1);
            [gStateLock lock];
            gSessionUUID = sid;
            [gStateLock unlock];
        } else {
            [gStateLock lock];
            gSessionUUID = [NSString stringWithUTF8String:existingEnv] ?: @"";
            [gStateLock unlock];
        }

        Class sessionCls = NSClassFromString(@"XCTRunnerDaemonSession");
        if (!sessionCls || ![sessionCls respondsToSelector:@selector(initiateSharedSessionWithCompletion:)]) {
            NSError *err = T3MakeError(-2, @"XCTRunnerDaemonSession unavailable");
            NSArray<T3AutoVoidCompletion> *waiters = [gPendingSessionCompletions copy];
            [gPendingSessionCompletions removeAllObjects];
            for (T3AutoVoidCompletion w in waiters) { w(err); }
            return;
        }

        gSessionState = T3SessionStateInitiating;
        gDidEverInitiateSharedSession = YES;

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [sessionCls initiateSharedSessionWithCompletion:^(id _Nullable session, NSError * _Nullable error) {
                dispatch_async(gSessionQueue, ^{
                    if (session != nil) {
                        id proxy = [session respondsToSelector:@selector(daemonProxy)] ? [session daemonProxy] : nil;
                        if ([session respondsToSelector:@selector(registerInvalidationHandler:)]) {
                            [session registerInvalidationHandler:^{
                                dispatch_async(gSessionQueue, ^{
                                    NSError *invErr = T3MakeError(-5, @"XCTRunnerDaemonSession invalidated by testmanagerd");
                                    gSessionState = T3SessionStateInvalidated;
                                    gSessionTerminalError = invErr;
                                    [gStateLock lock];
                                    gRetainedProxy = nil;
                                    gAuthProbed = YES;
                                    gIsAuthorized = NO;
                                    gLastAuthError = T3FormatNSError(invErr);
                                    gLastAuthErrorDomain = invErr.domain;
                                    gLastAuthErrorCode = invErr.code;
                                    T3AppendDetailLocked(@"SESSION=INVALIDATED");
                                    [gStateLock unlock];
                                });
                            }];
                        }

                        [gStateLock lock];
                        gRetainedSession = session;
                        gRetainedProxy = proxy;
                        gLastDetail = [NSString stringWithFormat:@"SESSION=OPEN proxy=%@ uuid=%@",
                                       proxy ? @"Y" : @"N", gSessionUUID ?: @""];
                        [gStateLock unlock];

                        if (proxy != nil) {
                            gSessionState = T3SessionStateOpen;
                            gSessionTerminalError = nil;

                            // Warm Accessibility asynchronously; NEVER block session open on enableAutomationMode:.
                            if ([proxy respondsToSelector:@selector(_XCT_loadAccessibilityWithTimeout:reply:)]) {
                                [proxy _XCT_loadAccessibilityWithTimeout:5.0 reply:^(BOOL loaded, NSError * _Nullable axErr) {
                                    if ([proxy respondsToSelector:@selector(_XCT_setAXTimeout:reply:)]) {
                                        [proxy _XCT_setAXTimeout:5.0 reply:^(NSError * _Nullable timeoutErr) {
                                            (void)timeoutErr;
                                        }];
                                    }
                                    (void)loaded; (void)axErr;
                                }];
                            }

                            NSArray<T3AutoVoidCompletion> *waiters = [gPendingSessionCompletions copy];
                            [gPendingSessionCompletions removeAllObjects];
                            for (T3AutoVoidCompletion w in waiters) { w(nil); }
                            return;
                        }

                        NSError *proxyErr = T3MakeError(-3, @"daemonProxy missing");
                        gSessionState = T3SessionStateInvalidated;
                        gSessionTerminalError = proxyErr;
                        NSArray<T3AutoVoidCompletion> *waiters = [gPendingSessionCompletions copy];
                        [gPendingSessionCompletions removeAllObjects];
                        for (T3AutoVoidCompletion w in waiters) { w(proxyErr); }
                        return;
                    }

                    NSError *finalErr = error ?: T3MakeError(-3, @"daemonProxy missing");
                    [gStateLock lock];
                    gLastDetail = [NSString stringWithFormat:@"SESSION=DENIED %@", T3FormatNSError(finalErr)];
                    [gStateLock unlock];
                    gSessionState = T3SessionStateInvalidated;
                    gSessionTerminalError = finalErr;
                    NSArray<T3AutoVoidCompletion> *waiters = [gPendingSessionCompletions copy];
                    [gPendingSessionCompletions removeAllObjects];
                    for (T3AutoVoidCompletion w in waiters) { w(finalErr); }
                });
            }];
        });
    });
}

+ (void)probeAuthorizationWithTimeout:(NSTimeInterval)timeout completion:(T3AutoVoidCompletion)completion {
    [self ensureSessionWithTimeout:timeout completion:^(NSError * _Nullable sessionErr) {
        if (sessionErr) {
            T3RecordAuthFailure(sessionErr);
            completion(sessionErr);
            return;
        }
        __block BOOL finished = NO;
        NSLock *onceLock = [[NSLock alloc] init];
        // Read-only probe: never auto-trigger Face ID during a short probe window.
        [self captureScreenshotPNG:CGRectNull allowAuthRetry:NO completion:^(NSData * _Nullable data, NSError * _Nullable shotErr) {
            [onceLock lock];
            BOOL shouldCall = !finished;
            finished = YES;
            [onceLock unlock];
            if (!shouldCall) return;
            if (shotErr) {
                T3RecordAuthFailure(shotErr);
                completion(shotErr);
            } else if (data.length > 0) {
                T3RecordAuthorizedOK();
                completion(nil);
            } else {
                NSError *emptyErr = T3MakeError(-12, @"Authorization probe returned empty screenshot");
                T3RecordAuthFailure(emptyErr);
                completion(emptyErr);
            }
        }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(1.0, timeout) * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [onceLock lock];
            BOOL shouldCall = !finished;
            finished = YES;
            [onceLock unlock];
            if (shouldCall) {
                NSError *timeoutErr = T3MakeError(-16, @"Authorization probe timeout");
                T3RecordAuthFailure(timeoutErr);
                completion(timeoutErr);
            }
        });
    }];
}

+ (id _Nullable)currentProxy {
    [gStateLock lock];
    id proxy = gRetainedProxy;
    [gStateLock unlock];
    return proxy;
}

+ (void)captureScreenshotPNG:(CGRect)rect completion:(T3AutoDataCompletion)completion {
    [self captureScreenshotPNG:rect allowAuthRetry:YES completion:completion];
}

+ (void)captureScreenshotPNG:(CGRect)rect
              allowAuthRetry:(BOOL)allowAuthRetry
                  completion:(T3AutoDataCompletion)completion {
    id proxy = [self currentProxy];
    if (!proxy) {
        completion(nil, T3MakeError(-10, @"No daemonProxy"));
        return;
    }

    // Prefer XCTScreenshotRequest -> _XCT_requestScreenshot:withReply: (returns XCTImage*)
    long long screenID = 1;
    Class uiScreenCls = NSClassFromString(@"XCUIScreen");
    if (uiScreenCls && [uiScreenCls respondsToSelector:@selector(mainScreen)]) {
        @try {
            id screen = [uiScreenCls mainScreen];
            if (screen && [screen respondsToSelector:@selector(displayID)]) {
                long long did = [screen displayID];
                if (did > 0) screenID = did;
            }
        } @catch (__unused NSException *ex) {}
    }
    CGRect targetRect = (CGRectIsEmpty(rect) || CGRectIsNull(rect)) ? CGRectNull : rect;

    void (^handleResult)(NSData * _Nullable, NSError * _Nullable, NSInteger, NSString *) =
        ^(NSData * _Nullable data, NSError * _Nullable error, NSInteger emptyCode, NSString *emptyMsg) {
            if (error && allowAuthRetry && T3IsNotAuthorizedError(error)) {
                T3RetryAfterEnableAutomationMode(error, ^{
                    [self captureScreenshotPNG:rect allowAuthRetry:NO completion:completion];
                }, ^(NSError *combinedError) {
                    completion(nil, combinedError);
                });
                return;
            }
            if (error) {
                T3RecordDaemonError(error);
                completion(nil, error);
                return;
            }
            if (data.length > 0) {
                T3RecordAuthorizedOK();
                completion(data, nil);
            } else {
                completion(nil, T3MakeError(emptyCode, emptyMsg));
            }
        };

    Class reqCls = NSClassFromString(@"XCTScreenshotRequest");
    Class encCls = NSClassFromString(@"XCTImageEncoding");
    if (reqCls && encCls && [proxy respondsToSelector:@selector(_XCT_requestScreenshot:withReply:)]) {
        id encoding = [[encCls alloc] initWithUniformTypeIdentifier:@"public.png" compressionQuality:1.0];
        id request = [[reqCls alloc] initWithScreenID:(NSInteger)screenID rect:targetRect encoding:encoding];
        [proxy _XCT_requestScreenshot:request withReply:^(id _Nullable image, NSError * _Nullable error) {
            if (error || !image) {
                handleResult(nil, error ?: T3MakeError(-11, @"Empty screenshot image"), -11, @"Empty screenshot image");
                return;
            }
            NSData *data = nil;
            if ([image isKindOfClass:NSData.class]) {
                data = (NSData *)image;
            } else if ([image respondsToSelector:@selector(data)]) {
                data = [image data];
            }
            handleResult(data, nil, -12, @"Screenshot data empty");
        }];
        return;
    }

    if ([proxy respondsToSelector:@selector(_XCT_requestScreenshotOfScreenWithID:withRect:uti:compressionQuality:withReply:)]) {
        [proxy _XCT_requestScreenshotOfScreenWithID:1
                                           withRect:rect
                                                uti:@"public.png"
                                 compressionQuality:1.0
                                          withReply:^(NSData * _Nullable data, NSError * _Nullable error) {
            handleResult(data, error, -13, @"Screenshot data empty");
        }];
        return;
    }

    if ([proxy respondsToSelector:@selector(_XCT_requestScreenshotWithReply:)]) {
        [proxy _XCT_requestScreenshotWithReply:^(NSData * _Nullable data, NSError * _Nullable error) {
            handleResult(data, error, -14, @"Screenshot data empty");
        }];
        return;
    }

    completion(nil, T3MakeError(-15, @"No screenshot selector on daemonProxy"));
}

+ (void)synthesizeTapAtPoint:(CGPoint)point
                    duration:(NSTimeInterval)duration
                  completion:(T3AutoVoidCompletion)completion {
    [self synthesizeTapAtPoint:point duration:duration allowAuthRetry:YES completion:completion];
}

+ (void)synthesizeTapAtPoint:(CGPoint)point
                    duration:(NSTimeInterval)duration
              allowAuthRetry:(BOOL)allowAuthRetry
                  completion:(T3AutoVoidCompletion)completion {
    id proxy = [self currentProxy];
    Class pathCls = NSClassFromString(@"XCPointerEventPath");
    Class recCls = NSClassFromString(@"XCSynthesizedEventRecord");
    if (!proxy || !pathCls || !recCls) {
        completion(T3MakeError(-20, @"Touch synthesis classes unavailable"));
        return;
    }

    NSTimeInterval hold = MAX(0.02, MIN(duration, 10.0));
    id path = [[pathCls alloc] initForTouchAtPoint:point offset:0.0];
    [path liftUpAtOffset:hold];

    id record = [[recCls alloc] initWithName:@"t3bridge-tap"
                        interfaceOrientation:T3CurrentInterfaceOrientation()];
    [record addPointerEventPath:path];

    void (^finish)(NSError * _Nullable) = ^(NSError * _Nullable err) {
        if (err && allowAuthRetry && T3IsNotAuthorizedError(err)) {
            T3RetryAfterEnableAutomationMode(err, ^{
                [self synthesizeTapAtPoint:point duration:duration allowAuthRetry:NO completion:completion];
            }, ^(NSError *combinedError) {
                completion(combinedError);
            });
            return;
        }
        if (err) { T3RecordDaemonError(err); } else { T3RecordAuthorizedOK(); }
        completion(err);
    };

    // Prefer direct in-process synthesizeWithError: (zero 5s quiescence stall).
    if ([record respondsToSelector:@selector(synthesizeWithError:)]) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            NSError *err = nil;
            BOOL ok = [record synthesizeWithError:&err];
            finish(ok ? nil : (err ?: T3MakeError(-22, @"synthesizeWithError returned NO")));
        });
        return;
    }

    [proxy _XCT_synthesizeEvent:record completion:^(NSError * _Nullable error) {
        finish(error);
    }];
}

+ (void)synthesizeSwipeFrom:(CGPoint)fromPoint
                         to:(CGPoint)toPoint
                   duration:(NSTimeInterval)duration
                 completion:(T3AutoVoidCompletion)completion {
    [self synthesizeSwipeFrom:fromPoint to:toPoint duration:duration allowAuthRetry:YES completion:completion];
}

+ (void)synthesizeSwipeFrom:(CGPoint)fromPoint
                         to:(CGPoint)toPoint
                   duration:(NSTimeInterval)duration
             allowAuthRetry:(BOOL)allowAuthRetry
                 completion:(T3AutoVoidCompletion)completion {
    id proxy = [self currentProxy];
    Class pathCls = NSClassFromString(@"XCPointerEventPath");
    Class recCls = NSClassFromString(@"XCSynthesizedEventRecord");
    if (!proxy || !pathCls || !recCls) {
        completion(T3MakeError(-21, @"Swipe synthesis classes unavailable"));
        return;
    }

    NSTimeInterval dur = MAX(0.08, MIN(duration, 10.0));
    id path = [[pathCls alloc] initForTouchAtPoint:fromPoint offset:0.0];
    [path moveToPoint:toPoint atOffset:dur];
    [path liftUpAtOffset:dur + 0.02];

    id record = [[recCls alloc] initWithName:@"t3bridge-swipe"
                        interfaceOrientation:T3CurrentInterfaceOrientation()];
    [record addPointerEventPath:path];

    void (^finish)(NSError * _Nullable) = ^(NSError * _Nullable err) {
        if (err && allowAuthRetry && T3IsNotAuthorizedError(err)) {
            T3RetryAfterEnableAutomationMode(err, ^{
                [self synthesizeSwipeFrom:fromPoint to:toPoint duration:duration allowAuthRetry:NO completion:completion];
            }, ^(NSError *combinedError) {
                completion(combinedError);
            });
            return;
        }
        if (err) { T3RecordDaemonError(err); } else { T3RecordAuthorizedOK(); }
        completion(err);
    };

    if ([record respondsToSelector:@selector(synthesizeWithError:)]) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            NSError *err = nil;
            BOOL ok = [record synthesizeWithError:&err];
            finish(ok ? nil : (err ?: T3MakeError(-23, @"synthesizeWithError returned NO")));
        });
        return;
    }

    [proxy _XCT_synthesizeEvent:record completion:^(NSError * _Nullable error) {
        finish(error);
    }];
}

+ (void)performDeviceButtonPage:(NSUInteger)page
                          usage:(NSUInteger)usage
                       duration:(NSTimeInterval)duration
                     completion:(T3AutoVoidCompletion)completion {
    [self performDeviceButtonPage:page usage:usage duration:duration allowAuthRetry:YES completion:completion];
}

+ (void)performDeviceButtonPage:(NSUInteger)page
                          usage:(NSUInteger)usage
                       duration:(NSTimeInterval)duration
                 allowAuthRetry:(BOOL)allowAuthRetry
                     completion:(T3AutoVoidCompletion)completion {
    id proxy = [self currentProxy];
    Class evtCls = NSClassFromString(@"XCDeviceEvent");
    if (!proxy || !evtCls) {
        completion(T3MakeError(-30, @"XCDeviceEvent unavailable"));
        return;
    }

    id event = [evtCls deviceEventWithPage:page usage:usage duration:MAX(0.02, duration)];
    [proxy _XCT_performDeviceEvent:event completion:^(NSError * _Nullable error) {
        if (error && allowAuthRetry && T3IsNotAuthorizedError(error)) {
            T3RetryAfterEnableAutomationMode(error, ^{
                [self performDeviceButtonPage:page usage:usage duration:duration allowAuthRetry:NO completion:completion];
            }, ^(NSError *combinedError) {
                completion(combinedError);
            });
            return;
        }
        if (error) { T3RecordDaemonError(error); } else { T3RecordAuthorizedOK(); }
        completion(error);
    }];
}

+ (void)sendText:(NSString *)text
maximumFrequency:(NSUInteger)frequency
      completion:(T3AutoVoidCompletion)completion {
    [self sendText:text maximumFrequency:frequency allowAuthRetry:YES completion:completion];
}

+ (void)sendText:(NSString *)text
maximumFrequency:(NSUInteger)frequency
  allowAuthRetry:(BOOL)allowAuthRetry
      completion:(T3AutoVoidCompletion)completion {
    id proxy = [self currentProxy];
    if (!proxy || ![proxy respondsToSelector:@selector(_XCT_sendString:maximumFrequency:completion:)]) {
        completion(T3MakeError(-40, @"_XCT_sendString unavailable"));
        return;
    }
    [proxy _XCT_sendString:text maximumFrequency:MAX(1, frequency) completion:^(NSError * _Nullable error) {
        if (error && allowAuthRetry && T3IsNotAuthorizedError(error)) {
            T3RetryAfterEnableAutomationMode(error, ^{
                [self sendText:text maximumFrequency:frequency allowAuthRetry:NO completion:completion];
            }, ^(NSError *combinedError) {
                completion(combinedError);
            });
            return;
        }
        if (error) { T3RecordDaemonError(error); } else { T3RecordAuthorizedOK(); }
        completion(error);
    }];
}

+ (void)launchAppWithBundleID:(NSString *)bundleID completion:(T3AutoVoidCompletion)completion {
    [self launchAppWithBundleID:bundleID allowAuthRetry:YES completion:completion];
}

+ (void)launchAppWithBundleID:(NSString *)bundleID
               allowAuthRetry:(BOOL)allowAuthRetry
                   completion:(T3AutoVoidCompletion)completion {
    [gStateLock lock];
    id session = gRetainedSession;
    id proxy = gRetainedProxy;
    [gStateLock unlock];

    void (^finish)(NSError * _Nullable) = ^(NSError * _Nullable err) {
        if (err && allowAuthRetry && T3IsNotAuthorizedError(err)) {
            T3RetryAfterEnableAutomationMode(err, ^{
                [self launchAppWithBundleID:bundleID allowAuthRetry:NO completion:completion];
            }, ^(NSError *combinedError) {
                completion(combinedError);
            });
            return;
        }
        if (err) { T3RecordDaemonError(err); } else { T3RecordAuthorizedOK(); }
        completion(err);
    };

    if (session && [session respondsToSelector:@selector(launchApplicationWithPath:bundleID:arguments:environment:completion:)]) {
        [session launchApplicationWithPath:nil
                                  bundleID:bundleID
                                 arguments:@[]
                               environment:@{}
                                completion:^(BOOL ok, NSError * _Nullable error) {
            finish(ok ? nil : (error ?: T3MakeError(-51, @"launchApplicationWithPath returned NO")));
        }];
        return;
    }

    if (!proxy || ![proxy respondsToSelector:@selector(_XCT_launchApplicationWithBundleID:arguments:environment:completion:)]) {
        completion(T3MakeError(-50, @"_XCT_launchApplicationWithBundleID unavailable"));
        return;
    }
    [proxy _XCT_launchApplicationWithBundleID:bundleID
                                    arguments:@[]
                                  environment:@{}
                                   completion:^(NSError * _Nullable error) {
        finish(error);
    }];
}

+ (void)activateAppWithBundleID:(NSString *)bundleID completion:(T3AutoVoidCompletion)completion {
    [self launchAppWithBundleID:bundleID completion:completion];
}

static NSString *T3ElementTypeName(NSUInteger rawType) {
    switch (rawType) {
        case 0: return @"XCUIElementTypeAny";
        case 1: return @"XCUIElementTypeOther";
        case 2: return @"XCUIElementTypeApplication";
        case 3: return @"XCUIElementTypeGroup";
        case 4: return @"XCUIElementTypeWindow";
        case 5: return @"XCUIElementTypeSheet";
        case 7: return @"XCUIElementTypeAlert";
        case 9: return @"XCUIElementTypeButton";
        case 19: return @"XCUIElementTypeKeyboard";
        case 20: return @"XCUIElementTypeKey";
        case 21: return @"XCUIElementTypeNavigationBar";
        case 22: return @"XCUIElementTypeTabBar";
        case 25: return @"XCUIElementTypeToolbar";
        case 29: return @"XCUIElementTypeIcon";
        case 32: return @"XCUIElementTypeCollectionView";
        case 33: return @"XCUIElementTypeSlider";
        case 38: return @"XCUIElementTypeSegmentedControl";
        case 40: return @"XCUIElementTypeSwitch";
        case 41: return @"XCUIElementTypeLink";
        case 43: return @"XCUIElementTypeImage";
        case 44: return @"XCUIElementTypeTextField";
        case 45: return @"XCUIElementTypeSecureTextField";
        case 46: return @"XCUIElementTypeScrollView";
        case 48: return @"XCUIElementTypeStaticText";
        case 49: return @"XCUIElementTypeTextField";
        case 50: return @"XCUIElementTypeSecureTextField";
        case 52: return @"XCUIElementTypeTextView";
        case 57: return @"XCUIElementTypeSearchField";
        case 63: return @"XCUIElementTypeTable";
        case 64: return @"XCUIElementTypeCell";
        case 75: return @"XCUIElementTypeActivityIndicator";
        case 78: return @"XCUIElementTypeStatusBar";
        default: return [NSString stringWithFormat:@"XCUIElementType_%lu", (unsigned long)rawType];
    }
}

static NSArray<NSString *> *T3SnapshotAttributes(void) {
    return @[
        @"XC_kAXXCAttributeLabel",
        @"XC_kAXXCAttributeValue",
        @"XC_kAXXCAttributeIdentifier",
        @"XC_kAXXCAttributeFrame",
        @"XC_kAXXCAttributeElementType",
        @"XC_kAXXCAttributeTraits",
        @"XC_kAXXCAttributePlaceholderValue",
        @"XC_kAXXCAttributeVisibleFrame",
        @"XC_kAXXCAttributeChildren",
        @"XC_kAXXCAttributeChildrenCount"
    ];
}

static id _Nullable T3SafeKVC(id obj, NSString *key) {
    if (!obj) return nil;
    @try {
        if ([obj isKindOfClass:NSDictionary.class]) {
            return [(NSDictionary *)obj objectForKey:key];
        }
        SEL sel = NSSelectorFromString(key);
        if ([obj respondsToSelector:sel]) {
            return [obj valueForKey:key];
        }
    } @catch (__unused NSException *ex) {}
    return nil;
}

+ (void)serializeSnapshotNode:(id)node into:(NSMutableString *)xml depth:(NSInteger)depth {
    if (!node || depth > 28) return;
    NSString *indent = [@"" stringByPaddingToLength:(NSUInteger)(depth * 2) withString:@" " startingAtIndex:0];

    NSString *label = T3SafeKVC(node, @"label") ?: T3SafeKVC(node, @"XC_kAXXCAttributeLabel") ?: @"";
    NSString *title = T3SafeKVC(node, @"title") ?: @"";
    if ([label description].length == 0 && [title description].length > 0) {
        label = title;
    }
    NSString *identifier = T3SafeKVC(node, @"identifier") ?: T3SafeKVC(node, @"XC_kAXXCAttributeIdentifier") ?: @"";
    id rawValue = T3SafeKVC(node, @"value") ?: T3SafeKVC(node, @"XC_kAXXCAttributeValue");
    if (!rawValue) {
        rawValue = T3SafeKVC(node, @"placeholderValue") ?: T3SafeKVC(node, @"XC_kAXXCAttributePlaceholderValue");
    }
    NSString *valueStr = rawValue ? [NSString stringWithFormat:@"%@", rawValue] : @"";

    CGRect frame = CGRectZero;
    id frameObj = T3SafeKVC(node, @"frame") ?: T3SafeKVC(node, @"XC_kAXXCAttributeFrame");
    if ([frameObj isKindOfClass:NSValue.class]) {
        frame = [(NSValue *)frameObj CGRectValue];
    } else if ([frameObj isKindOfClass:NSDictionary.class]) {
        CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)frameObj, &frame);
    }

    NSNumber *typeNum = T3SafeKVC(node, @"elementType") ?: T3SafeKVC(node, @"XC_kAXXCAttributeElementType");
    NSNumber *enabledNum = T3SafeKVC(node, @"isEnabled") ?: T3SafeKVC(node, @"enabled") ?: @(YES);
    NSArray *children = T3SafeKVC(node, @"children") ?: T3SafeKVC(node, @"XC_kAXXCAttributeChildren") ?: @[];

    NSString *tag = T3ElementTypeName(typeNum ? typeNum.unsignedIntegerValue : 0);
    [xml appendFormat:@"%@<%@ name=\"%@\" label=\"%@\" value=\"%@\" x=\"%.0f\" y=\"%.0f\" width=\"%.0f\" height=\"%.0f\" enabled=\"%@\" visible=\"%@\"",
     indent,
     tag,
     T3XMLEscape([identifier description]),
     T3XMLEscape([label description]),
     T3XMLEscape(valueStr),
     frame.origin.x,
     frame.origin.y,
     frame.size.width,
     frame.size.height,
     enabledNum.boolValue ? @"true" : @"false",
     CGRectIsEmpty(frame) ? @"false" : @"true"];

    if ([children isKindOfClass:NSArray.class] && children.count > 0) {
        [xml appendString:@">\n"];
        for (id child in children) {
            [self serializeSnapshotNode:child into:xml depth:depth + 1];
        }
        [xml appendFormat:@"%@</%@>\n", indent, tag];
    } else {
        [xml appendString:@"/>\n"];
    }
}

+ (void)fetchPageSourceXML:(T3AutoStringCompletion)completion {
    [self fetchPageSourceXMLAllowAuthRetry:YES completion:completion];
}

+ (void)fetchPageSourceXMLAllowAuthRetry:(BOOL)allowAuthRetry
                              completion:(T3AutoStringCompletion)completion {
    NSArray<NSString *> *attrs = T3SnapshotAttributes();

    // Primary: XCAXClient_iOS via [[XCUIDevice sharedDevice] accessibilityInterface]
    Class devCls = NSClassFromString(@"XCUIDevice");
    if (devCls && [devCls respondsToSelector:@selector(sharedDevice)]) {
        @try {
            id device = [devCls sharedDevice];
            id axClient = [device respondsToSelector:@selector(accessibilityInterface)] ? [device accessibilityInterface] : nil;
            if (axClient && [axClient respondsToSelector:@selector(requestSnapshotForElement:attributes:parameters:error:)]) {
                NSArray *apps = [axClient respondsToSelector:@selector(activeForegroundApplications)] ? [axClient activeForegroundApplications] : nil;
                if (apps.count == 0 && [axClient respondsToSelector:@selector(activeApplications)]) {
                    apps = [axClient activeApplications];
                }
                id rootElem = apps.firstObject ?: ([axClient respondsToSelector:@selector(systemApplication)] ? [axClient systemApplication] : nil);
                if (rootElem) {
                    NSDictionary *params = [axClient respondsToSelector:@selector(defaultParameters)] ? ([axClient defaultParameters] ?: @{}) : @{};
                    NSError *axErr = nil;
                    id snapshot = [axClient requestSnapshotForElement:rootElem attributes:attrs parameters:params error:&axErr];
                    if (snapshot) {
                        T3RecordAuthorizedOK();
                        NSMutableString *xml = [NSMutableString stringWithString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"];
                        [self serializeSnapshotNode:snapshot into:xml depth:0];
                        completion(xml, nil);
                        return;
                    }
                    if (T3IsNotAuthorizedError(axErr)) {
                        if (allowAuthRetry) {
                            T3RetryAfterEnableAutomationMode(axErr, ^{
                                [self fetchPageSourceXMLAllowAuthRetry:NO completion:completion];
                            }, ^(NSError *combinedError) {
                                completion(nil, combinedError);
                            });
                            return;
                        }
                        T3RecordDaemonError(axErr);
                        completion(nil, axErr);
                        return;
                    }
                }
            }
        } @catch (__unused NSException *ex) {}
    }

    // Fallback: daemonProxy center-screen element snapshot with full child attributes
    id proxy = [self currentProxy];
    if (!proxy) {
        completion(nil, T3MakeError(-60, @"No daemonProxy"));
        return;
    }
    CGPoint probePoint = T3MainScreenCenter();

    if ([proxy respondsToSelector:@selector(_XCT_requestElementAtPoint:reply:)] &&
        [proxy respondsToSelector:@selector(_XCT_fetchSnapshotForElement:attributes:parameters:reply:)]) {
        [proxy _XCT_requestElementAtPoint:probePoint reply:^(id _Nullable element, NSError * _Nullable err) {
            if (err || !element) {
                if (err && allowAuthRetry && T3IsNotAuthorizedError(err)) {
                    T3RetryAfterEnableAutomationMode(err, ^{
                        [self fetchPageSourceXMLAllowAuthRetry:NO completion:completion];
                    }, ^(NSError *combinedError) {
                        completion(nil, combinedError);
                    });
                    return;
                }
                T3RecordDaemonError(err);
                completion(err ? nil : @"<?xml version=\"1.0\" encoding=\"UTF-8\"?><App/>", err);
                return;
            }
            [proxy _XCT_fetchSnapshotForElement:element attributes:attrs parameters:@{} reply:^(id _Nullable snapshot, NSError * _Nullable snapErr) {
                if (snapErr || !snapshot) {
                    if (T3IsNotAuthorizedError(snapErr)) {
                        if (allowAuthRetry) {
                            T3RetryAfterEnableAutomationMode(snapErr, ^{
                                [self fetchPageSourceXMLAllowAuthRetry:NO completion:completion];
                            }, ^(NSError *combinedError) {
                                completion(nil, combinedError);
                            });
                            return;
                        }
                        T3RecordDaemonError(snapErr);
                        completion(nil, snapErr);
                        return;
                    }
                    NSString *fallback = [NSString stringWithFormat:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?><Element desc=\"%@\"/>",
                                          T3XMLEscape([element description])];
                    completion(fallback, nil);
                    return;
                }
                T3RecordAuthorizedOK();
                NSMutableString *xml = [NSMutableString stringWithString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"];
                [self serializeSnapshotNode:snapshot into:xml depth:0];
                completion(xml, nil);
            }];
        }];
        return;
    }

    completion(@"<?xml version=\"1.0\" encoding=\"UTF-8\"?><App/>", nil);
}

@end
