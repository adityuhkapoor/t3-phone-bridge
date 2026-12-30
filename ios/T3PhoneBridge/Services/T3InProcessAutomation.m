#import "T3InProcessAutomation.h"
#import <ImageIO/ImageIO.h>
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
- (instancetype)initForTextInput;
- (void)moveToPoint:(CGPoint)point atOffset:(NSTimeInterval)offset;
- (void)liftUpAtOffset:(NSTimeInterval)offset;
- (void)typeText:(NSString *)text atOffset:(NSTimeInterval)offset typingSpeed:(NSUInteger)speed shouldRedact:(BOOL)shouldRedact;
- (instancetype)initWithName:(NSString *)name interfaceOrientation:(NSInteger)orientation;
- (void)unsetInterfaceOrientation;
- (void)addPointerEventPath:(id)path;

+ (id)deviceEventWithPage:(NSUInteger)page usage:(NSUInteger)usage duration:(NSTimeInterval)duration;

- (void)_XCT_loadAccessibilityWithTimeout:(NSTimeInterval)timeout reply:(void (^)(BOOL loaded, NSError * _Nullable error))reply;
- (void)_XCT_setAXTimeout:(NSTimeInterval)timeout reply:(void (^)(NSError * _Nullable error))reply;
- (void)loadAccessibilityWithTimeout:(NSTimeInterval)timeout reply:(void (^)(BOOL loaded, NSError * _Nullable error))reply;
- (void)unloadAccessibility:(void (^)(BOOL unloaded, NSError * _Nullable error))reply;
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
- (void)setAXTimeout:(NSTimeInterval)timeout;
- (id _Nullable)requestSnapshotForElement:(id)element
                               attributes:(NSArray<NSString *> * _Nullable)attributes
                               parameters:(NSDictionary * _Nullable)parameters
                                    error:(NSError * _Nullable * _Nullable)error;
+ (id _Nullable)deviceElement;
- (int)processIdentifier;
+ (NSArray<NSString *> * _Nullable)sanitizedElementSnapshotHierarchyAttributesForAttributes:(NSArray<NSString *> * _Nullable)attributes
                                                                                    isMacOS:(BOOL)isMacOS;
- (id _Nullable)rootElementSnapshot;
- (void)fetchAttributes:(NSArray<NSString *> *)attributes
             forElement:(id)element
                  reply:(void (^)(NSDictionary * _Nullable attrs, NSError * _Nullable error))reply;
- (void)fetchSnapshotForElement:(id)element
                     attributes:(NSArray<NSString *> *)attributes
                     parameters:(NSDictionary *)parameters
                          reply:(void (^)(id _Nullable snapshot, NSError * _Nullable error))reply;
- (void)requestSnapshotForElement:(id)element
                       attributes:(NSArray<NSString *> *)attributes
                       parameters:(NSDictionary *)parameters
                            reply:(void (^)(id _Nullable snapshot, NSError * _Nullable error))reply;
- (void)snapshotForElement:(id)element
                attributes:(NSArray<NSString *> *)attributes
                parameters:(NSDictionary *)parameters
                     reply:(void (^)(id _Nullable snapshot, NSError * _Nullable error))reply;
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
- (void)_XCT_synthesizeEvent:(id)record
implicitConfirmationInterval:(NSTimeInterval)interval
                  completion:(void (^)(NSError * _Nullable error))completion;
- (void)_XCT_performDeviceEvent:(id)event completion:(void (^)(NSError * _Nullable error))completion;
- (void)_XCT_sendString:(NSString *)string maximumFrequency:(NSUInteger)frequency completion:(void (^)(NSError * _Nullable error))completion;
- (void)_XCT_launchApplicationWithBundleID:(NSString *)bundleID
                                 arguments:(NSArray<NSString *> *)arguments
                               environment:(NSDictionary<NSString *, NSString *> *)environment
                                completion:(void (^)(NSError * _Nullable error))completion;
// testmanagerd refuses the whole message, and never replies, if a reply block's signature differs from its own.
- (void)_XCT_openDefaultApplicationForURL:(NSURL *)url completion:(void (^)(BOOL ok, NSError * _Nullable error))completion;
- (void)_XCT_openURL:(NSURL *)url usingApplication:(NSString *)bundleID completion:(void (^)(BOOL ok, NSError * _Nullable error))completion;
- (void)_XCT_requestElementAtPoint:(CGPoint)point reply:(void (^)(id _Nullable element, NSError * _Nullable error))reply;
- (void)_XCT_fetchAttributes:(NSArray<NSString *> *)attributes
                  forElement:(id)element
                       reply:(void (^)(NSDictionary * _Nullable attrs, NSError * _Nullable error))reply;
- (void)_XCT_fetchSnapshotForElement:(id)element
                          attributes:(NSArray<NSString *> *)attributes
                          parameters:(NSDictionary *)parameters
                               reply:(void (^)(id _Nullable snapshot, NSError * _Nullable error))reply;
- (void)_XCT_requestSnapshotForElement:(id)element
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
static id gCachedSystemApp = nil;
static long long gCachedScreenID = 0;
static BOOL gFrameworksLoaded = NO;
static BOOL gAuthProbed = NO;
static BOOL gIsAuthorized = NO;
static BOOL gAXLoaded = NO;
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
static dispatch_queue_t gSourceQueue = nil;
static BOOL gAutoModeInFlight = NO;
static NSMutableArray<T3AutoVoidCompletion> *gPendingAutoModeCompletions = nil;
static CFAbsoluteTime gAutoModeCooldownUntil = 0;
static NSError *gAutoModeCooldownError = nil;
static const NSTimeInterval kAutoModeErrorCooldownSec = 5.0;

// Passively cached UI metrics — NEVER block off-main-thread callers on a main-queue semaphore!
static NSInteger gCachedOrientation = 1;
static CGRect gCachedScreenBounds = {{0, 0}, {393, 852}};
static BOOL gCachedHasHomeIndicator = YES;
static dispatch_queue_t gImageWorkQueue = nil;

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

static BOOL T3ErrorMatchesAXReset(NSError * _Nullable error) {
    NSError *cur = error;
    for (int depth = 0; cur != nil && depth < 6; depth++) {
        if (T3IsNotAuthorizedError(cur)) {
            return NO;
        }
        if ([cur.domain isEqualToString:@"com.apple.dt.xctest.automation-support.error"] &&
            (cur.code == 11 || cur.code == 12)) {
            return YES;
        }
        NSString *desc = cur.localizedDescription ?: @"";
        if ([desc containsString:@"kAXErrorServerNotFound"] ||
            [desc containsString:@"kAXErrorInvalidUIElement"] ||
            [desc containsString:@"kAXErrorCannotComplete"]) {
            return YES;
        }
        id underlying = cur.userInfo[NSUnderlyingErrorKey];
        cur = [underlying isKindOfClass:NSError.class] ? (NSError *)underlying : nil;
    }
    return NO;
}

static BOOL T3IsAXRuntimeError(NSError * _Nullable error) {
    if (!error) return NO;
    if (T3IsNotAuthorizedError(error) || T3ErrorMatchesAXReset(error)) {
        return YES;
    }
    if ([error.domain isEqualToString:@"com.apple.dt.xctest.automation-support.error"] ||
        [error.domain isEqualToString:@"dev.t3bridge.inprocess"]) {
        return YES;
    }
    return NO;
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

static void T3InvalidateAccessibilityState(NSString * _Nullable tag) {
    [gStateLock lock];
    gAXLoaded = NO;
    gCachedSystemApp = nil;
    if (tag.length > 0) {
        T3AppendDetailLocked(tag);
    }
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
        gAXLoaded = NO;
        gCachedSystemApp = nil;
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

static void T3RefreshScreenMetricsOnMain(void) {
    CGRect bounds = CGRectZero;
    NSInteger detectedOrient = 0;
    BOOL hasHomeIndicator = YES;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (detectedOrient == 0) {
                detectedOrient = (NSInteger)ws.interfaceOrientation;
            }
            if (CGRectIsEmpty(bounds) && !CGRectIsEmpty(ws.coordinateSpace.bounds)) {
                bounds = ws.coordinateSpace.bounds;
            }
            for (UIWindow *w in ws.windows) {
                if (w.safeAreaInsets.bottom > 0) {
                    hasHomeIndicator = YES;
                    break;
                }
            }
        }
    }
    if (CGRectIsEmpty(bounds)) {
        bounds = UIScreen.mainScreen.bounds;
    }
    if (CGRectGetHeight(bounds) < 780.0 && CGRectGetWidth(bounds) < 780.0) {
        hasHomeIndicator = NO;
    }
    [gStateLock lock];
    if (!CGRectIsEmpty(bounds)) {
        gCachedScreenBounds = bounds;
    }
    if (detectedOrient > 0) {
        gCachedOrientation = detectedOrient;
    }
    gCachedHasHomeIndicator = hasHomeIndicator;
    [gStateLock unlock];
}

static NSInteger T3CurrentInterfaceOrientation(void) {
    if (NSThread.isMainThread) {
        T3RefreshScreenMetricsOnMain();
    }
    [gStateLock lock];
    NSInteger orient = gCachedOrientation;
    [gStateLock unlock];
    return orient > 0 ? orient : 1;
}

static CGRect T3CachedScreenBounds(void) {
    if (NSThread.isMainThread) {
        T3RefreshScreenMetricsOnMain();
    }
    [gStateLock lock];
    CGRect bounds = gCachedScreenBounds;
    [gStateLock unlock];
    return bounds;
}

static long long T3CachedDisplayID(void) {
    [gStateLock lock];
    long long cached = gCachedScreenID;
    [gStateLock unlock];
    if (cached > 0) return cached;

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
    [gStateLock lock];
    gCachedScreenID = screenID;
    [gStateLock unlock];
    return screenID;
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
        gSourceQueue = dispatch_queue_create("dev.t3bridge.xct.source", DISPATCH_QUEUE_SERIAL);
        gImageWorkQueue = dispatch_queue_create("dev.t3bridge.xct.image", DISPATCH_QUEUE_CONCURRENT);
        gPendingAutoModeCompletions = [NSMutableArray array];

        // Passively cache UI metrics from notifications — zero main-thread waits on WDA hot paths.
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        NSArray<NSNotificationName> *names = @[
            UIApplicationDidBecomeActiveNotification,
            UISceneDidActivateNotification,
            UIDeviceOrientationDidChangeNotification,
        ];
        for (NSNotificationName name in names) {
            [nc addObserverForName:name
                            object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(__unused NSNotification *note) {
                T3RefreshScreenMetricsOnMain();
            }];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            T3RefreshScreenMetricsOnMain();
        });
    }
}

