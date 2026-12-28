#import "T3InProcessAutomation.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <unistd.h>

// Clean-room runtime forward declarations for Xcode's embedded/DDI XCTest classes.
@interface NSObject (T3XCTRuntime)
+ (void)initiateSharedSessionWithCompletion:(void (^)(id _Nullable session, NSError * _Nullable error))completion;
- (id _Nullable)daemonProxy;
- (id _Nullable)remoteInterfaceCapabilities;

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

static id gRetainedSession = nil;
static id gRetainedProxy = nil;
static BOOL gFrameworksLoaded = NO;
static BOOL gAuthProbed = NO;
static BOOL gIsAuthorized = NO;
static NSString *gLastAuthError = @"";
static NSString *gSessionUUID = @"";
static NSString *gLastDetail = @"uninitialized";
static NSLock *gStateLock = nil;

static BOOL T3IsNotAuthorizedError(NSError * _Nullable error) {
    return (error != nil &&
            [error.domain isEqualToString:@"XCTDaemonErrorDomain"] &&
            error.code == 41);
}

static void T3RecordAuthorizedOK(void) {
    [gStateLock lock];
    gAuthProbed = YES;
    gIsAuthorized = YES;
    gLastAuthError = @"";
    [gStateLock unlock];
}

static void T3RecordDaemonError(NSError * _Nullable error) {
    if (!error) return;
    if (T3IsNotAuthorizedError(error)) {
        NSString *desc = [NSString stringWithFormat:@"%@(%ld): %@",
                          error.domain, (long)error.code, error.localizedDescription ?: @"Not authorized"];
        [gStateLock lock];
        gAuthProbed = YES;
        gIsAuthorized = NO;
        gLastAuthError = desc;
        if (![gLastDetail containsString:@"auth=DENIED(41)"]) {
            gLastDetail = [NSString stringWithFormat:@"%@ auth=DENIED(41)", gLastDetail ?: @""];
        }
        [gStateLock unlock];
    }
}

static void T3RecordAutoHealAttempt(void) {
    [gStateLock lock];
    if (![gLastDetail containsString:@"autoHeal41=retry"]) {
        gLastDetail = [NSString stringWithFormat:@"%@ autoHeal41=retry", gLastDetail ?: @""];
    }
    [gStateLock unlock];
}

static void T3RetryAfterEnableAutomationMode(void (^retryBlock)(void)) {
    T3RecordAutoHealAttempt();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        NSError *autoErr = nil;
        [T3InProcessAutomation enableAutomationMode:&autoErr];
        retryBlock();
    });
}

static NSError *T3MakeError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"dev.t3bridge.inprocess"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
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

static NSInteger T3CurrentInterfaceOrientation(void) {
    __block NSInteger orient = 1; // Portrait default
    void (^readBlock)(void) = ^{
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:UIWindowScene.class]) {
                orient = (NSInteger)((UIWindowScene *)scene).interfaceOrientation;
                break;
            }
        }
    };
    if (NSThread.isMainThread) {
        readBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), readBlock);
    }
    return orient > 0 ? orient : 1;
}

@implementation T3InProcessAutomation

