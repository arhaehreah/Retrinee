#if SG_DRIVER
#import "Core/SGCore.h"
#import "Core/SGTopController.h"
#import "Shared/Player/PlayerState.h"
#import "SGAutoMixPixieExports.h"
#import "RTLocalMixGate.h"
#import "SGLocalMixDebug.h"
#import "RTRAutoMixEngine.h"
#import <AVFoundation/AVFoundation.h>
#import <math.h>

static const NSUInteger kLocalMixLogLimit = 512 * 1024;
static dispatch_queue_t sg_localMixLogQueue;
static NSURL *sg_localMixLogURL;
static id sg_routeObserver, sg_interruptionObserver, sg_backgroundObserver, sg_inactiveObserver, sg_mediaResetObserver;
static BOOL sg_localMixObserving;

static BOOL debugEnabled(void) {
    return SGFlag(SGKeyLocalMixDebugEnabled, NO);
}

static dispatch_queue_t logQueue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sg_localMixLogQueue = dispatch_queue_create("retrine.automix.localmix.debug-log", DISPATCH_QUEUE_SERIAL);
    });
    return sg_localMixLogQueue;
}

static NSURL *logURL(NSError **error) {
    if (sg_localMixLogURL) return sg_localMixLogURL;
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *support = [manager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    if (!support) {
        if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileNoSuchFileError userInfo:nil];
        return nil;
    }
    NSURL *directory = [support URLByAppendingPathComponent:@"Retrine" isDirectory:YES];
    if (![manager createDirectoryAtURL:directory withIntermediateDirectories:YES
                            attributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication}
                                 error:error]) return nil;
    sg_localMixLogURL = [directory URLByAppendingPathComponent:@"LocalMixDebug.log"];
    return sg_localMixLogURL;
}

static NSData *boundedLog(NSData *data) {
    if (data.length <= kLocalMixLogLimit) return data;
    NSUInteger start = data.length - kLocalMixLogLimit / 2;
    const uint8_t *bytes = data.bytes;
    while (start < data.length && bytes[start] != '\n') ++start;
    if (start == data.length) return [NSData data];
    return [data subdataWithRange:NSMakeRange(start + 1, data.length - start - 1)];
}

static void appendLog(NSString *message) {
    dispatch_async(logQueue(), ^{
        NSError *error = nil;
        NSURL *url = logURL(&error);
        if (!url) {
            SGLog(@"localmix debug: cannot create log, code=%ld", (long)error.code);
            return;
        }
        static NSISO8601DateFormatter *formatter;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ formatter = [NSISO8601DateFormatter new]; });
        NSString *line = [NSString stringWithFormat:@"%@ %@\n", [formatter stringFromDate:NSDate.date], message];
        NSMutableData *data = [NSMutableData data];
        if ([NSFileManager.defaultManager fileExistsAtPath:url.path]) {
            NSData *existing = [NSData dataWithContentsOfURL:url options:0 error:&error];
            if (!existing) {
                SGLog(@"localmix debug: cannot read log, code=%ld", (long)error.code);
                return;
            }
            [data appendData:existing];
        }
        [data appendData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        NSData *limited = boundedLog(data);
        if (![limited writeToURL:url options:NSDataWritingAtomic error:&error])
            SGLog(@"localmix debug: cannot write log, code=%ld", (long)error.code);
    });
}

static NSArray<NSString *> *portTypes(NSArray<AVAudioSessionPortDescription *> *ports) {
    NSMutableArray<NSString *> *types = [NSMutableArray array];
    for (AVAudioSessionPortDescription *port in ports) {
        if (port.portType.length) [types addObject:port.portType];
    }
    return types;
}

static NSString *audioSessionSummary(void) {
    AVAudioSession *session = AVAudioSession.sharedInstance;
    AVAudioSessionRouteDescription *route = session.currentRoute;
    return [NSString stringWithFormat:@"category=%@ mode=%@ options=0x%llx inputs=%@ outputs=%@",
            session.category ?: @"unknown", session.mode ?: @"unknown",
            (unsigned long long)session.categoryOptions,
            [portTypes(route.inputs) componentsJoinedByString:@","],
            [portTypes(route.outputs) componentsJoinedByString:@","]];
}