+ (CGSize)cachedScreenSizePoints {
    return T3CachedScreenBounds().size;
}

+ (BOOL)cachedHasHomeIndicator {
    if (NSThread.isMainThread) {
        T3RefreshScreenMetricsOnMain();
    }
    [gStateLock lock];
    BOOL v = gCachedHasHomeIndicator;
    [gStateLock unlock];
    return v;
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
            // Re-enabling automation mode can leave stale AX/SpringBoard element handles in testmanagerd;
            // force fresh AX load + systemApp lookup on the next accessibility call.
            gAXLoaded = NO;
            gCachedSystemApp = nil;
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
                                    gCachedSystemApp = nil;
                                    gAuthProbed = YES;
                                    gIsAuthorized = NO;
                                    gAXLoaded = NO;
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
                                [proxy _XCT_loadAccessibilityWithTimeout:4.0 reply:^(BOOL loaded, NSError * _Nullable axErr) {
                                    if (loaded && axErr == nil) {
                                        [gStateLock lock];
                                        gAXLoaded = YES;
                                        [gStateLock unlock];
                                        if ([proxy respondsToSelector:@selector(_XCT_setAXTimeout:reply:)]) {
                                            [proxy _XCT_setAXTimeout:1.5 reply:^(NSError * _Nullable timeoutErr) {
                                                (void)timeoutErr;
                                            }];
                                        }
                                    }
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
                // Warm AX now that authorization is confirmed so the first /source is fast.
                [self ensureAccessibilityLoadedWithTimeout:3.0 completion:^(NSError * _Nullable axErr) {
                    (void)axErr;
                }];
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

static NSData *T3DownscaleToJPEG(NSData *sourceData, NSInteger maxDim, CGFloat quality) {
    if (sourceData.length == 0) return sourceData;
    CGFloat clampedQ = MAX(0.1, MIN(quality, 1.0));
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)sourceData, NULL);
    if (!src) return sourceData;

    BOOL needsResize = NO;
    if (maxDim > 0) {
        CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
        if (props) {
            NSNumber *wNum = (__bridge NSNumber *)CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
            NSNumber *hNum = (__bridge NSNumber *)CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
            NSInteger curMax = MAX(wNum.integerValue, hNum.integerValue);
            needsResize = (curMax > maxDim);
            CFRelease(props);
        } else {
            needsResize = YES;
        }
    }

    CFStringRef srcType = CGImageSourceGetType(src);
    BOOL alreadyJPEG = (srcType != NULL && CFStringCompare(srcType, CFSTR("public.jpeg"), 0) == kCFCompareEqualTo);
    if (!needsResize && alreadyJPEG) {
        CFRelease(src);
        return sourceData;
    }

    CGImageRef cgImg = NULL;
    if (needsResize) {
        NSDictionary *thumbOpts = @{
            (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(maxDim),
            (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
        };
        cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)thumbOpts);
    } else {
        cgImg = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    }
    CFRelease(src);
    if (!cgImg) return sourceData;

    NSMutableData *outData = [NSMutableData dataWithCapacity:32 * 1024];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)outData,
                                                                  CFSTR("public.jpeg"),
                                                                  1,
                                                                  NULL);
    if (!dst) {
        CGImageRelease(cgImg);
        return sourceData;
    }
    NSDictionary *encOpts = @{
        (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(clampedQ),
    };
    CGImageDestinationAddImage(dst, cgImg, (__bridge CFDictionaryRef)encOpts);
    BOOL ok = CGImageDestinationFinalize(dst);
    CFRelease(dst);
    CGImageRelease(cgImg);
    return (ok && outData.length > 0) ? outData : sourceData;
}

+ (void)captureScreenshotPNG:(CGRect)rect completion:(T3AutoDataCompletion)completion {
    [self captureScreenshotWithRect:rect
                                uti:@"public.png"
                            quality:1.0
                             maxDim:0
                     allowAuthRetry:YES
                         completion:completion];
}

+ (void)captureScreenshotPNG:(CGRect)rect
              allowAuthRetry:(BOOL)allowAuthRetry
                  completion:(T3AutoDataCompletion)completion {
    [self captureScreenshotWithRect:rect
                                uti:@"public.png"
                            quality:1.0
                             maxDim:0
                     allowAuthRetry:allowAuthRetry
                         completion:completion];
}

+ (void)captureScreenshotJPEGWithMaxDim:(NSInteger)maxDim
                                quality:(CGFloat)quality
                             completion:(T3AutoDataCompletion)completion {
    CGFloat clampedQ = MAX(0.1, MIN(quality, 1.0));
    [self captureScreenshotWithRect:CGRectNull
                                uti:@"public.jpeg"
                            quality:clampedQ
                             maxDim:maxDim
                     allowAuthRetry:YES
                         completion:completion];
}

