#import "HewnSparkleBridge.h"
#import <Sparkle/Sparkle.h>
#include <stdint.h>

extern int32_t hewn_compare_versions(const char * _Nullable lhs, const char * _Nullable rhs);

@interface HewnSemVerComparator : NSObject <SUVersionComparison>
@end

@implementation HewnSemVerComparator

- (NSComparisonResult)compareVersion:(NSString *)versionA toVersion:(NSString *)versionB
{
    int32_t result = hewn_compare_versions(versionA.UTF8String, versionB.UTF8String);
    if (result < 0) {
        return NSOrderedAscending;
    }
    if (result > 0) {
        return NSOrderedDescending;
    }
    return NSOrderedSame;
}

@end

@interface HewnSparkleBridge () <SPUUserDriver, SPUUpdaterDelegate>
@end

@implementation HewnSparkleBridge
{
    SPUUpdater *_updater;
    HewnSemVerComparator *_versionComparator;
    NSError *_startupError;
    void (^_Nullable _foundReply)(SPUUserUpdateChoice);
    void (^_Nullable _readyReply)(SPUUserUpdateChoice);
    void (^_Nullable _postponedInstallHandler)(void);
    void (^_Nullable _cancelCheck)(void);
    void (^_Nullable _cancelDownload)(void);
    BOOL _foundReplyInvoked;
    BOOL _readyReplyInvoked;
}

- (instancetype)initWithHostBundle:(NSBundle *)hostBundle
                 applicationBundle:(NSBundle *)applicationBundle
                          delegate:(id<HewnSparkleBridgeDelegate>)delegate
{
    self = [super init];
    if (self != nil) {
        _delegate = delegate;
        _versionComparator = [[HewnSemVerComparator alloc] init];
        _updater = [[SPUUpdater alloc] initWithHostBundle:hostBundle
                                        applicationBundle:applicationBundle
                                               userDriver:self
                                                 delegate:self];
        // Afterquill drives its own background schedule and never auto-installs.
        _updater.automaticallyChecksForUpdates = NO;
        _updater.automaticallyDownloadsUpdates = NO;
        _updater.sendsSystemProfile = NO;
        _updater.updateCheckInterval = 300;
    }
    return self;
}

- (BOOL)startUpdating
{
    if (_updater == nil) {
        return NO;
    }
    NSError *error = nil;
    BOOL started = [_updater startUpdater:&error];
    _startupError = error;
    return started;
}

- (BOOL)canCheckForUpdates
{
    return _updater.canCheckForUpdates;
}

- (NSError *)startupError
{
    return _startupError;
}

- (BOOL)checkForUpdates
{
    if (_updater == nil || !_updater.canCheckForUpdates) {
        return NO;
    }
    if (_foundReply != nil || _readyReply != nil || _postponedInstallHandler != nil
        || _cancelCheck != nil || _cancelDownload != nil) {
        return NO;
    }
    _foundReplyInvoked = NO;
    _readyReplyInvoked = NO;
    [_updater checkForUpdates];
    return YES;
}

- (void)confirmInstallFoundUpdate
{
    if (_foundReply == nil || _foundReplyInvoked) {
        return;
    }
    _foundReplyInvoked = YES;
    void (^reply)(SPUUserUpdateChoice) = _foundReply;
    _foundReply = nil;
    reply(SPUUserUpdateChoiceInstall);
}

- (void)dismissFoundUpdate
{
    if (_foundReply == nil || _foundReplyInvoked) {
        return;
    }
    _foundReplyInvoked = YES;
    void (^reply)(SPUUserUpdateChoice) = _foundReply;
    _foundReply = nil;
    reply(SPUUserUpdateChoiceDismiss);
}

- (void)confirmReadyInstall
{
    if (_readyReply == nil || _readyReplyInvoked) {
        return;
    }
    _readyReplyInvoked = YES;
    void (^reply)(SPUUserUpdateChoice) = _readyReply;
    _readyReply = nil;
    reply(SPUUserUpdateChoiceInstall);
}

- (void)skipReadyInstall
{
    if (_readyReply != nil && !_readyReplyInvoked) {
        _readyReplyInvoked = YES;
        void (^reply)(SPUUserUpdateChoice) = _readyReply;
        _readyReply = nil;
        // Skip cancels the staged installation now without skipping this version forever.
        reply(SPUUserUpdateChoiceSkip);
        return;
    }
    [self dismissFoundUpdate];
}