static NSDictionary *trackIdentity(SPTPlayerTrack *track) {
    NSString *uri = SGURIString(track.URI);
    if (!uri.length) return nil;
    return @{@"uri": uri, @"uid": track.UID ?: @"", @"provider": track.provider ?: @""};
}

static BOOL isSpotifyTrack(SPTPlayerTrack *track) {
    NSString *uri = SGURIString(track.URI);
    return [uri hasPrefix:@"spotify:track:"];
}

static BOOL hasExport(SPTPlayerTrack *track, NSError **error) {
    if (!isSpotifyTrack(track)) return NO;
    NSURL *url = SGPixieExportURLForTrackURI(SGURIString(track.URI), error);
    return url != nil;
}

static double metadataDurationSeconds(SPTPlayerTrack *track) {
    id value = track.metadata[@"duration"];
    if (![value isKindOfClass:NSString.class] && ![value isKindOfClass:NSNumber.class]) return 0;
    NSScanner *scanner = [NSScanner scannerWithString:[value description]];
    scanner.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    double milliseconds = 0;
    if (![scanner scanDouble:&milliseconds] || !scanner.isAtEnd || !isfinite(milliseconds) || milliseconds <= 0) return 0;
    return milliseconds / 1000.0;
}

static NSArray<NSDictionary *> *queueIdentity(SPTPlayerState *state, BOOL *complete) {
    NSMutableArray<NSDictionary *> *identities = [NSMutableArray array];
    id future = state.future;
    if (![future isKindOfClass:NSArray.class] || [future count] > 200) {
        *complete = NO;
        return identities;
    }
    for (id item in future) {
        if (![item isKindOfClass:NSClassFromString(@"SPTPlayerTrack")]) {
            *complete = NO;
            return identities;
        }
        NSDictionary *identity = trackIdentity(item);
        if (!identity) {
            *complete = NO;
            return identities;
        }
        [identities addObject:identity];
    }
    *complete = YES;
    return identities;
}

static NSString *blockerNames(uint32_t blockers) {
    static const struct { uint32_t bit; const char *name; } names[] = {
        {RTLocalMixBlockedDebugOff, "debug-off"},
        {RTLocalMixBlockedDryRun, "dry-run"},
        {RTLocalMixBlockedRemotePlayback, "not-local"},
        {RTLocalMixBlockedBackground, "background"},
        {RTLocalMixBlockedUnknownRoute, "unknown-route"},
        {RTLocalMixBlockedUnverifiedAudioSession, "audio-session-unverified"},
        {RTLocalMixBlockedUnroutedControls, "transport-controls-unrouted"},
        {RTLocalMixBlockedUnprojectedNowPlaying, "now-playing-unprojected"},
        {RTLocalMixBlockedUnroutedLiveActivity, "live-activity-controls-unrouted"},
        {RTLocalMixBlockedUnprojectedQueue, "queue-unprojected"},
        {RTLocalMixBlockedUnroutedMiniPlayer, "mini-player-unrouted"},
        {RTLocalMixBlockedUnverifiedHandback, "handback-unverified"},
        {RTLocalMixBlockedIncompleteQueue, "queue-incomplete"},
        {RTLocalMixBlockedMissingExport, "export-missing"},
        {RTLocalMixBlockedRepeatEnabled, "repeat-enabled"},
        {RTLocalMixBlockedSleepTimer, "sleep-timer-active"},
        {RTLocalMixBlockedPlaybackEngineUnavailable, "playback-engine-unavailable"},
    };
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); ++i) {
        if (blockers & names[i].bit) [result addObject:[NSString stringWithUTF8String:names[i].name]];
    }
    return [result componentsJoinedByString:@","];
}

@interface SGLocalMixDebugObserver : NSObject <SGPlayerStateObserver>
@end

@implementation SGLocalMixDebugObserver {
    NSDictionary *_lastTrack;
    NSArray<NSDictionary *> *_lastQueue;
    BOOL _lastPlaying, _lastPaused, _lastLoading, _lastSleepTimer;
    double _lastPosition;
    NSDate *_lastTimestamp;
    BOOL _hasState;
}