+ (void)captureScreenshotWithRect:(CGRect)rect
                              uti:(NSString *)uti
                          quality:(CGFloat)quality
                           maxDim:(NSInteger)maxDim
                   allowAuthRetry:(BOOL)allowAuthRetry
                       completion:(T3AutoDataCompletion)completion {
    id proxy = [self currentProxy];
    if (!proxy) {
        completion(nil, T3MakeError(-10, @"No daemonProxy"));
        return;
    }

    long long screenID = T3CachedDisplayID();
    CGRect targetRect = (CGRectIsEmpty(rect) || CGRectIsNull(rect)) ? CGRectNull : rect;
    BOOL wantsJPEG = [uti isEqualToString:@"public.jpeg"];
    CGFloat clampedQ = wantsJPEG ? MAX(0.1, MIN(quality, 1.0)) : 1.0;

    void (^handleResult)(NSData * _Nullable, NSError * _Nullable, NSInteger, NSString *) =
        ^(NSData * _Nullable data, NSError * _Nullable error, NSInteger emptyCode, NSString *emptyMsg) {
            if (error && allowAuthRetry && T3IsNotAuthorizedError(error)) {
                T3RetryAfterEnableAutomationMode(error, ^{
                    [self captureScreenshotWithRect:rect
                                                uti:uti
                                            quality:quality
                                             maxDim:maxDim
                                     allowAuthRetry:NO
                                         completion:completion];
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
                if (wantsJPEG && maxDim > 0) {
                    dispatch_async(gImageWorkQueue, ^{
                        NSData *scaled = T3DownscaleToJPEG(data, maxDim, clampedQ);
                        completion(scaled, nil);
                    });
                } else {
                    completion(data, nil);
                }
            } else {
                completion(nil, T3MakeError(emptyCode, emptyMsg));
            }
        };

    Class reqCls = NSClassFromString(@"XCTScreenshotRequest");
    Class encCls = NSClassFromString(@"XCTImageEncoding");
    if (reqCls && encCls && [proxy respondsToSelector:@selector(_XCT_requestScreenshot:withReply:)]) {
        id encoding = [[encCls alloc] initWithUniformTypeIdentifier:uti compressionQuality:clampedQ];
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
        [proxy _XCT_requestScreenshotOfScreenWithID:(NSInteger)screenID
                                           withRect:rect
                                                uti:uti
                                 compressionQuality:clampedQ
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

static void T3SynthesizeEventFast(id proxy, id record, void (^finish)(NSError * _Nullable)) {
    // Call _XCT_synthesizeEvent:implicitConfirmationInterval:completion: with 0.0s directly.
    // XCTestSession._XCT_synthesizeEvent:completion: hardcodes implicitConfirmationInterval=5.0s
    // in testmanagerd, causing a 5.0-5.9s stall whenever AX confirmation notifications do not fire.
    // The 0.0s interval still executes the full HID touch/typing stream to completion, then skips
    // the 5.0s post-event semaphore stall.
    if ([proxy respondsToSelector:@selector(_XCT_synthesizeEvent:implicitConfirmationInterval:completion:)]) {
        [proxy _XCT_synthesizeEvent:record
       implicitConfirmationInterval:0.0
                         completion:^(NSError * _Nullable error) {
            finish(error);
        }];
        return;
    }
    if ([proxy respondsToSelector:@selector(_XCT_synthesizeEvent:completion:)]) {
        [proxy _XCT_synthesizeEvent:record completion:^(NSError * _Nullable error) {
            finish(error);
        }];
        return;
    }
    finish(T3MakeError(-22, @"No synthesizeEvent selector on daemonProxy"));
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

    NSTimeInterval hold = MAX(0.015, MIN(duration, 10.0));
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

    T3SynthesizeEventFast(proxy, record, finish);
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

    NSTimeInterval dur = MAX(0.05, MIN(duration, 10.0));
    id path = [[pathCls alloc] initForTouchAtPoint:fromPoint offset:0.0];
    [path moveToPoint:toPoint atOffset:dur];
    [path liftUpAtOffset:dur + 0.015];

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

    T3SynthesizeEventFast(proxy, record, finish);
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
    // Fast-path Home on Face ID iPhones (bottom home-indicator swipe via 0s-confirmation synthesis):
    // testmanagerd's _queue_performButtonEvent hardcodes a 5.0s AX confirmation stall with no
    // implicitConfirmationInterval override, whereas home-indicator swipe finishes in ~120ms.
    if (page == 0x0C && usage == 0x40 && [self cachedHasHomeIndicator]) {
        CGRect bounds = T3CachedScreenBounds();
        if (bounds.size.width > 100 && bounds.size.height > 400) {
            CGPoint startPt = CGPointMake(bounds.size.width * 0.5, bounds.size.height - 3.0);
            CGPoint endPt = CGPointMake(bounds.size.width * 0.5, bounds.size.height * 0.52);
            [self synthesizeSwipeFrom:startPt
                                   to:endPt
                             duration:0.10
                       allowAuthRetry:allowAuthRetry
                           completion:completion];
            return;
        }
    }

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
    if (!proxy) {
        completion(T3MakeError(-40, @"No daemonProxy"));
        return;
    }

    NSUInteger speed = MAX(1, frequency);
    void (^finish)(NSError * _Nullable) = ^(NSError * _Nullable error) {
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
    };

    // Route text input through _XCT_synthesizeEvent:implicitConfirmationInterval:0.0 via
    // XCPointerEventPath.initForTextInput so typing also avoids testmanagerd's 5.0s AX stall.
    Class pathCls = NSClassFromString(@"XCPointerEventPath");
    Class recCls = NSClassFromString(@"XCSynthesizedEventRecord");
    if (pathCls && recCls &&
        [proxy respondsToSelector:@selector(_XCT_synthesizeEvent:implicitConfirmationInterval:completion:)] &&
        [pathCls instancesRespondToSelector:@selector(initForTextInput)] &&
        [pathCls instancesRespondToSelector:@selector(typeText:atOffset:typingSpeed:shouldRedact:)]) {
        id path = [[pathCls alloc] initForTextInput];
        [path typeText:text atOffset:0.0 typingSpeed:speed shouldRedact:NO];
        id record = [[recCls alloc] initWithName:@"t3bridge-keys"
                            interfaceOrientation:T3CurrentInterfaceOrientation()];
        if ([record respondsToSelector:@selector(unsetInterfaceOrientation)]) {
            [record unsetInterfaceOrientation];
        }
        [record addPointerEventPath:path];
        T3SynthesizeEventFast(proxy, record, finish);
        return;
    }

    if (![proxy respondsToSelector:@selector(_XCT_sendString:maximumFrequency:completion:)]) {
        completion(T3MakeError(-40, @"_XCT_sendString unavailable"));
        return;
    }
    [proxy _XCT_sendString:text maximumFrequency:speed completion:finish];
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

+ (void)openURL:(NSURL *)url
       bundleID:(NSString * _Nullable)bundleID
     completion:(T3AutoVoidCompletion)completion {
    [self openURL:url bundleID:bundleID allowAuthRetry:YES completion:completion];
}

+ (void)openURL:(NSURL *)url
       bundleID:(NSString * _Nullable)bundleID
 allowAuthRetry:(BOOL)allowAuthRetry
     completion:(T3AutoVoidCompletion)completion {
    if (!url || url.scheme.length == 0) {
        completion(T3MakeError(-53, @"Invalid URL: missing scheme"));
        return;
    }

    void (^finish)(NSError * _Nullable) = ^(NSError * _Nullable err) {
        if (err && allowAuthRetry && T3IsNotAuthorizedError(err)) {
            T3RetryAfterEnableAutomationMode(err, ^{
                [self openURL:url bundleID:bundleID allowAuthRetry:NO completion:completion];
            }, ^(NSError *combinedError) {
                completion(combinedError);
            });
            return;
        }
        if (err) { T3RecordDaemonError(err); } else { T3RecordAuthorizedOK(); }
        completion(err);
    };

    void (^reply)(BOOL, NSError * _Nullable) = ^(BOOL ok, NSError * _Nullable err) {
        finish(ok ? nil : (err ?: T3MakeError(-54, @"No app could open the URL")));
    };

    id proxy = [self currentProxy];
    if (bundleID.length > 0 && proxy && [proxy respondsToSelector:@selector(_XCT_openURL:usingApplication:completion:)]) {
        [proxy _XCT_openURL:url usingApplication:bundleID completion:reply];
        return;
    }
    if (proxy && [proxy respondsToSelector:@selector(_XCT_openDefaultApplicationForURL:completion:)]) {
        [proxy _XCT_openDefaultApplicationForURL:url completion:reply];
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:^(BOOL ok) {
            completion(ok ? nil : T3MakeError(-52, @"UIApplication openURL returned NO"));
        }];
    });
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

static NSString *T3ShortElementType(NSUInteger rawType) {
    switch (rawType) {
        case 9: return @"Btn";
        case 48: return @"Txt";
        case 44:
        case 49: return @"Input";
        case 45:
        case 50: return @"SecInput";
        case 52: return @"TextView";
        case 57: return @"Search";
        case 40: return @"Switch";
        case 33: return @"Slider";
        case 41: return @"Link";
        case 43: return @"Img";
        case 64: return @"Cell";
        case 22: return @"TabBar";
        case 21: return @"NavBar";
        case 20: return @"Key";
        case 7: return @"Alert";
        case 5: return @"Sheet";
        case 29: return @"Icon";
        case 38: return @"Seg";
        case 46: return @"Scroll";
        default: return @"El";
    }
}

static BOOL T3IsInteractiveElementType(NSUInteger rawType) {
    switch (rawType) {
        case 9:  // Button
        case 20: // Key
        case 29: // Icon
        case 33: // Slider
        case 38: // SegmentedControl
        case 40: // Switch
        case 41: // Link
        case 44: // TextField
        case 45: // SecureTextField
        case 49: // TextField
        case 50: // SecureTextField
        case 52: // TextView
        case 57: // SearchField
        case 64: // Cell
            return YES;
        default:
            return NO;
    }
}

static NSString *T3TrimmedString(id _Nullable obj, NSUInteger maxLen) {
    if (!obj || obj == NSNull.null) return @"";
    NSString *s = [obj isKindOfClass:NSString.class] ? (NSString *)obj : [obj description];
    if (s.length == 0) return @"";
    s = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (s.length > maxLen) {
        s = [s substringToIndex:maxLen];
    }
    return s;
}

static NSArray<NSString *> *T3SnapshotAttributesLean(void) {
    // Lean attributes without XC_kAXXCAttributeVisibleFrame (avoids slow per-node occlusion raycasts).
    return @[
        @"XC_kAXXCAttributeLabel",
        @"XC_kAXXCAttributeValue",
        @"XC_kAXXCAttributeIdentifier",
        @"XC_kAXXCAttributeFrame",
        @"XC_kAXXCAttributeElementType",
        @"XC_kAXXCAttributePlaceholderValue",
        @"XC_kAXXCAttributeIsUserInteractionEnabled",
        // Never add XC_kAXXCAttributeChildren: its array lands in XCElementSnapshot.additionalAttributes, whose
        // decoder rejects NSArray, so NSXPC drops the whole reply and the callback never runs. The snapshot
        // already carries its child tree.
    ];
}

static NSArray<NSString *> *T3SnapshotAttributes(void) {
    return T3SnapshotAttributesLean();
}

static NSDictionary *T3SnapshotParametersWithLimits(NSInteger maxDepth, NSInteger maxChildren) {
    NSInteger depth = MAX(1, MIN(maxDepth, 24));
    NSInteger children = MAX(8, MIN(maxChildren, 256));
    return @{
        @"maxDepth": @(depth),
        @"maxChildren": @(children),
        @"maxArrayCount": @(children),
        @"traverseFromParentsToChildren": @(YES),
    };
}

static NSDictionary *T3SnapshotParameters(void) {
    return T3SnapshotParametersWithLimits(16, 96);
}

static const NSInteger kT3MaxSourceDepth = 20;
static const NSInteger kT3MaxSourceNodes = 1500;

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

static id _Nullable T3UnwrapSnapshotRoot(id _Nullable snapshot) {
    if (!snapshot) return nil;
    @try {
        if ([snapshot respondsToSelector:@selector(rootElementSnapshot)]) {
            id root = [snapshot rootElementSnapshot];
            if (root) return root;
        }
    } @catch (__unused NSException *ex) {}
    return snapshot;
}

+ (void)serializeSnapshotNode:(id)node
                         into:(NSMutableString *)xml
                        depth:(NSInteger)depth
                    nodeCount:(NSInteger *)nodeCount {
    if (!node || depth > kT3MaxSourceDepth || *nodeCount >= kT3MaxSourceNodes) return;
    (*nodeCount)++;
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
    NSNumber *enabledNum = T3SafeKVC(node, @"isEnabled") ?: T3SafeKVC(node, @"enabled") ?: T3SafeKVC(node, @"XC_kAXXCAttributeIsUserInteractionEnabled") ?: @(YES);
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

    if ([children isKindOfClass:NSArray.class] && children.count > 0 && depth < kT3MaxSourceDepth && *nodeCount < kT3MaxSourceNodes) {
        [xml appendString:@">\n"];
        for (id child in children) {
            if (*nodeCount >= kT3MaxSourceNodes) break;
            [self serializeSnapshotNode:child into:xml depth:depth + 1 nodeCount:nodeCount];
        }
        [xml appendFormat:@"%@</%@>\n", indent, tag];
    } else {
        [xml appendString:@"/>\n"];
    }
}

static NSString *T3UIKitTagForView(UIView *view) {
    if ([view isKindOfClass:UIWindow.class]) return @"XCUIElementTypeWindow";
    if ([view isKindOfClass:UIButton.class]) return @"XCUIElementTypeButton";
    if ([view isKindOfClass:UILabel.class]) return @"XCUIElementTypeStaticText";
    if ([view isKindOfClass:UITextField.class]) {
        return ((UITextField *)view).isSecureTextEntry ? @"XCUIElementTypeSecureTextField" : @"XCUIElementTypeTextField";
    }
    if ([view isKindOfClass:UITextView.class]) return @"XCUIElementTypeTextView";
    if ([view isKindOfClass:UISwitch.class]) return @"XCUIElementTypeSwitch";
    if ([view isKindOfClass:UISlider.class]) return @"XCUIElementTypeSlider";
    if ([view isKindOfClass:UISegmentedControl.class]) return @"XCUIElementTypeSegmentedControl";
    if ([view isKindOfClass:UIImageView.class]) return @"XCUIElementTypeImage";
    if ([view isKindOfClass:UINavigationBar.class]) return @"XCUIElementTypeNavigationBar";
    if ([view isKindOfClass:UITabBar.class]) return @"XCUIElementTypeTabBar";
    if ([view isKindOfClass:UIToolbar.class]) return @"XCUIElementTypeToolbar";
    if ([view isKindOfClass:UITableView.class]) return @"XCUIElementTypeTable";
    if ([view isKindOfClass:UITableViewCell.class] || [view isKindOfClass:UICollectionViewCell.class]) return @"XCUIElementTypeCell";
    if ([view isKindOfClass:UICollectionView.class]) return @"XCUIElementTypeCollectionView";
    if ([view isKindOfClass:UIScrollView.class]) return @"XCUIElementTypeScrollView";
    if ([view isKindOfClass:UIActivityIndicatorView.class]) return @"XCUIElementTypeActivityIndicator";
    UIAccessibilityTraits traits = view.accessibilityTraits;
    if ((traits & UIAccessibilityTraitButton) != 0) return @"XCUIElementTypeButton";
    if ((traits & UIAccessibilityTraitLink) != 0) return @"XCUIElementTypeLink";
    if ((traits & UIAccessibilityTraitStaticText) != 0) return @"XCUIElementTypeStaticText";
    if ((traits & UIAccessibilityTraitImage) != 0) return @"XCUIElementTypeImage";
    return @"XCUIElementTypeOther";
}

static void T3SerializeUIKitNode(id obj, NSMutableString *xml, NSInteger depth, NSInteger *nodeCount) {
    if (!obj || depth > kT3MaxSourceDepth || *nodeCount >= 600) return;

    if ([obj isKindOfClass:UIView.class]) {
        UIView *view = (UIView *)obj;
        if (view.isHidden || view.alpha < 0.01) return;
        (*nodeCount)++;

        NSString *indent = [@"" stringByPaddingToLength:(NSUInteger)(depth * 2) withString:@" " startingAtIndex:0];
        NSString *tag = T3UIKitTagForView(view);
        NSString *identifier = view.accessibilityIdentifier ?: @"";
        NSString *label = view.accessibilityLabel ?: @"";
        if (label.length == 0) {
            if ([view isKindOfClass:UIButton.class]) {
                label = ((UIButton *)view).currentTitle ?: @"";
            } else if ([view isKindOfClass:UILabel.class]) {
                label = ((UILabel *)view).text ?: @"";
            }
        }
        NSString *valueStr = view.accessibilityValue ?: @"";
        if (valueStr.length == 0) {
            if ([view isKindOfClass:UITextField.class]) {
                UITextField *tf = (UITextField *)view;
                valueStr = tf.text.length > 0 ? tf.text : (tf.placeholder ?: @"");
            } else if ([view isKindOfClass:UITextView.class]) {
                valueStr = ((UITextView *)view).text ?: @"";
            } else if ([view isKindOfClass:UISwitch.class]) {
                valueStr = ((UISwitch *)view).isOn ? @"1" : @"0";
            }
        }

        CGRect frame = [view convertRect:view.bounds toView:nil];
        BOOL enabled = view.isUserInteractionEnabled;
        if ([view isKindOfClass:UIControl.class]) {
            enabled = enabled && ((UIControl *)view).isEnabled;
        }

        NSArray *axElems = view.accessibilityElements;
        NSArray *children = (axElems.count > 0) ? axElems : view.subviews;

        [xml appendFormat:@"%@<%@ name=\"%@\" label=\"%@\" value=\"%@\" x=\"%.0f\" y=\"%.0f\" width=\"%.0f\" height=\"%.0f\" enabled=\"%@\" visible=\"%@\"",
         indent,
         tag,
         T3XMLEscape(identifier),
         T3XMLEscape(label),
         T3XMLEscape(valueStr),
         frame.origin.x,
         frame.origin.y,
         frame.size.width,
         frame.size.height,
         enabled ? @"true" : @"false",
         CGRectIsEmpty(frame) ? @"false" : @"true"];

        if (children.count > 0 && depth < kT3MaxSourceDepth && *nodeCount < 600) {
            [xml appendString:@">\n"];
            for (id child in children) {
                if (*nodeCount >= 600) break;
                T3SerializeUIKitNode(child, xml, depth + 1, nodeCount);
            }
            [xml appendFormat:@"%@</%@>\n", indent, tag];
        } else {
            [xml appendString:@"/>\n"];
        }
        return;
    }

    // Generic UIAccessibilityElement / SwiftUI accessibility proxy node
    (*nodeCount)++;
    NSString *indent = [@"" stringByPaddingToLength:(NSUInteger)(depth * 2) withString:@" " startingAtIndex:0];
    NSString *label = [obj respondsToSelector:@selector(accessibilityLabel)] ? ([obj accessibilityLabel] ?: @"") : @"";
    NSString *identifier = [obj respondsToSelector:@selector(accessibilityIdentifier)] ? ([obj accessibilityIdentifier] ?: @"") : @"";
    NSString *valueStr = [obj respondsToSelector:@selector(accessibilityValue)] ? ([obj accessibilityValue] ?: @"") : @"";
    CGRect frame = [obj respondsToSelector:@selector(accessibilityFrame)] ? [obj accessibilityFrame] : CGRectZero;
    UIAccessibilityTraits traits = [obj respondsToSelector:@selector(accessibilityTraits)] ? [obj accessibilityTraits] : UIAccessibilityTraitNone;
    NSString *tag = @"XCUIElementTypeOther";
    if ((traits & UIAccessibilityTraitButton) != 0) tag = @"XCUIElementTypeButton";
    else if ((traits & UIAccessibilityTraitLink) != 0) tag = @"XCUIElementTypeLink";
    else if ((traits & UIAccessibilityTraitStaticText) != 0) tag = @"XCUIElementTypeStaticText";
    else if ((traits & UIAccessibilityTraitImage) != 0) tag = @"XCUIElementTypeImage";
    BOOL enabled = (traits & UIAccessibilityTraitNotEnabled) == 0;
    NSArray *children = [obj respondsToSelector:@selector(accessibilityElements)] ? [obj accessibilityElements] : nil;

    [xml appendFormat:@"%@<%@ name=\"%@\" label=\"%@\" value=\"%@\" x=\"%.0f\" y=\"%.0f\" width=\"%.0f\" height=\"%.0f\" enabled=\"%@\" visible=\"%@\"",
     indent,
     tag,
     T3XMLEscape(identifier),
     T3XMLEscape(label),
     T3XMLEscape(valueStr),
     frame.origin.x,
     frame.origin.y,
     frame.size.width,
     frame.size.height,
     enabled ? @"true" : @"false",
     CGRectIsEmpty(frame) ? @"false" : @"true"];

    if ([children isKindOfClass:NSArray.class] && children.count > 0 && depth < kT3MaxSourceDepth && *nodeCount < 600) {
        [xml appendString:@">\n"];
        for (id child in children) {
            if (*nodeCount >= 600) break;
            T3SerializeUIKitNode(child, xml, depth + 1, nodeCount);
        }
        [xml appendFormat:@"%@</%@>\n", indent, tag];
    } else {
        [xml appendString:@"/>\n"];
    }
}

static void T3RunOnMainShortIfActive(NSTimeInterval timeoutSec, dispatch_block_t block) {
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

static NSString * _Nullable T3SerializeSelfUIHierarchyXML(BOOL requireActive) {
    __block NSString *result = nil;
    T3RunOnMainShortIfActive(0.15, ^{
        UIApplication *app = UIApplication.sharedApplication;
        if (requireActive && app.applicationState != UIApplicationStateActive) {
            return;
        }
        NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
        for (UIScene *scene in app.connectedScenes) {
            if ([scene isKindOfClass:UIWindowScene.class]) {
                UIWindowScene *ws = (UIWindowScene *)scene;
                for (UIWindow *w in ws.windows) {
                    if (!w.isHidden && w.alpha >= 0.01) {
                        [windows addObject:w];
                    }
                }
            }
        }
        if (windows.count == 0) return;

        CGRect screenBounds = T3CachedScreenBounds();
        NSString *bundleName = NSBundle.mainBundle.infoDictionary[@"CFBundleDisplayName"]
            ?: NSBundle.mainBundle.infoDictionary[@"CFBundleName"]
            ?: @"T3PhoneBridge";
        NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";

        NSMutableString *xml = [NSMutableString stringWithString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"];
        [xml appendFormat:@"<XCUIElementTypeApplication name=\"%@\" label=\"%@\" value=\"%@\" x=\"%.0f\" y=\"%.0f\" width=\"%.0f\" height=\"%.0f\" enabled=\"true\" visible=\"true\">\n",
         T3XMLEscape(bundleName),
         T3XMLEscape(bundleName),
         T3XMLEscape(bundleID),
         screenBounds.origin.x,
         screenBounds.origin.y,
         screenBounds.size.width,
         screenBounds.size.height];

        NSInteger nodeCount = 1;
        for (UIWindow *w in windows) {
            T3SerializeUIKitNode(w, xml, 1, &nodeCount);
        }
        [xml appendString:@"</XCUIElementTypeApplication>\n"];
        result = [xml copy];
    });
    return result;
}

static void T3CollectUIKitElements(id obj,
                                   CGRect screenBounds,
                                   NSInteger depth,
                                   NSInteger maxDepth,
                                   NSInteger maxNodes,
                                   NSMutableArray<NSDictionary<NSString *, id> *> *out,
                                   NSMutableSet<NSString *> *seenKeys) {
    if (!obj || depth > maxDepth || (NSInteger)out.count >= maxNodes) return;

    if ([obj isKindOfClass:UIView.class]) {
        UIView *view = (UIView *)obj;
        if (view.isHidden || view.alpha < 0.01) return;

        CGRect frame = [view convertRect:view.bounds toView:nil];
        if (frame.size.width >= 2.0 && frame.size.height >= 2.0 && CGRectIntersectsRect(frame, screenBounds)) {
            NSString *label = T3TrimmedString(view.accessibilityLabel, 80);
            if (label.length == 0) {
                if ([view isKindOfClass:UIButton.class]) {
                    label = T3TrimmedString(((UIButton *)view).currentTitle, 80);
                } else if ([view isKindOfClass:UILabel.class]) {
                    label = T3TrimmedString(((UILabel *)view).text, 80);
                }
            }
            NSString *val = T3TrimmedString(view.accessibilityValue, 80);
            if (val.length == 0 && [view isKindOfClass:UITextField.class]) {
                UITextField *tf = (UITextField *)view;
                val = T3TrimmedString(tf.text.length > 0 ? tf.text : tf.placeholder, 80);
            } else if (val.length == 0 && [view isKindOfClass:UISwitch.class]) {
                val = ((UISwitch *)view).isOn ? @"1" : @"0";
            }
            NSString *ident = T3TrimmedString(view.accessibilityIdentifier, 60);
            NSString *bestLabel = label.length > 0 ? label : (val.length > 0 ? val : ident);

            NSString *shortType = @"El";
            BOOL interactive = NO;
            if ([view isKindOfClass:UIButton.class] || (view.accessibilityTraits & UIAccessibilityTraitButton) != 0) {
                shortType = @"Btn"; interactive = YES;
            } else if ([view isKindOfClass:UILabel.class]) {
                shortType = @"Txt";
            } else if ([view isKindOfClass:UITextField.class]) {
                shortType = @"Input"; interactive = YES;
            } else if ([view isKindOfClass:UITextView.class]) {
                shortType = @"TextView"; interactive = YES;
            } else if ([view isKindOfClass:UISwitch.class]) {
                shortType = @"Switch"; interactive = YES;
            } else if ([view isKindOfClass:UISlider.class]) {
                shortType = @"Slider"; interactive = YES;
            } else if ([view isKindOfClass:UITableViewCell.class] || [view isKindOfClass:UICollectionViewCell.class]) {
                shortType = @"Cell"; interactive = YES;
            }

            if (interactive || bestLabel.length > 0) {
                NSInteger rx = (NSInteger)llround(frame.origin.x);
                NSInteger ry = (NSInteger)llround(frame.origin.y);
                NSInteger rw = (NSInteger)llround(frame.size.width);
                NSInteger rh = (NSInteger)llround(frame.size.height);
                NSString *dedup = [NSString stringWithFormat:@"%ld,%ld,%ld,%ld|%@", (long)rx, (long)ry, (long)rw, (long)rh, bestLabel];
                if (![seenKeys containsObject:dedup]) {
                    [seenKeys addObject:dedup];
                    NSString *ref = [NSString stringWithFormat:@"e%lu", (unsigned long)(out.count + 1)];
                    NSMutableDictionary<NSString *, id> *item = [@{
                        @"r": ref,
                        @"t": shortType,
                        @"l": bestLabel,
                        @"c": @[ @(rx + rw / 2), @(ry + rh / 2) ],
                        @"b": @[ @(rx), @(ry), @(rw), @(rh) ],
                    } mutableCopy];
                    if (val.length > 0 && ![val isEqualToString:bestLabel]) {
                        item[@"v"] = val;
                    }
                    [out addObject:item];
                }
            }
        }

        NSArray *axElems = view.accessibilityElements;
        NSArray *children = (axElems.count > 0) ? axElems : view.subviews;
        for (id child in children) {
            if ((NSInteger)out.count >= maxNodes) break;
            T3CollectUIKitElements(child, screenBounds, depth + 1, maxDepth, maxNodes, out, seenKeys);
        }
        return;
    }

    // UIAccessibilityElement / SwiftUI proxy
    CGRect frame = [obj respondsToSelector:@selector(accessibilityFrame)] ? [obj accessibilityFrame] : CGRectZero;
    if (frame.size.width >= 2.0 && frame.size.height >= 2.0 && CGRectIntersectsRect(frame, screenBounds)) {
        NSString *label = T3TrimmedString([obj respondsToSelector:@selector(accessibilityLabel)] ? [obj accessibilityLabel] : nil, 80);
        NSString *val = T3TrimmedString([obj respondsToSelector:@selector(accessibilityValue)] ? [obj accessibilityValue] : nil, 80);
        NSString *ident = T3TrimmedString([obj respondsToSelector:@selector(accessibilityIdentifier)] ? [obj accessibilityIdentifier] : nil, 60);
        NSString *bestLabel = label.length > 0 ? label : (val.length > 0 ? val : ident);
        UIAccessibilityTraits traits = [obj respondsToSelector:@selector(accessibilityTraits)] ? [obj accessibilityTraits] : UIAccessibilityTraitNone;
        NSString *shortType = @"El";
        BOOL interactive = NO;
        if ((traits & UIAccessibilityTraitButton) != 0) { shortType = @"Btn"; interactive = YES; }
        else if ((traits & UIAccessibilityTraitLink) != 0) { shortType = @"Link"; interactive = YES; }
        else if ((traits & UIAccessibilityTraitStaticText) != 0) { shortType = @"Txt"; }
        else if ((traits & UIAccessibilityTraitImage) != 0) { shortType = @"Img"; }

        if (interactive || bestLabel.length > 0) {
            NSInteger rx = (NSInteger)llround(frame.origin.x);
            NSInteger ry = (NSInteger)llround(frame.origin.y);
            NSInteger rw = (NSInteger)llround(frame.size.width);
            NSInteger rh = (NSInteger)llround(frame.size.height);
            NSString *dedup = [NSString stringWithFormat:@"%ld,%ld,%ld,%ld|%@", (long)rx, (long)ry, (long)rw, (long)rh, bestLabel];
            if (![seenKeys containsObject:dedup]) {
                [seenKeys addObject:dedup];
                NSString *ref = [NSString stringWithFormat:@"e%lu", (unsigned long)(out.count + 1)];
                NSMutableDictionary<NSString *, id> *item = [@{
                    @"r": ref,
                    @"t": shortType,
                    @"l": bestLabel,
                    @"c": @[ @(rx + rw / 2), @(ry + rh / 2) ],
                    @"b": @[ @(rx), @(ry), @(rw), @(rh) ],
                } mutableCopy];
                if (val.length > 0 && ![val isEqualToString:bestLabel]) {
                    item[@"v"] = val;
                }
                [out addObject:item];
            }
        }
    }
    NSArray *children = [obj respondsToSelector:@selector(accessibilityElements)] ? [obj accessibilityElements] : nil;
    if ([children isKindOfClass:NSArray.class]) {
        for (id child in children) {
            if ((NSInteger)out.count >= maxNodes) break;
            T3CollectUIKitElements(child, screenBounds, depth + 1, maxDepth, maxNodes, out, seenKeys);
        }
    }
}

static NSArray<NSDictionary<NSString *, id> *> * _Nullable T3CollectSelfUIKitElements(NSInteger maxDepth, NSInteger maxNodes) {
    __block NSArray<NSDictionary<NSString *, id> *> *result = nil;
    T3RunOnMainShortIfActive(0.15, ^{
        UIApplication *app = UIApplication.sharedApplication;
        NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
        for (UIScene *scene in app.connectedScenes) {
            if ([scene isKindOfClass:UIWindowScene.class]) {
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    if (!w.isHidden && w.alpha >= 0.01) {
                        [windows addObject:w];
                    }
                }
            }
        }
        if (windows.count == 0) return;
        CGRect bounds = T3CachedScreenBounds();
        NSMutableArray<NSDictionary<NSString *, id> *> *out = [NSMutableArray arrayWithCapacity:(NSUInteger)MIN(maxNodes, 128)];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (UIWindow *w in windows) {
            T3CollectUIKitElements(w, bounds, 0, maxDepth, maxNodes, out, seen);
        }
        result = [out copy];
    });
    return result;
}

+ (void)collectSnapshotElements:(id)node
                   screenBounds:(CGRect)screenBounds
                          depth:(NSInteger)depth
                       maxDepth:(NSInteger)maxDepth
                       maxNodes:(NSInteger)maxNodes
                            out:(NSMutableArray<NSDictionary<NSString *, id> *> *)out
                       seenKeys:(NSMutableSet<NSString *> *)seenKeys {
    if (!node || depth > maxDepth || (NSInteger)out.count >= maxNodes) return;

    NSNumber *typeNum = T3SafeKVC(node, @"elementType") ?: T3SafeKVC(node, @"XC_kAXXCAttributeElementType");
    NSUInteger rawType = typeNum ? typeNum.unsignedIntegerValue : 0;

    CGRect frame = CGRectZero;
    id frameObj = T3SafeKVC(node, @"frame") ?: T3SafeKVC(node, @"XC_kAXXCAttributeFrame");
    if ([frameObj isKindOfClass:NSValue.class]) {
        frame = [(NSValue *)frameObj CGRectValue];
    } else if ([frameObj isKindOfClass:NSDictionary.class]) {
        CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)frameObj, &frame);
    }

    BOOL onScreen = (frame.size.width >= 2.0 && frame.size.height >= 2.0 && CGRectIntersectsRect(frame, screenBounds));
    // Rows below the fold have a real frame, but the text inside them is not laid out yet and reports a placeholder
    // frame at the top of the list. Listing it would let a tap land there.
    if (!onScreen && frame.size.width >= 2.0 && frame.size.height >= 2.0) return;
    BOOL isContainerType = (rawType == 2 || rawType == 4 || rawType == 3 || rawType == 46 || rawType == 63 || rawType == 32);

    if (onScreen && !isContainerType) {
        NSString *label = T3TrimmedString(T3SafeKVC(node, @"label") ?: T3SafeKVC(node, @"XC_kAXXCAttributeLabel"), 80);
        if (label.length == 0) {
            label = T3TrimmedString(T3SafeKVC(node, @"title"), 80);
        }
        NSString *val = T3TrimmedString(T3SafeKVC(node, @"value") ?: T3SafeKVC(node, @"XC_kAXXCAttributeValue"), 80);
        if (val.length == 0) {
            val = T3TrimmedString(T3SafeKVC(node, @"placeholderValue") ?: T3SafeKVC(node, @"XC_kAXXCAttributePlaceholderValue"), 80);
        }
        NSString *ident = T3TrimmedString(T3SafeKVC(node, @"identifier") ?: T3SafeKVC(node, @"XC_kAXXCAttributeIdentifier"), 60);
        NSString *bestLabel = label.length > 0 ? label : (val.length > 0 ? val : ident);

        BOOL interactive = T3IsInteractiveElementType(rawType);
        NSNumber *enabledNum = T3SafeKVC(node, @"isEnabled") ?: T3SafeKVC(node, @"enabled") ?: T3SafeKVC(node, @"XC_kAXXCAttributeIsUserInteractionEnabled");
        BOOL enabled = enabledNum ? enabledNum.boolValue : YES;

        // Skip giant full-screen backdrop nodes without labels.
        BOOL isBackdrop = (frame.size.width >= screenBounds.size.width * 0.95 &&
                           frame.size.height >= screenBounds.size.height * 0.85 &&
                           bestLabel.length == 0);

        if (!isBackdrop && enabled && (interactive || bestLabel.length > 0)) {
            NSInteger rx = (NSInteger)llround(frame.origin.x);
            NSInteger ry = (NSInteger)llround(frame.origin.y);
            NSInteger rw = (NSInteger)llround(frame.size.width);
            NSInteger rh = (NSInteger)llround(frame.size.height);
            NSString *dedup = [NSString stringWithFormat:@"%ld,%ld,%ld,%ld|%@", (long)rx, (long)ry, (long)rw, (long)rh, bestLabel];
            if (![seenKeys containsObject:dedup]) {
                [seenKeys addObject:dedup];
                NSString *ref = [NSString stringWithFormat:@"e%lu", (unsigned long)(out.count + 1)];
                NSMutableDictionary<NSString *, id> *item = [@{
                    @"r": ref,
                    @"t": T3ShortElementType(rawType),
                    @"l": bestLabel,
                    @"c": @[ @(rx + rw / 2), @(ry + rh / 2) ],
                    @"b": @[ @(rx), @(ry), @(rw), @(rh) ],
                } mutableCopy];
                if (val.length > 0 && ![val isEqualToString:bestLabel]) {
                    item[@"v"] = val;
                }
                [out addObject:item];
            }
        }
    }

    NSArray *children = T3SafeKVC(node, @"children") ?: T3SafeKVC(node, @"XC_kAXXCAttributeChildren");
    if ([children isKindOfClass:NSArray.class] && children.count > 0 && depth < maxDepth && (NSInteger)out.count < maxNodes) {
        for (id child in children) {
            if ((NSInteger)out.count >= maxNodes) break;
            [self collectSnapshotElements:child
                             screenBounds:screenBounds
                                    depth:depth + 1
                                 maxDepth:maxDepth
                                 maxNodes:maxNodes
                                      out:out
                                 seenKeys:seenKeys];
        }
    }
}

+ (void)ensureAccessibilityLoadedWithTimeout:(NSTimeInterval)timeout
                                  completion:(T3AutoVoidCompletion)completion {
    [self ensureAccessibilityLoadedWithTimeout:timeout forceReload:NO completion:completion];
}

+ (void)ensureAccessibilityLoadedWithTimeout:(NSTimeInterval)timeout
                                 forceReload:(BOOL)forceReload
                                  completion:(T3AutoVoidCompletion)completion {
    if (forceReload) {
        T3InvalidateAccessibilityState(nil);
    } else {
        [gStateLock lock];
        BOOL alreadyLoaded = gAXLoaded;
        [gStateLock unlock];
        if (alreadyLoaded) {
            completion(nil);
            return;
        }
    }

    [gStateLock lock];
    id session = gRetainedSession;
    id proxy = gRetainedProxy;
    [gStateLock unlock];
    if (!proxy) {
        completion(T3MakeError(-60, @"No daemonProxy"));
        return;
    }
    BOOL canLoadSession = (session && [session respondsToSelector:@selector(loadAccessibilityWithTimeout:reply:)]);
    BOOL canLoadProxy = [proxy respondsToSelector:@selector(_XCT_loadAccessibilityWithTimeout:reply:)];
    if (!canLoadSession && !canLoadProxy) {
        [gStateLock lock];
        gAXLoaded = YES;
        [gStateLock unlock];
        completion(nil);
        return;
    }

    NSTimeInterval clamped = MAX(0.6, MIN(timeout, 5.0));
    NSLock *onceLock = [[NSLock alloc] init];
    __block BOOL finished = NO;
    T3AutoVoidCompletion finish = ^(NSError * _Nullable err) {
        [onceLock lock];
        BOOL go = !finished;
        finished = YES;
        [onceLock unlock];
        if (!go) return;
        completion(err);
    };

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(clamped * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        finish(T3MakeError(-61, @"loadAccessibility timeout"));
    });

    void (^doLoad)(void) = ^{
        void (^onLoadReply)(BOOL, NSError * _Nullable) = ^(BOOL loaded, NSError * _Nullable axErr) {
            if (axErr) {
                T3RecordDaemonError(axErr);
                finish(axErr);
                return;
            }
            if (loaded) {
                [gStateLock lock];
                gAXLoaded = YES;
                [gStateLock unlock];
                if ([proxy respondsToSelector:@selector(_XCT_setAXTimeout:reply:)]) {
                    [proxy _XCT_setAXTimeout:1.5 reply:^(NSError * _Nullable timeoutErr) {
                        (void)timeoutErr;
                    }];
                }
                @try {
                    Class devCls = NSClassFromString(@"XCUIDevice");
                    if (devCls && [devCls respondsToSelector:@selector(sharedDevice)]) {
                        id dev = [devCls sharedDevice];
                        id axClient = [dev respondsToSelector:@selector(accessibilityInterface)] ? [dev accessibilityInterface] : nil;
                        if (axClient && [axClient respondsToSelector:@selector(setAXTimeout:)]) {
                            [axClient setAXTimeout:1.5];
                        }
                    }
                } @catch (__unused NSException *ex) {}
            }
            finish(nil);
        };

        if (canLoadSession) {
            [session loadAccessibilityWithTimeout:clamped reply:onLoadReply];
        } else {
            [proxy _XCT_loadAccessibilityWithTimeout:clamped reply:onLoadReply];
        }
    };

    if (forceReload && session && [session respondsToSelector:@selector(unloadAccessibility:)]) {
        NSLock *unloadLock = [[NSLock alloc] init];
        __block BOOL unloadedDone = NO;
        void (^proceed)(void) = ^{
            [unloadLock lock];
            BOOL go = !unloadedDone;
            unloadedDone = YES;
            [unloadLock unlock];
            if (!go) return;
            doLoad();
        };
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            proceed();
        });
        [session unloadAccessibility:^(BOOL unloaded, NSError * _Nullable unloadErr) {
            (void)unloaded;
            (void)unloadErr;
            proceed();
        }];
        return;
    }

    doLoad();
}

+ (void)fetchAttributes:(NSArray<NSString *> *)attributes
             forElement:(id)element
                session:(id _Nullable)session
                  proxy:(id _Nullable)proxy
                timeout:(NSTimeInterval)timeout
             completion:(void (^)(NSDictionary * _Nullable attrs, NSError * _Nullable error))completion {
    NSLock *onceLock = [[NSLock alloc] init];
    __block BOOL finished = NO;
    void (^finish)(NSDictionary * _Nullable, NSError * _Nullable) = ^(NSDictionary * _Nullable dict, NSError * _Nullable err) {
        [onceLock lock];
        BOOL go = !finished;
        finished = YES;
        [onceLock unlock];
        if (!go) return;
        completion(dict, err);
    };

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0.5, timeout) * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        finish(nil, T3MakeError(-62, @"AX attributes fetch timeout"));
    });

    if (session && [session respondsToSelector:@selector(fetchAttributes:forElement:reply:)]) {
        [session fetchAttributes:attributes forElement:element reply:^(NSDictionary * _Nullable attrs, NSError * _Nullable err) {
            finish(attrs, err);
        }];
        return;
    }
    if (proxy && [proxy respondsToSelector:@selector(_XCT_fetchAttributes:forElement:reply:)]) {
        [proxy _XCT_fetchAttributes:attributes forElement:element reply:^(NSDictionary * _Nullable attrs, NSError * _Nullable err) {
            finish(attrs, err);
        }];
        return;
    }
    finish(nil, T3MakeError(-64, @"No fetchAttributes selector available"));
}