- (void)resumePostponedRelaunch
{
    void (^handler)(void) = _postponedInstallHandler;
    _postponedInstallHandler = nil;
    if (handler != nil) {
        handler();
    }
}

- (void)cancelActiveCheck
{
    void (^cancel)(void) = _cancelCheck;
    _cancelCheck = nil;
    if (cancel != nil) {
        cancel();
    }
}

- (void)cancelDownload
{
    void (^cancel)(void) = _cancelDownload;
    _cancelDownload = nil;
    if (cancel != nil) {
        cancel();
    }
}

#pragma mark - SPUUserDriver

- (void)showUpdatePermissionRequest:(SPUUpdatePermissionRequest *)request reply:(void (^)(SUUpdatePermissionResponse *))reply
{
    (void)request;
    SUUpdatePermissionResponse *response =
        [[SUUpdatePermissionResponse alloc] initWithAutomaticUpdateChecks:NO
                                                  automaticUpdateDownloading:@NO
                                                         sendSystemProfile:NO];
    reply(response);
}

- (void)showUserInitiatedUpdateCheckWithCancellation:(void (^)(void))cancellation
{
    _cancelCheck = [cancellation copy];
    [self.delegate didStartUpdateCheck];
}

- (void)showUpdateFoundWithAppcastItem:(SUAppcastItem *)appcastItem
                                 state:(SPUUserUpdateState *)state
                                 reply:(void (^)(SPUUserUpdateChoice))reply
{
    id<HewnSparkleBridgeDelegate> delegate = self.delegate;
    if (delegate == nil || ![delegate shouldAcceptUpdateVersion:appcastItem.versionString fileURL:appcastItem.fileURL]) {
        reply(SPUUserUpdateChoiceDismiss);
        if (delegate != nil) {
            NSError *error = [NSError errorWithDomain:@"dev.nullkind.hewn.updater"
                                                 code:2
                                             userInfo:@{
                NSLocalizedDescriptionKey: @"The update did not match the verified GitHub release asset.",
            }];
            [delegate didFailWithError:error];
        }
        return;
    }

    _foundReply = [reply copy];
    _readyReply = nil;
    _foundReplyInvoked = NO;
    _readyReplyInvoked = NO;

    if (state.stage == SPUUserUpdateStageNotDownloaded) {
        [self.delegate didFindUpdateVersion:appcastItem.versionString
                             displayVersion:appcastItem.displayVersionString];
    } else {
        // A downloaded/installing update may be resumed after relaunch; keep the reply
        // and only install it when the user explicitly chooses Restart.
        _readyReply = [reply copy];
        _foundReply = nil;
        [self.delegate didFinishPreparingUpdateForRestart];
    }
}

- (void)showUpdateReleaseNotesWithDownloadData:(SPUDownloadData *)downloadData
{
    (void)downloadData;
}

- (void)showUpdateReleaseNotesFailedToDownloadWithError:(NSError *)error
{
    (void)error;
}

- (void)showUpdateNotFoundWithError:(NSError *)error acknowledgement:(void (^)(void))acknowledgement
{
    [self.delegate didNotFindUpdateWithError:error];
    if (acknowledgement != nil) {
        acknowledgement();
    }
}

- (void)showUpdaterError:(NSError *)error acknowledgement:(void (^)(void))acknowledgement
{
    [self.delegate didFailWithError:error];
    if (acknowledgement != nil) {
        acknowledgement();
    }
}

- (void)showDownloadInitiatedWithCancellation:(void (^)(void))cancellation
{
    _cancelCheck = nil;
    _cancelDownload = [cancellation copy];
    [self.delegate didStartDownload];
}

- (void)showDownloadDidReceiveExpectedContentLength:(uint64_t)expectedContentLength
{
    [self.delegate didReceiveExpectedContentLength:expectedContentLength];
}

- (void)showDownloadDidReceiveDataOfLength:(uint64_t)length
{
    [self.delegate didReceiveDataOfLength:length];
}

- (void)showDownloadDidStartExtractingUpdate
{
    _cancelDownload = nil;
    [self.delegate didStartExtractingUpdate];
}

- (void)showExtractionReceivedProgress:(double)progress
{
    [self.delegate didReceiveExtractionProgress:progress];
}

- (void)showReadyToInstallAndRelaunch:(void (^)(SPUUserUpdateChoice))reply
{
    _foundReply = nil;
    _readyReply = [reply copy];
    _readyReplyInvoked = NO;
    [self.delegate didFinishPreparingUpdateForRestart];
}

