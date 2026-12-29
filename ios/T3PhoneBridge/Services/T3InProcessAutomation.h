#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^T3AutoDataCompletion)(NSData * _Nullable data, NSError * _Nullable error);
typedef void (^T3AutoVoidCompletion)(NSError * _Nullable error);
typedef void (^T3AutoStringCompletion)(NSString * _Nullable text, NSError * _Nullable error);
typedef void (^T3AutoDictCompletion)(NSDictionary<NSString *, id> * _Nullable result, NSError * _Nullable error);

@interface T3InProcessAutomation : NSObject

+ (BOOL)isSessionOpen;
+ (BOOL)isSessionInvalidated;
+ (BOOL)isAuthorized;
+ (BOOL)hasProbedAuthorization;
+ (NSString *)lastAuthError;
+ (NSString *)lastAuthErrorDomain;
+ (NSInteger)lastAuthErrorCode;
+ (NSNumber * _Nullable)automationModeEnabled;
+ (NSNumber * _Nullable)automationModeRequiresAuthentication;
+ (int)currentPID;
+ (NSString *)sessionIdentifier;
+ (BOOL)enableAutomationMode:(NSError * _Nullable * _Nullable)error NS_SWIFT_NAME(enableAutomationMode());
+ (void)enableAutomationModeWithCompletion:(T3AutoVoidCompletion)completion NS_SWIFT_NAME(enableAutomationModeAsync(completion:));
+ (NSString *)lastStatusDetail;
+ (void)resetAuthorizationState;
+ (void)ensureSessionWithTimeout:(NSTimeInterval)timeout completion:(T3AutoVoidCompletion)completion;
+ (void)probeAuthorizationWithTimeout:(NSTimeInterval)timeout completion:(T3AutoVoidCompletion)completion;

/// Lock-free / zero-main-thread-wait screen metrics updated passively via UIKit notifications.
+ (CGSize)cachedScreenSizePoints;
+ (BOOL)cachedHasHomeIndicator;

+ (void)captureScreenshotPNG:(CGRect)rect completion:(T3AutoDataCompletion)completion;
+ (void)captureScreenshotJPEGWithMaxDim:(NSInteger)maxDim
                                quality:(CGFloat)quality
                             completion:(T3AutoDataCompletion)completion;
+ (void)synthesizeTapAtPoint:(CGPoint)point
                    duration:(NSTimeInterval)duration
                  completion:(T3AutoVoidCompletion)completion;
+ (void)synthesizeSwipeFrom:(CGPoint)fromPoint
                         to:(CGPoint)toPoint
                   duration:(NSTimeInterval)duration
                 completion:(T3AutoVoidCompletion)completion;
+ (void)performDeviceButtonPage:(NSUInteger)page
                          usage:(NSUInteger)usage
                       duration:(NSTimeInterval)duration
                     completion:(T3AutoVoidCompletion)completion;
+ (void)sendText:(NSString *)text
maximumFrequency:(NSUInteger)frequency
      completion:(T3AutoVoidCompletion)completion;
+ (void)launchAppWithBundleID:(NSString *)bundleID completion:(T3AutoVoidCompletion)completion;
+ (void)activateAppWithBundleID:(NSString *)bundleID completion:(T3AutoVoidCompletion)completion;
+ (void)openURL:(NSURL *)url
       bundleID:(NSString * _Nullable)bundleID
     completion:(T3AutoVoidCompletion)completion;
+ (void)fetchPageSourceXML:(T3AutoStringCompletion)completion;
+ (void)fetchElementsWithTimeout:(NSTimeInterval)timeout
                        maxDepth:(NSInteger)maxDepth
                     maxChildren:(NSInteger)maxChildren
                        maxNodes:(NSInteger)maxNodes
                      completion:(T3AutoDictCompletion)completion;

@end

NS_ASSUME_NONNULL_END