+ (void)fetchSnapshotForElement:(id)element
                     attributes:(NSArray<NSString *> *)attributes
                     parameters:(NSDictionary *)parameters
                        session:(id _Nullable)session
                          proxy:(id _Nullable)proxy
                        timeout:(NSTimeInterval)timeout
                     completion:(void (^)(id _Nullable snapshot, NSError * _Nullable error))completion {
    NSLock *onceLock = [[NSLock alloc] init];
    __block BOOL finished = NO;
    void (^finish)(id _Nullable, NSError * _Nullable) = ^(id _Nullable snap, NSError * _Nullable err) {
        [onceLock lock];
        BOOL go = !finished;
        finished = YES;
        [onceLock unlock];
        if (!go) return;
        completion(snap, err);
    };

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0.5, timeout) * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        finish(nil, T3MakeError(-63, @"Snapshot fetch timeout"));
    });

    void (^tryLegacyRequest)(NSError * _Nullable) = ^(NSError * _Nullable primaryErr) {
        if (session && [session respondsToSelector:@selector(requestSnapshotForElement:attributes:parameters:reply:)]) {
            [session requestSnapshotForElement:element attributes:attributes parameters:parameters reply:^(id _Nullable snap, NSError * _Nullable err) {
                if (snap || !err || T3IsAXRuntimeError(err)) {
                    finish(snap, err);
                    return;
                }
                if (session && [session respondsToSelector:@selector(snapshotForElement:attributes:parameters:reply:)]) {
                    [session snapshotForElement:element attributes:attributes parameters:parameters reply:^(id _Nullable s2, NSError * _Nullable e2) {
                        if (s2) {
                            finish(s2, nil);
                            return;
                        }
                        BOOL isStringAttrReject = e2 && [e2.localizedDescription containsString:@"requestSnapshotForElement"];
                        finish(nil, isStringAttrReject ? (err ?: primaryErr) : (e2 ?: err ?: primaryErr));
                    }];
                    return;
                }
                finish(nil, err ?: primaryErr);
            }];
            return;
        }
        if (proxy && [proxy respondsToSelector:@selector(_XCT_requestSnapshotForElement:attributes:parameters:reply:)]) {
            [proxy _XCT_requestSnapshotForElement:element attributes:attributes parameters:parameters reply:^(id _Nullable snap, NSError * _Nullable err) {
                finish(snap, err ?: primaryErr);
            }];
            return;
        }
        finish(nil, primaryErr ?: T3MakeError(-65, @"No snapshot selector available"));
    };

    if (session && [session respondsToSelector:@selector(fetchSnapshotForElement:attributes:parameters:reply:)]) {
        [session fetchSnapshotForElement:element attributes:attributes parameters:parameters reply:^(id _Nullable snap, NSError * _Nullable err) {
            if (snap || !err || T3IsAXRuntimeError(err)) {
                finish(snap, err);
                return;
            }
            // Older testmanagerd capability (<3) rejects fetchSnapshotForElement immediately -> fall back cleanly.
            tryLegacyRequest(err);
        }];
        return;
    }

    if (proxy && [proxy respondsToSelector:@selector(_XCT_fetchSnapshotForElement:attributes:parameters:reply:)]) {
        [proxy _XCT_fetchSnapshotForElement:element attributes:attributes parameters:parameters reply:^(id _Nullable snap, NSError * _Nullable err) {
            if (snap || !err || T3IsAXRuntimeError(err)) {
                finish(snap, err);
                return;
            }
            tryLegacyRequest(err);
        }];
        return;
    }

    tryLegacyRequest(nil);
}