+ (void)initialize {
    if (self == [T3InProcessAutomation class]) {
        gStateLock = [[NSLock alloc] init];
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

+ (int)currentPID {
    return (int)getpid();
}

+ (void)resetAuthorizationState {
    [gStateLock lock];
    gAuthProbed = NO;
    gIsAuthorized = NO;
    gLastAuthError = @"";
    [gStateLock unlock];
}

+ (NSString *)sessionIdentifier {
    [gStateLock lock];
    NSString *sid = gSessionUUID ?: @"";
    [gStateLock unlock];
    return sid;
}

+ (BOOL)enableAutomationMode:(NSError * _Nullable * _Nullable)error {
    [self loadFrameworksIfNeeded];
    Class devCls = NSClassFromString(@"XCUIDevice");
    if (!devCls || ![devCls respondsToSelector:@selector(sharedDevice)]) {
        if (error) *error = T3MakeError(-70, @"XCUIDevice unavailable");
        return NO;
    }
    @try {
        id device = [devCls sharedDevice];
        id modeIface = [device respondsToSelector:@selector(automationModeInterface)] ? [device automationModeInterface] : nil;
        if (!modeIface || ![modeIface respondsToSelector:@selector(enableAutomationModeWithError:)]) {
            if (error) *error = T3MakeError(-71, @"automationModeInterface unavailable");
            return NO;
        }
        BOOL ok = [modeIface enableAutomationModeWithError:error];
        NSString *extra = @"";
        SEL enabledSel = NSSelectorFromString(@"isAutomationModeEnabled");
        SEL reqAuthSel = NSSelectorFromString(@"requiresAuthentication");
        if ([modeIface respondsToSelector:enabledSel]) {
            id v = [modeIface valueForKey:@"isAutomationModeEnabled"];
            extra = [extra stringByAppendingFormat:@" enabled=%@", v];
        }
        if ([modeIface respondsToSelector:reqAuthSel]) {
            id v = [modeIface valueForKey:@"requiresAuthentication"];
            extra = [extra stringByAppendingFormat:@" reqAuth=%@", v];
        }
        [gStateLock lock];
        if (ok) {
            gLastDetail = [NSString stringWithFormat:@"%@ autoMode=OK%@", gLastDetail ?: @"", extra];
        } else {
            NSError *e = error ? *error : nil;
            gLastDetail = [NSString stringWithFormat:@"%@ autoMode=ERR(%@:%ld:%@)%@",
                           gLastDetail ?: @"",
                           e.domain ?: @"?",
                           (long)(e ? e.code : -1),
                           e.localizedDescription ?: @"unknown",
                           extra];
        }
        [gStateLock unlock];
        return ok;
    } @catch (NSException *ex) {
        if (error) *error = T3MakeError(-72, [NSString stringWithFormat:@"NSException %@: %@", ex.name, ex.reason ?: @""]);
        return NO;
    }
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
        completion(T3MakeError(-2, @"XCTRunnerDaemonSession unavailable"));
        return;
    }

    __block BOOL finished = NO;
    NSLock *onceLock = [[NSLock alloc] init];

    [sessionCls initiateSharedSessionWithCompletion:^(id _Nullable session, NSError * _Nullable error) {
        if (session) {
            id proxy = [session respondsToSelector:@selector(daemonProxy)] ? [session daemonProxy] : nil;
            [gStateLock lock];
            gRetainedSession = session;
            gRetainedProxy = proxy;
            gLastDetail = [NSString stringWithFormat:@"SESSION=OPEN proxy=%@ uuid=%@", proxy ? @"Y" : @"N", gSessionUUID ?: @""];
            [gStateLock unlock];

            // Warm Accessibility once so AX tree and touch paths are ready immediately.
            if (proxy && [proxy respondsToSelector:@selector(_XCT_loadAccessibilityWithTimeout:reply:)]) {
                [proxy _XCT_loadAccessibilityWithTimeout:5.0 reply:^(BOOL loaded, NSError * _Nullable axErr) {
                    if (proxy && [proxy respondsToSelector:@selector(_XCT_setAXTimeout:reply:)]) {
                        [proxy _XCT_setAXTimeout:5.0 reply:^(NSError * _Nullable timeoutErr) {
                            (void)timeoutErr;
                        }];
                    }
                    (void)loaded; (void)axErr;
                }];
            }

            // Try official XCUIDevice.automationModeInterface.enableAutomationModeWithError:
            // Note: on iOS 17/18, enableAutomationModeWithError: only toggles global UI Automation
            // mode — it does NOT authorize this PID in testmanagerd. That requires an IDE control
            // channel calling _IDE_authorizeTestSessionWithProcessID: (or privileged entitlement).
            // Run on a background queue before invoking completion to avoid blocking XPC callback locks.
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSError *autoErr = nil;
                [self enableAutomationMode:&autoErr];
                [onceLock lock];
                BOOL shouldCall = !finished;
                finished = YES;
                [onceLock unlock];
                if (shouldCall) {
                    if (gRetainedProxy) {
                        completion(nil);
                    } else {
                        completion(T3MakeError(-3, @"daemonProxy missing"));
                    }
                }
            });
            return;
        } else if (error) {
            [gStateLock lock];
            gLastDetail = [NSString stringWithFormat:@"SESSION=DENIED %@(%ld): %@",
                           error.domain, (long)error.code, error.localizedDescription];
            [gStateLock unlock];
        }

        [onceLock lock];
        BOOL shouldCall = !finished;
        finished = YES;
        [onceLock unlock];
        if (shouldCall) {
            if (session && gRetainedProxy) {
                completion(nil);
            } else {
                completion(error ?: T3MakeError(-3, @"daemonProxy missing"));
            }
        }
    }];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(1.0, timeout) * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [onceLock lock];
        BOOL shouldCall = !finished;
        finished = YES;
        [onceLock unlock];
        if (shouldCall) {
            completion(T3MakeError(-4, @"testmanagerd session timeout"));
        }
    });
}