- (void)showInstallingUpdateWithApplicationTerminated:(BOOL)applicationTerminated
                      retryTerminatingApplication:(void (^)(void))retryTerminatingApplication
{
    (void)retryTerminatingApplication;
    [self.delegate didStartInstallingApplicationTerminated:applicationTerminated];
}

- (void)showUpdateInstalledAndRelaunched:(BOOL)relaunched acknowledgement:(void (^)(void))acknowledgement
{
    [self.delegate didFinishInstallationRelaunched:relaunched];
    if (acknowledgement != nil) {
        acknowledgement();
    }
}

- (void)dismissUpdateInstallation
{
    _cancelCheck = nil;
    _cancelDownload = nil;
    _foundReply = nil;
    _readyReply = nil;
    _foundReplyInvoked = NO;
    _readyReplyInvoked = NO;
    _postponedInstallHandler = nil;
    [self.delegate didDismissInstallation];
}

- (void)showUpdateInFocus
{
    // Afterquill has no separate Sparkle window to focus.
}

#pragma mark - SPUUpdaterDelegate

- (nullable NSString *)feedURLStringForUpdater:(SPUUpdater *)updater
{
    (void)updater;
    return self.feedURLString;
}

- (NSSet<NSString *> *)allowedChannelsForUpdater:(SPUUpdater *)updater
{
    (void)updater;
    NSSet<NSString *> *channels = [self.delegate allowedChannels];
    return channels != nil ? channels : [NSSet set];
}

- (NSArray<NSDictionary<NSString *, NSString *> *> *)feedParametersForUpdater:(SPUUpdater *)updater sendingSystemProfile:(BOOL)sendingProfile
{
    (void)updater;
    (void)sendingProfile;
    return @[];
}

- (nullable NSArray<NSString *> *)allowedSystemProfileKeysForUpdater:(SPUUpdater *)updater
{
    (void)updater;
    return @[];
}

- (BOOL)updaterShouldPromptForPermissionToCheckForUpdates:(SPUUpdater *)updater
{
    (void)updater;
    return NO;
}

- (BOOL)updater:(SPUUpdater *)updater
    shouldProceedWithUpdate:(SUAppcastItem *)updateItem
              updateCheck:(SPUUpdateCheck)updateCheck
                    error:(NSError * _Nullable __autoreleasing *)error
{
    (void)updater;
    (void)updateCheck;
    id<HewnSparkleBridgeDelegate> delegate = self.delegate;
    if (delegate == nil || ![delegate shouldAcceptUpdateVersion:updateItem.versionString fileURL:updateItem.fileURL]) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"dev.nullkind.hewn.updater"
                                         code:1
                                     userInfo:@{
                NSLocalizedDescriptionKey: @"The update did not match the verified GitHub release asset.",
            }];
        }
        return NO;
    }
    return YES;
}

- (BOOL)updater:(SPUUpdater *)updater shouldDownloadReleaseNotesForUpdate:(SUAppcastItem *)updateItem
{
    (void)updater;
    (void)updateItem;
    return NO;
}

- (BOOL)updater:(SPUUpdater *)updater
    shouldPostponeRelaunchForUpdate:(SUAppcastItem *)updateItem
              untilInvokingBlock:(void (^)(void))installHandler
{
    (void)updater;
    (void)updateItem;
    id<HewnSparkleBridgeDelegate> delegate = self.delegate;
    if (delegate != nil && [delegate shouldPostponeRelaunch]) {
        _postponedInstallHandler = [installHandler copy];
        [delegate didPostponeRelaunch];
        return YES;
    }
    return NO;
}

- (BOOL)updaterShouldRelaunchApplication:(SPUUpdater *)updater
{
    (void)updater;
    id<HewnSparkleBridgeDelegate> delegate = self.delegate;
    if (delegate != nil) {
        return [delegate shouldRelaunchApplication];
    }
    return NO;
}

- (BOOL)updater:(SPUUpdater *)updater
    willInstallUpdateOnQuit:(SUAppcastItem *)item
    immediateInstallationBlock:(void (^)(void))immediateInstallHandler
{
    (void)updater;
    (void)item;
    (void)immediateInstallHandler;
    // Never install silently on quit; the user must press Restart.
    return NO;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-implementations"
- (nullable id<SUVersionComparison>)versionComparatorForUpdater:(SPUUpdater *)updater
{
    (void)updater;
    return _versionComparator;
}
#pragma clang diagnostic pop

@end