+ (void)resolveSystemAppWithSession:(id _Nullable)session
                              proxy:(id _Nullable)proxy
                            timeout:(NSTimeInterval)timeout
                         completion:(void (^)(id _Nullable systemApp, NSError * _Nullable error))completion {
    [gStateLock lock];
    id cached = gCachedSystemApp;
    [gStateLock unlock];
    if (cached != nil) {
        completion(cached, nil);
        return;
    }

    Class axElemCls = NSClassFromString(@"XCAccessibilityElement");
    id deviceElem = (axElemCls && [axElemCls respondsToSelector:@selector(deviceElement)])
        ? [axElemCls deviceElement]
        : nil;
    if (!deviceElem) {
        completion(nil, T3MakeError(-68, @"XCAccessibilityElement.deviceElement unavailable"));
        return;
    }

    [self fetchAttributes:@[@"XC_kAXXCAttributeSystemAppApplication"]
               forElement:deviceElem
                  session:session
                    proxy:proxy
                  timeout:timeout
               completion:^(NSDictionary * _Nullable sysDict, NSError * _Nullable sysErr) {
        id systemApp = [sysDict isKindOfClass:NSDictionary.class]
            ? sysDict[@"XC_kAXXCAttributeSystemAppApplication"]
            : nil;
        if (systemApp) {
            [gStateLock lock];
            gCachedSystemApp = systemApp;
            [gStateLock unlock];
        }
        completion(systemApp, sysErr);
    }];
}