+ (void)probeAuthorizationWithTimeout:(NSTimeInterval)timeout completion:(T3AutoVoidCompletion)completion {
    [self ensureSessionWithTimeout:timeout completion:^(NSError * _Nullable sessionErr) {
        if (sessionErr) {
            completion(sessionErr);
            return;
        }
        __block BOOL finished = NO;
        NSLock *onceLock = [[NSLock alloc] init];
        [self captureScreenshotPNG:CGRectNull completion:^(NSData * _Nullable data, NSError * _Nullable shotErr) {
            [onceLock lock];
            BOOL shouldCall = !finished;
            finished = YES;
            [onceLock unlock];
            if (!shouldCall) return;
            if (shotErr) {
                T3RecordDaemonError(shotErr);
                completion(shotErr);
            } else if (data.length > 0) {
                T3RecordAuthorizedOK();
                completion(nil);
            } else {
                completion(T3MakeError(-12, @"Authorization probe returned empty screenshot"));
            }
        }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(1.0, timeout) * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [onceLock lock];
            BOOL shouldCall = !finished;
            finished = YES;
            [onceLock unlock];
            if (shouldCall) {
                completion(T3MakeError(-16, @"Authorization probe timeout"));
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
                T3RetryAfterEnableAutomationMode(^{
                    [self captureScreenshotPNG:rect allowAuthRetry:NO completion:completion];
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
            T3RetryAfterEnableAutomationMode(^{
                [self synthesizeTapAtPoint:point duration:duration allowAuthRetry:NO completion:completion];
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
            T3RetryAfterEnableAutomationMode(^{
                [self synthesizeSwipeFrom:fromPoint to:toPoint duration:duration allowAuthRetry:NO completion:completion];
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
            T3RetryAfterEnableAutomationMode(^{
                [self performDeviceButtonPage:page usage:usage duration:duration allowAuthRetry:NO completion:completion];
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
            T3RetryAfterEnableAutomationMode(^{
                [self sendText:text maximumFrequency:frequency allowAuthRetry:NO completion:completion];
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
            T3RetryAfterEnableAutomationMode(^{
                [self launchAppWithBundleID:bundleID allowAuthRetry:NO completion:completion];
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
                            T3RetryAfterEnableAutomationMode(^{
                                [self fetchPageSourceXMLAllowAuthRetry:NO completion:completion];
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
    __block CGPoint probePoint = CGPointMake(196, 426);
    void (^readCenter)(void) = ^{
        CGRect bounds = UIScreen.mainScreen.bounds;
        probePoint = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
    };
    if (NSThread.isMainThread) { readCenter(); } else { dispatch_sync(dispatch_get_main_queue(), readCenter); }

    if ([proxy respondsToSelector:@selector(_XCT_requestElementAtPoint:reply:)] &&
        [proxy respondsToSelector:@selector(_XCT_fetchSnapshotForElement:attributes:parameters:reply:)]) {
        [proxy _XCT_requestElementAtPoint:probePoint reply:^(id _Nullable element, NSError * _Nullable err) {
            if (err || !element) {
                if (err && allowAuthRetry && T3IsNotAuthorizedError(err)) {
                    T3RetryAfterEnableAutomationMode(^{
                        [self fetchPageSourceXMLAllowAuthRetry:NO completion:completion];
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
                            T3RetryAfterEnableAutomationMode(^{
                                [self fetchPageSourceXMLAllowAuthRetry:NO completion:completion];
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
