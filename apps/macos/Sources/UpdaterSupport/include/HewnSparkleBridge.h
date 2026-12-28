#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class HewnSparkleBridge;

NS_SWIFT_UI_ACTOR
@protocol HewnSparkleBridgeDelegate <NSObject>

- (nullable NSString *)feedURLStringForUpdater
    NS_SWIFT_NAME(feedURLStringForUpdater());

- (BOOL)shouldAcceptUpdateVersion:(NSString *)version
                          fileURL:(nullable NSURL *)fileURL
    NS_SWIFT_NAME(shouldAcceptUpdate(version:fileURL:));

- (NSSet<NSString *> *)allowedChannels
    NS_SWIFT_NAME(allowedChannels());

- (void)didStartUpdateCheck
    NS_SWIFT_NAME(didStartUpdateCheck());

- (void)didFindUpdateVersion:(NSString *)version
              displayVersion:(nullable NSString *)displayVersion
    NS_SWIFT_NAME(didFindUpdate(version:displayVersion:));

- (void)didStartDownload
    NS_SWIFT_NAME(didStartDownload());

- (void)didReceiveExpectedContentLength:(uint64_t)expectedContentLength
    NS_SWIFT_NAME(didReceiveExpectedContentLength(_:));

- (void)didReceiveDataOfLength:(uint64_t)length
    NS_SWIFT_NAME(didReceiveDataOfLength(_:));

- (void)didStartExtractingUpdate
    NS_SWIFT_NAME(didStartExtractingUpdate());

- (void)didReceiveExtractionProgress:(double)progress
    NS_SWIFT_NAME(didReceiveExtractionProgress(_:));

- (void)didFinishPreparingUpdateForRestart
    NS_SWIFT_NAME(didFinishPreparingUpdateForRestart());

- (BOOL)shouldPostponeRelaunch
    NS_SWIFT_NAME(shouldPostponeRelaunch());

- (void)didPostponeRelaunch
    NS_SWIFT_NAME(didPostponeRelaunch());

- (BOOL)shouldRelaunchApplication
    NS_SWIFT_NAME(shouldRelaunchApplication());

- (void)didStartInstallingApplicationTerminated:(BOOL)terminated
    NS_SWIFT_NAME(didStartInstalling(applicationTerminated:));

- (void)didFinishInstallationRelaunched:(BOOL)relaunched
    NS_SWIFT_NAME(didFinishInstallation(relaunched:));

- (void)didFailWithError:(NSError *)error
    NS_SWIFT_NAME(didFail(error:));

- (void)didNotFindUpdateWithError:(NSError *)error
    NS_SWIFT_NAME(didNotFindUpdate(error:));

- (void)didDismissInstallation
    NS_SWIFT_NAME(didDismissInstallation());

@end

/// Thin Objective-C adapter around Sparkle 2's SPUUpdater, SPUUserDriver, and
/// SPUUpdaterDelegate. Keeping Sparkle interop in Objective-C avoids relying on
/// Swift's Objective-C async-protocol import names for completion-handler APIs.
NS_SWIFT_UI_ACTOR
@interface HewnSparkleBridge : NSObject

- (instancetype)init NS_UNAVAILABLE;

- (instancetype)initWithHostBundle:(NSBundle *)hostBundle
                 applicationBundle:(NSBundle *)applicationBundle
                          delegate:(id<HewnSparkleBridgeDelegate>)delegate
    NS_SWIFT_NAME(init(hostBundle:applicationBundle:delegate:));

@property (nonatomic, weak, nullable) id<HewnSparkleBridgeDelegate> delegate;
@property (nonatomic, copy, nullable) NSString *feedURLString;
@property (nonatomic, readonly) BOOL canCheckForUpdates;
@property (nonatomic, readonly, nullable) NSError *startupError;

- (BOOL)startUpdating
    NS_SWIFT_NAME(startUpdating());

- (void)checkForUpdates
    NS_SWIFT_NAME(checkForUpdates());

- (void)confirmInstallFoundUpdate
    NS_SWIFT_NAME(confirmInstallFoundUpdate());

- (void)dismissFoundUpdate
    NS_SWIFT_NAME(dismissFoundUpdate());

- (void)confirmReadyInstall
    NS_SWIFT_NAME(confirmReadyInstall());

- (void)skipReadyInstall
    NS_SWIFT_NAME(skipReadyInstall());

- (void)resumePostponedRelaunch
    NS_SWIFT_NAME(resumePostponedRelaunch());

- (void)cancelActiveCheck
    NS_SWIFT_NAME(cancelActiveCheck());

- (void)cancelDownload
    NS_SWIFT_NAME(cancelDownload());

@end

NS_ASSUME_NONNULL_END