+ (void)fetchElementsWithTimeout:(NSTimeInterval)timeout
                        maxDepth:(NSInteger)maxDepth
                     maxChildren:(NSInteger)maxChildren
                        maxNodes:(NSInteger)maxNodes
                      completion:(T3AutoDictCompletion)completion {
    [self fetchElementsWithTimeout:timeout
                          maxDepth:maxDepth
                       maxChildren:maxChildren
                          maxNodes:maxNodes
                    allowAuthRetry:YES
                   allowAXRecovery:YES
                        completion:completion];
}

+ (void)fetchElementsWithTimeout:(NSTimeInterval)timeout
                        maxDepth:(NSInteger)maxDepth
                     maxChildren:(NSInteger)maxChildren
                        maxNodes:(NSInteger)maxNodes
                  allowAuthRetry:(BOOL)allowAuthRetry
                 allowAXRecovery:(BOOL)allowAXRecovery
                      completion:(T3AutoDictCompletion)completion {
    [gStateLock lock];
    id session = gRetainedSession;
    id proxy = gRetainedProxy;
    [gStateLock unlock];

    CGRect screenBounds = T3CachedScreenBounds();
    NSArray<NSNumber *> *ptsArr = @[
        @((NSInteger)llround(screenBounds.size.width)),
        @((NSInteger)llround(screenBounds.size.height)),
    ];

    if (!proxy) {
        completion(nil, T3MakeError(-60, @"No daemonProxy"));
        return;
    }

    NSTimeInterval budget = MAX(0.5, MIN(timeout, 6.0));
    NSInteger clampedDepth = MAX(2, MIN(maxDepth > 0 ? maxDepth : 10, 20));
    NSInteger clampedChildren = MAX(8, MIN(maxChildren > 0 ? maxChildren : 48, 128));
    NSInteger clampedNodes = MAX(10, MIN(maxNodes > 0 ? maxNodes : 120, 400));
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + budget;

    NSLock *onceLock = [[NSLock alloc] init];
    __block BOOL finished = NO;
    T3AutoDictCompletion finish = ^(NSDictionary<NSString *, id> * _Nullable result, NSError * _Nullable err) {
        [onceLock lock];
        BOOL go = !finished;
        finished = YES;
        [onceLock unlock];
        if (!go) return;
        completion(result, err);
    };
    // Names the daemon call we are waiting on, so a timeout says what stalled.
    __block NSString *stage = @"queue";
    NSMutableArray<NSString *> *trace = [NSMutableArray array];
    CFAbsoluteTime traceStart = CFAbsoluteTimeGetCurrent();
    void (^enter)(NSString *, NSError *) = ^(NSString *next, NSError *prevErr) {
        [onceLock lock];
        [trace addObject:[NSString stringWithFormat:@"%@@%dms%@", next,
                          (int)((CFAbsoluteTimeGetCurrent() - traceStart) * 1000.0),
                          prevErr ? [@" prevErr=" stringByAppendingString:T3FormatNSError(prevErr)] : @""]];
        stage = next;
        [onceLock unlock];
    };
    NSDictionary * (^failedResult)(NSError * _Nullable) = ^NSDictionary *(NSError * _Nullable err) {
        [onceLock lock];
        NSMutableDictionary<NSString *, id> *out = [@{
            @"pts": ptsArr, @"elements": @[], @"timedOut": @(YES),
            @"stalledAt": stage, @"trace": [trace copy],
        } mutableCopy];
        if (err) {
            out[@"axError"] = T3FormatNSError(err);
        }
        [onceLock unlock];
        return out;
    };
    BOOL (^disarmForRetry)(void) = ^BOOL(void) {
        [onceLock lock];
        BOOL go = !finished;
        finished = YES;
        [onceLock unlock];
        return go;
    };

    // Strict deadline — NEVER touch the main thread on timeout, ALWAYS return clean HTTP 200 JSON!
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(budget * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        finish(failedResult(nil), nil);
    });

    void (^maybeRetry41)(NSError * _Nullable, dispatch_block_t) = ^(NSError * _Nullable err, dispatch_block_t onNon41) {
        if (err && allowAuthRetry && T3IsNotAuthorizedError(err)) {
            if (!disarmForRetry()) return;
            T3RetryAfterEnableAutomationMode(err, ^{
                [self fetchElementsWithTimeout:timeout
                                      maxDepth:maxDepth
                                   maxChildren:maxChildren
                                      maxNodes:maxNodes
                                allowAuthRetry:NO
                               allowAXRecovery:allowAXRecovery
                                    completion:completion];
            }, ^(NSError *combinedError) {
                completion(nil, combinedError);
            });
            return;
        }
        if (err && T3IsNotAuthorizedError(err)) {
            T3RecordAuthFailure(err);
            finish(nil, err);
            return;
        }
        onNon41();
    };

    void (^maybeRecoverAX)(NSError * _Nullable, dispatch_block_t) = ^(NSError * _Nullable err, dispatch_block_t onNoRecovery) {
        if (err && T3ErrorMatchesAXReset(err)) {
            if (allowAXRecovery) {
                NSTimeInterval rem = deadline - CFAbsoluteTimeGetCurrent();
                if (rem >= 0.45 && disarmForRetry()) {
                    T3InvalidateAccessibilityState(@"axReset=retry");
                    [self ensureAccessibilityLoadedWithTimeout:MIN(rem * 0.5, 0.8)
                                                   forceReload:YES
                                                    completion:^(NSError * _Nullable reloadErr) {
                        (void)reloadErr;
                        NSTimeInterval retryBudget = MAX(0.6, deadline - CFAbsoluteTimeGetCurrent());
                        [self fetchElementsWithTimeout:retryBudget
                                              maxDepth:maxDepth
                                           maxChildren:maxChildren
                                              maxNodes:maxNodes
                                        allowAuthRetry:allowAuthRetry
                                       allowAXRecovery:NO
                                            completion:completion];
                    }];
                    return;
                }
            }
            // Drop stale AX/SpringBoard caches so subsequent requests reload cleanly.
            T3InvalidateAccessibilityState(nil);
        }
        onNoRecovery();
    };

    NSArray<NSString *> *attrs = T3SnapshotAttributesLean();
    NSDictionary *params = T3SnapshotParametersWithLimits(clampedDepth, clampedChildren);

    dispatch_async(gSourceQueue, ^{
        NSTimeInterval (^remaining)(NSTimeInterval) = ^NSTimeInterval(NSTimeInterval cap) {
            NSTimeInterval rem = deadline - CFAbsoluteTimeGetCurrent();
            return MAX(0.15, MIN(rem, cap));
        };

        enter(@"loadAccessibility", nil);
        [self ensureAccessibilityLoadedWithTimeout:remaining(0.8) completion:^(NSError * _Nullable axLoadErr) {
            maybeRetry41(axLoadErr, ^{
                enter(@"systemApp", axLoadErr);
                [self resolveSystemAppWithSession:session
                                            proxy:proxy
                                          timeout:remaining(0.6)
                                       completion:^(id _Nullable systemApp, NSError * _Nullable sysErr) {
                    maybeRetry41(sysErr, ^{
                        maybeRecoverAX(sysErr, ^{
                            if (!systemApp) {
                                finish(failedResult(sysErr), nil);
                                return;
                            }

                            enter(@"focusedApp", sysErr);
                            [self fetchAttributes:@[@"XC_kAXXCAttributeFocusedApplications"]
                                       forElement:systemApp
                                          session:session
                                            proxy:proxy
                                          timeout:remaining(0.5)
                                       completion:^(NSDictionary * _Nullable focusDict, NSError * _Nullable focusErr) {
                                maybeRetry41(focusErr, ^{
                                    maybeRecoverAX(focusErr, ^{
                                        NSArray *focused = [focusDict isKindOfClass:NSDictionary.class]
                                            ? focusDict[@"XC_kAXXCAttributeFocusedApplications"]
                                            : nil;
                                        id rootElem = ([focused isKindOfClass:NSArray.class] && focused.count > 0)
                                            ? focused.firstObject
                                            : systemApp;

                                        int rootPID = 0;
                                        if ([rootElem respondsToSelector:@selector(processIdentifier)]) {
                                            @try { rootPID = [rootElem processIdentifier]; } @catch (__unused NSException *ex) {}
                                        }
                                        if (rootPID > 0 && rootPID == (int)getpid()) {
                                            // Fast local UIKit walk when T3PhoneBridge itself is foregrounded (avoids self-AX deadlock).
                                            NSArray *selfElems = T3CollectSelfUIKitElements(clampedDepth, clampedNodes);
                                            if (selfElems != nil) {
                                                T3RecordAuthorizedOK();
                                                finish(@{
                                                    @"pts": ptsArr,
                                                    @"elements": selfElems,
                                                    @"timedOut": @(NO),
                                                }, nil);
                                                return;
                                            }
                                        }

                                        enter([NSString stringWithFormat:@"snapshot(pid %d%@)", rootPID,
                                               rootElem == systemApp ? @", system app" : @""], focusErr);
                                        [self fetchSnapshotForElement:rootElem
                                                           attributes:attrs
                                                           parameters:params
                                                              session:session
                                                                proxy:proxy
                                                              timeout:remaining(1.2)
                                                           completion:^(id _Nullable snapshot, NSError * _Nullable snapErr) {
                                            if (snapshot) {
                                                id rootSnap = T3UnwrapSnapshotRoot(snapshot);
                                                T3RecordAuthorizedOK();
                                                NSMutableArray<NSDictionary<NSString *, id> *> *out =
                                                    [NSMutableArray arrayWithCapacity:(NSUInteger)MIN(clampedNodes, 128)];
                                                NSMutableSet<NSString *> *seen = [NSMutableSet set];
                                                [self collectSnapshotElements:rootSnap
                                                                 screenBounds:screenBounds
                                                                        depth:0
                                                                     maxDepth:clampedDepth
                                                                     maxNodes:clampedNodes
                                                                          out:out
                                                                     seenKeys:seen];
                                                finish(@{
                                                    @"pts": ptsArr,
                                                    @"elements": out,
                                                    @"timedOut": @(NO),
                                                }, nil);
                                                return;
                                            }
                                            maybeRetry41(snapErr, ^{
                                                maybeRecoverAX(snapErr, ^{
                                                    if (snapErr) T3RecordDaemonError(snapErr);
                                                    // If foreground app timed out and we still have >=350ms, try SpringBoard root once.
                                                    NSTimeInterval rem = deadline - CFAbsoluteTimeGetCurrent();
                                                    if (rootElem != systemApp && rem >= 0.35) {
                                                        enter(@"systemSnapshot", snapErr);
                                                        [self fetchSnapshotForElement:systemApp
                                                                           attributes:attrs
                                                                           parameters:params
                                                                              session:session
                                                                                proxy:proxy
                                                                              timeout:rem
                                                                           completion:^(id _Nullable sbSnap, NSError * _Nullable sbErr) {
                                                            if (sbSnap) {
                                                                id rootSnap = T3UnwrapSnapshotRoot(sbSnap);
                                                                T3RecordAuthorizedOK();
                                                                NSMutableArray<NSDictionary<NSString *, id> *> *out =
                                                                    [NSMutableArray arrayWithCapacity:(NSUInteger)MIN(clampedNodes, 128)];
                                                                NSMutableSet<NSString *> *seen = [NSMutableSet set];
                                                                [self collectSnapshotElements:rootSnap
                                                                                 screenBounds:screenBounds
                                                                                        depth:0
                                                                                     maxDepth:clampedDepth
                                                                                     maxNodes:clampedNodes
                                                                                          out:out
                                                                                     seenKeys:seen];
                                                                finish(@{
                                                                    @"pts": ptsArr,
                                                                    @"elements": out,
                                                                    @"timedOut": @(NO),
                                                                }, nil);
                                                            } else {
                                                                maybeRecoverAX(sbErr, ^{
                                                                    if (sbErr) T3RecordDaemonError(sbErr);
                                                                    enter(@"systemSnapshotFailed", sbErr);
                                                                    finish(failedResult(sbErr ?: snapErr), nil);
                                                                });
                                                            }
                                                        }];
                                                        return;
                                                    }
                                                    enter(@"snapshotFailed", snapErr);
                                                    finish(failedResult(snapErr ?: focusErr), nil);
                                                });
                                            });
                                        }];
                                    });
                                });
                            }];
                        });
                    });
                }];
            });
        }];
    });
}