- (void)resetState {
    _lastTrack = nil;
    _lastQueue = nil;
    _lastTimestamp = nil;
    _hasState = NO;
}

- (void)logState:(SPTPlayerState *)state reason:(NSString *)reason trackChanged:(BOOL)trackChanged {
    appendLog([NSString stringWithFormat:
        @"event=%@ trackChanged=%d playing=%d paused=%d loading=%d position=%.3f duration=%.3f sleepTimer=%d; audio %@",
        reason, trackChanged, state.isPlaying, state.isPaused, state.isLoading,
        state.position, state.duration, state.sleepTimer.type != 0, audioSessionSummary()]);
}

- (void)planDryRunForState:(SPTPlayerState *)state queueComplete:(BOOL)queueComplete {
    BOOL currentExport = NO;
    NSError *exportError = nil;
    if ([state.track isKindOfClass:NSClassFromString(@"SPTPlayerTrack")])
        currentExport = hasExport(state.track, &exportError);

    NSUInteger localFuture = 0;
    BOOL allFutureExports = queueComplete;
    NSArray *future = [state.future isKindOfClass:NSArray.class] ? state.future : @[];
    for (id item in future) {
        if (![item isKindOfClass:NSClassFromString(@"SPTPlayerTrack")] || !hasExport(item, NULL)) {
            allFutureExports = NO;
            break;
        }
        ++localFuture;
    }

    SPTPlayerOptions *options = state.options;
    BOOL repeatOff = !options.repeatingContext && !options.repeatingTrack;
    BOOL sleepTimerOff = state.sleepTimer.type == 0;
    AVAudioSessionRouteDescription *route = AVAudioSession.sharedInstance.currentRoute;
    RTLocalMixReadiness readiness = {
        .debugEnabled = debugEnabled(),
        .dryRun = SGFlag(SGKeyLocalMixDryRun, NO),
        .playbackLocal = SGPlayerPlaybackIsLocal(),
        .foreground = UIApplication.sharedApplication.applicationState == UIApplicationStateActive,
        .routeKnown = route.outputs.count > 0,
        .audioSessionVerified = false,
        .transportControlsRouted = false,
        .nowPlayingProjected = false,
        .liveActivityControlsRouted = false,
        .queueProjected = false,
        .miniPlayerControlsRouted = false,
        .handbackVerified = false,
        .queueComplete = queueComplete,
        .allTracksHaveExports = currentExport && (localFuture < future.count || allFutureExports),
        .repeatOff = repeatOff,
        .sleepTimerOff = sleepTimerOff,
        .playbackEngineAvailable = true,
    };
    uint32_t blockers = RTLocalMixBlockingReasons(readiness);
    appendLog([NSString stringWithFormat:
        @"event=dry-run runDetected=%d currentExport=%d localFuture=%lu futureCount=%lu queueComplete=%d blockers=%@",
        currentExport && localFuture > 0, currentExport, (unsigned long)localFuture,
        (unsigned long)future.count, queueComplete, blockerNames(blockers)]);
    if (exportError)
        appendLog([NSString stringWithFormat:@"event=error exportLookupFailed=1 code=%ld", (long)exportError.code]);

    if (!currentExport || !queueComplete || !repeatOff || !sleepTimerOff) return;
    double point = 0;
    double cumulative = state.duration;
    NSUInteger outgoingIndex = 0;
    for (id item in future) {
        if (![item isKindOfClass:NSClassFromString(@"SPTPlayerTrack")]) break;
        if (!hasExport(item, NULL)) {
            if (RTLocalMixHandoffPoint(cumulative, &point))
                appendLog([NSString stringWithFormat:
                    @"event=planned-handback trackIndex=%lu position=%.3f expectedSpotifyPosition=0.000 nextIsLocal=0",
                    (unsigned long)outgoingIndex, point]);
            return;
        }
        if (RTLocalMixHandoffPoint(cumulative, &point))
            appendLog([NSString stringWithFormat:@"event=planned-handoff trackIndex=%lu position=%.3f",
                       (unsigned long)outgoingIndex, point]);
        double duration = metadataDurationSeconds(item);
        if (duration <= 0) {
            appendLog(@"event=plan-incomplete reason=next-duration-unknown");
            return;
        }
        cumulative += duration;
        ++outgoingIndex;
    }
    if (future.count && RTLocalMixHandoffPoint(cumulative, &point))
        appendLog([NSString stringWithFormat:@"event=planned-run-end trackIndex=%lu position=%.3f queueExhausted=1",
                   (unsigned long)outgoingIndex, point]);
}