+ (void)fetchPageSourceXML:(T3AutoStringCompletion)completion {
    [self fetchPageSourceXMLAllowAuthRetry:YES allowAXRecovery:YES completion:completion];
}

+ (void)fetchPageSourceXMLAllowAuthRetry:(BOOL)allowAuthRetry
                         allowAXRecovery:(BOOL)allowAXRecovery
                              completion:(T3AutoStringCompletion)completion {
    [gStateLock lock];
    id session = gRetainedSession;
    id proxy = gRetainedProxy;
    [gStateLock unlock];

    if (!proxy) {
        completion(nil, T3MakeError(-60, @"No daemonProxy"));
        return;
    }

    // Hard 3.5s end-to-end ceiling and NEVER touch the main thread on timeout!
    NSLock *onceLock = [[NSLock alloc] init];
    __block BOOL finished = NO;
    T3AutoStringCompletion finish = ^(NSString * _Nullable xml, NSError * _Nullable err) {
        [onceLock lock];
        BOOL go = !finished;
        finished = YES;
        [onceLock unlock];
        if (!go) return;
        completion(xml, err);
    };
    BOOL (^disarmForRetry)(void) = ^BOOL(void) {
        [onceLock lock];
        BOOL go = !finished;
        finished = YES;
        [onceLock unlock];
        return go;
    };

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.5 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        finish(nil, T3MakeError(-66, @"Page source snapshot timed out after 3.5s"));
    });

    NSArray<NSString *> *attrs = T3SnapshotAttributes();
    NSDictionary *params = T3SnapshotParameters();

    void (^maybeRetry41)(NSError *, dispatch_block_t) = ^(NSError *err, dispatch_block_t onNon41) {
        if (err && allowAuthRetry && T3IsNotAuthorizedError(err)) {
            if (!disarmForRetry()) return;
            T3RetryAfterEnableAutomationMode(err, ^{
                [self fetchPageSourceXMLAllowAuthRetry:NO allowAXRecovery:allowAXRecovery completion:completion];
            }, ^(NSError *combinedError) {
                completion(nil, combinedError);
            });
            return;
        }
        onNon41();
    };

    void (^maybeRecoverAX)(NSError * _Nullable, dispatch_block_t) = ^(NSError * _Nullable err, dispatch_block_t onNoRecovery) {
        if (err && T3ErrorMatchesAXReset(err)) {
            if (allowAXRecovery && disarmForRetry()) {
                T3InvalidateAccessibilityState(@"axReset=retry");
                [self ensureAccessibilityLoadedWithTimeout:1.0
                                               forceReload:YES
                                                completion:^(NSError * _Nullable reloadErr) {
                    (void)reloadErr;
                    [self fetchPageSourceXMLAllowAuthRetry:allowAuthRetry
                                           allowAXRecovery:NO
                                                completion:completion];
                }];
                return;
            }
            T3InvalidateAccessibilityState(nil);
        }
        onNoRecovery();
    };

    void (^serializeAndFinish)(id) = ^(id snapshotObj) {
        id rootSnap = T3UnwrapSnapshotRoot(snapshotObj);
        T3RecordAuthorizedOK();
        NSMutableString *xml = [NSMutableString stringWithString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"];
        NSInteger nodeCount = 0;
        [self serializeSnapshotNode:rootSnap into:xml depth:0 nodeCount:&nodeCount];
        finish(xml, nil);
    };

    dispatch_async(gSourceQueue, ^{
        [self ensureAccessibilityLoadedWithTimeout:1.2 completion:^(NSError * _Nullable axLoadErr) {
            maybeRetry41(axLoadErr, ^{
                [self resolveSystemAppWithSession:session
                                            proxy:proxy
                                          timeout:1.0
                                       completion:^(id _Nullable systemApp, NSError * _Nullable sysErr) {
                    maybeRetry41(sysErr, ^{
                        maybeRecoverAX(sysErr, ^{
                            if (!systemApp) {
                                finish(nil, sysErr ?: T3MakeError(-68, @"System application AX element unavailable"));
                                return;
                            }

                            [self fetchAttributes:@[@"XC_kAXXCAttributeFocusedApplications"]
                                       forElement:systemApp
                                          session:session
                                            proxy:proxy
                                          timeout:0.8
                                       completion:^(NSDictionary * _Nullable focusDict, NSError * _Nullable focusErr) {
                                maybeRetry41(focusErr, ^{
                                    maybeRecoverAX(focusErr, ^{
                                        NSArray *focused = [focusDict isKindOfClass:NSDictionary.class]
                                            ? focusDict[@"XC_kAXXCAttributeFocusedApplications"]
                                            : nil;
                                        id rootElem = ([focused isKindOfClass:NSArray.class] && focused.count > 0)
                                            ? focused.firstObject
                                            : systemApp;

                                        int rootPID = 0;
                                        if ([rootElem respondsToSelector:@selector(processIdentifier)]) {
                                            @try { rootPID = [rootElem processIdentifier]; } @catch (__unused NSException *ex) {}
                                        }
                                        if (rootPID > 0 && rootPID == (int)getpid()) {
                                            NSString *selfXML = T3SerializeSelfUIHierarchyXML(NO);
                                            if (selfXML.length > 0) {
                                                T3RecordAuthorizedOK();
                                                finish(selfXML, nil);
                                                return;
                                            }
                                        }

                                        [self fetchSnapshotForElement:rootElem
                                                           attributes:attrs
                                                           parameters:params
                                                              session:session
                                                                proxy:proxy
                                                              timeout:2.2
                                                           completion:^(id _Nullable snapshot, NSError * _Nullable snapErr) {
                                            if (snapshot) {
                                                serializeAndFinish(snapshot);
                                                return;
                                            }
                                            maybeRetry41(snapErr, ^{
                                                maybeRecoverAX(snapErr, ^{
                                                    if (snapErr) T3RecordDaemonError(snapErr);
                                                    if (rootElem != systemApp) {
                                                        [self fetchSnapshotForElement:systemApp
                                                                           attributes:attrs
                                                                           parameters:params
                                                                              session:session
                                                                                proxy:proxy
                                                                              timeout:1.0
                                                                           completion:^(id _Nullable sbSnap, NSError * _Nullable sbErr) {
                                                            if (sbSnap) {
                                                                serializeAndFinish(sbSnap);
                                                            } else {
                                                                maybeRecoverAX(sbErr, ^{
                                                                    if (sbErr) T3RecordDaemonError(sbErr);
                                                                    finish(nil, sbErr ?: snapErr ?: T3MakeError(-66, @"Page source snapshot failed"));
                                                                });
                                                            }
                                                        }];
                                                        return;
                                                    }
                                                    finish(nil, snapErr ?: T3MakeError(-66, @"Page source snapshot failed"));
                                                });
                                            });
                                        }];
                                    });
                                });
                            }];
                        });
                    });
                }];
            });
        }];
    });
}

@end