- (void)playerStateDidReport:(SPTPlayerState *)state {
    if (!debugEnabled()) return;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self playerStateDidReport:state]; });
        return;
    }
    BOOL queueComplete = NO;
    NSArray<NSDictionary *> *queue = queueIdentity(state, &queueComplete);
    NSDictionary *identity = [state.track isKindOfClass:NSClassFromString(@"SPTPlayerTrack")] ? trackIdentity(state.track) : nil;
    BOOL trackChanged = _hasState && ![_lastTrack isEqual:identity];
    BOOL queueChanged = _hasState && ![_lastQueue isEqual:queue];
    BOOL sleepTimer = state.sleepTimer.type != 0;
    BOOL stateChanged = !_hasState || trackChanged || state.isPlaying != _lastPlaying ||
        state.isPaused != _lastPaused || state.isLoading != _lastLoading ||
        sleepTimer != _lastSleepTimer;
    if (_hasState && !trackChanged && !state.isPaused && !_lastPaused &&
        state.timestamp && _lastTimestamp && !state.isLoading && !_lastLoading) {
        NSTimeInterval elapsed = [state.timestamp timeIntervalSinceDate:_lastTimestamp];
        double expected = _lastPosition + MAX(0, elapsed) * MAX(0, state.playbackSpeed);
        if (isfinite(expected) && fabs(state.position - expected) > 1.0) {
            appendLog([NSString stringWithFormat:
                @"event=position-discontinuity position=%.3f expected=%.3f delta=%.3f",
                state.position, expected, state.position - expected]);
            stateChanged = YES;
        }
    }
    if (stateChanged)
        [self logState:state reason:_hasState ? @"state-transition" : @"initial-state" trackChanged:trackChanged];
    if (queueChanged)
        appendLog([NSString stringWithFormat:@"event=queue-change futureCount=%lu complete=%d",
                   (unsigned long)queue.count, queueComplete]);
    BOOL experimentEngaged = SGLocalMixExperimentalObserveState(state);
    if ((stateChanged || queueChanged) && !experimentEngaged && SGFlag(SGKeyLocalMixDryRun, NO))
        [self planDryRunForState:state queueComplete:queueComplete];
    _lastTrack = identity;
    _lastQueue = queue;
    _lastPlaying = state.isPlaying;
    _lastPaused = state.isPaused;
    _lastLoading = state.isLoading;
    _lastSleepTimer = sleepTimer;
    _lastPosition = state.position;
    _lastTimestamp = state.timestamp;
    _hasState = YES;
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    (void)state;
}

@end

static SGLocalMixDebugObserver *observer(void) {
    static SGLocalMixDebugObserver *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [SGLocalMixDebugObserver new]; });
    return instance;
}

static void removeSystemObservers(void) {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (id token in @[sg_routeObserver ?: NSNull.null, sg_interruptionObserver ?: NSNull.null,
                       sg_backgroundObserver ?: NSNull.null, sg_inactiveObserver ?: NSNull.null,
                       sg_mediaResetObserver ?: NSNull.null]) {
        if (token != NSNull.null) [center removeObserver:token];
    }
    sg_routeObserver = sg_interruptionObserver = sg_backgroundObserver = sg_inactiveObserver = sg_mediaResetObserver = nil;
}

static void installSystemObservers(void) {
    if (sg_localMixObserving) return;
    sg_localMixObserving = YES;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    void (^record)(NSNotification *, NSString *) = ^(NSNotification *note, NSString *event) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!debugEnabled()) return;
            NSString *detail = @"";
            if ([note.name isEqual:AVAudioSessionInterruptionNotification]) {
                AVAudioSessionInterruptionType type = [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
                detail = [NSString stringWithFormat:@" type=%lu", (unsigned long)type];
                SGLocalMixExperimentalHandleSystemEvent(event, type == AVAudioSessionInterruptionTypeBegan);
            } else if ([note.name isEqual:AVAudioSessionRouteChangeNotification]) {
                AVAudioSessionRouteChangeReason reason = [note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
                detail = [NSString stringWithFormat:@" reason=%lu", (unsigned long)reason];
                SGLocalMixExperimentalHandleSystemEvent(event, NO);
            } else if ([note.name isEqual:AVAudioSessionMediaServicesWereResetNotification]) {
                SGLocalMixExperimentalHandleSystemEvent(@"engine-configuration-change", NO);
            }
            appendLog([NSString stringWithFormat:@"event=%@%@; audio %@", event, detail, audioSessionSummary()]);
        });
    };
    sg_routeObserver = [center addObserverForName:AVAudioSessionRouteChangeNotification object:nil queue:nil
        usingBlock:^(NSNotification *note) { record(note, @"route-change"); }];
    sg_interruptionObserver = [center addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:nil
        usingBlock:^(NSNotification *note) { record(note, @"interruption"); }];
    sg_backgroundObserver = [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil
        usingBlock:^(NSNotification *note) { record(note, @"background"); }];
    sg_inactiveObserver = [center addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil
        usingBlock:^(NSNotification *note) { record(note, @"will-resign-active"); }];
    sg_mediaResetObserver = [center addObserverForName:AVAudioSessionMediaServicesWereResetNotification object:nil queue:nil
        usingBlock:^(NSNotification *note) { record(note, @"media-services-reset"); }];
}

void SGLocalMixDebugSetEnabled(BOOL enabled) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (enabled) {
            RTRAutoMixEngineSetEnabled(SGFlag(SGKeyRTRAutoMixEnabled, NO));
            SGAddPlayerStateObserver(observer());
            installSystemObservers();
            appendLog([NSString stringWithFormat:@"event=debug-enabled dryRun=%d; audio %@",
                       SGFlag(SGKeyLocalMixDryRun, NO), audioSessionSummary()]);
            SPTPlayerState *state = SGPlayerState();
            if (state) [observer() playerStateDidReport:state];
        } else {
            RTRAutoMixEngineSetEnabled(NO);
            SGLocalMixExperimentalStopForDebugDisable();
            removeSystemObservers();
            sg_localMixObserving = NO;
            [observer() resetState];
            appendLog(@"event=debug-disabled");
        }
    });
}

void SGLocalMixDebugInitialize(void) {
    if (debugEnabled()) {
        SGLocalMixExperimentalResetOnLaunch();
        SGLocalMixDebugSetEnabled(YES);
    }
}

void SGLocalMixDebugLogEvent(NSString *event) {
    appendLog([NSString stringWithFormat:@"%@; audio %@", event, audioSessionSummary()]);
}

void SGLocalMixDebugShareLog(void) {
    dispatch_async(logQueue(), ^{
        NSError *error = nil;
        NSURL *url = logURL(&error);
        BOOL exists = url && [NSFileManager.defaultManager fileExistsAtPath:url.path];
        dispatch_async(dispatch_get_main_queue(), ^{
            UIWindow *window = SGAppWindow();
            UIViewController *presenter = SGTopControllerInWindow(window, nil, nil);
            if (!presenter || presenter.presentedViewController) {
                SGLog(@"localmix debug: cannot present log share sheet");
                return;
            }
            if (!exists) {
                SGLog(@"localmix debug: no log file to share, code=%ld", (long)error.code);
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:SGL(@"settings.automix.localmix.share.empty.title", @"No debug log")
                    message:SGL(@"settings.automix.localmix.share.empty.message", @"Enable Local Mix debug and reproduce the diagnostic first.")
                    preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:SGL(@"common.ok", @"OK") style:UIAlertActionStyleDefault handler:nil]];
                [presenter presentViewController:alert animated:YES completion:nil];
                return;
            }
            UIActivityViewController *sheet = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
            UIPopoverPresentationController *popover = sheet.popoverPresentationController;
            popover.sourceView = presenter.view;
            popover.sourceRect = CGRectMake(CGRectGetMidX(presenter.view.bounds), CGRectGetMidY(presenter.view.bounds), 1, 1);
            [presenter presentViewController:sheet animated:YES completion:nil];
        });
    });
}
#endif
