#if SG_DRIVER
#import "Core/SGCore.h"
#import "Core/SGTopController.h"
#import "Shared/Player/PlayerState.h"
#import "SGAutoMixPixieExports.h"
#import "RTLocalMixGate.h"
#import "SGLocalMixDebug.h"
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <math.h>
#import <stdatomic.h>
#import <stdint.h>

static const NSUInteger kRunTrackCount = 3;
static const NSTimeInterval kPollInterval = 0.1;
static const NSTimeInterval kWatchdogInterval = 2.0;
static _Atomic uint64_t sg_callbackEpoch;
static _Atomic uint64_t sg_callbackState;

typedef NS_ENUM(NSUInteger, SGLocalMixPhase) {
    SGLocalMixPhaseIdle,
    SGLocalMixPhasePreparing,
    SGLocalMixPhasePausingSpotify,
    SGLocalMixPhasePlaying,
    SGLocalMixPhaseHandingBack,
};

typedef NS_ENUM(NSUInteger, SGLocalMixRemoteAction) {
    SGLocalMixRemotePlay,
    SGLocalMixRemotePause,
    SGLocalMixRemoteNext,
    SGLocalMixRemotePrevious,
    SGLocalMixRemoteSeek,
};

@interface SGLocalMixPreparedTrack : NSObject
@property (nonatomic, strong) SPTPlayerTrack *track;
@property (nonatomic, strong) NSURL *url;
@property (nonatomic, strong) AVAudioFile *file;
@property (nonatomic) double duration;
@property (nonatomic) AVAudioFramePosition scheduledStartFrame;
@property (nonatomic) AVAudioFrameCount scheduledFrameCount;
@end
@implementation SGLocalMixPreparedTrack
@end

@interface SGLocalMixCommandRegistration : NSObject
@property (nonatomic, strong) MPRemoteCommand *command;
@property (nonatomic, strong) id target;
@property (nonatomic) BOOL wasEnabled;
@end
@implementation SGLocalMixCommandRegistration
@end

static NSString *trackURI(SPTPlayerTrack *track) {
    NSString *uri = SGURIString(track.URI);
    return [uri hasPrefix:@"spotify:track:"] ? uri : nil;
}

static NSDictionary<NSString *, NSString *> *trackIdentity(SPTPlayerTrack *track) {
    NSString *uri = trackURI(track);
    if (!uri.length) return nil;
    return @{@"uri": uri, @"uid": track.UID ?: @"", @"provider": track.provider ?: @""};
}

static NSArray<NSDictionary<NSString *, NSString *> *> *futureIdentities(SPTPlayerState *state, BOOL *complete) {
    id future = state.future;
    if (![future isKindOfClass:NSArray.class] || [future count] > 200) {
        *complete = NO;
        return nil;
    }
    NSMutableArray *identities = [NSMutableArray arrayWithCapacity:[future count]];
    for (id item in future) {
        if (![item isKindOfClass:NSClassFromString(@"SPTPlayerTrack")]) {
            *complete = NO;
            return nil;
        }
        NSDictionary *identity = trackIdentity(item);
        if (!identity) {
            *complete = NO;
            return nil;
        }
        [identities addObject:identity];
    }
    *complete = YES;
    return identities;
}

static BOOL sameProcessingFormat(AVAudioFormat *left, AVAudioFormat *right) {
    return left && right && left.sampleRate == right.sampleRate &&
        left.channelCount == right.channelCount && left.commonFormat == right.commonFormat &&
        left.isInterleaved == right.isInterleaved;
}

static NSString *exitName(RTLocalMixExitReason reason) {
    switch (reason) {
        case RTLocalMixExitPause: return @"pause";
        case RTLocalMixExitNext: return @"next";
        case RTLocalMixExitPrevious: return @"previous";
        case RTLocalMixExitSeek: return @"seek";
        case RTLocalMixExitRunEnd: return @"run-end";
        case RTLocalMixExitError: return @"error";
        case RTLocalMixExitNonLocalNext: return @"nonlocal-next";
        case RTLocalMixExitQueueChanged: return @"queue-change";
        case RTLocalMixExitRouteChanged: return @"route-change";
        case RTLocalMixExitInterruption: return @"interruption";
        case RTLocalMixExitWatchdog: return @"watchdog";
    }
    return @"unknown";
}

@interface SGLocalMixExperimental : NSObject
@property (nonatomic) SGLocalMixPhase phase;
@property (nonatomic) BOOL forceRequested;
@property (nonatomic) BOOL originalPlaying;
@property (nonatomic) BOOL seekIssued;
@property (nonatomic) BOOL resumeIssued;
@property (nonatomic) BOOL watchdogHasSample;
@property (nonatomic) uint64_t attemptSerial;
@property (nonatomic) uint64_t callbackRunEpoch;
@property (nonatomic) NSUInteger currentIndex;
@property (nonatomic) NSUInteger handbackPolls;
@property (nonatomic) int64_t lastNodeSample;
@property (nonatomic, copy) NSArray<NSNumber *> *timelineStartFrames;
@property (nonatomic) double parkedPosition;
@property (nonatomic) double trackStartPosition;
@property (nonatomic) CFTimeInterval phaseDeadline;
@property (nonatomic) CFTimeInterval trackStartHostTime;
@property (nonatomic) CFTimeInterval lastWatchdogTime;
@property (nonatomic) CFTimeInterval lastNowPlayingUpdate;
@property (nonatomic) CFTimeInterval lastSpotifyPauseRequest;
@property (nonatomic) double lastWatchdogPosition;
@property (nonatomic, strong) id spotifyPlayer;
@property (nonatomic, strong) SPTPlayerTrack *entryTrack;
@property (nonatomic, strong) SPTPlayerTrack *afterRunTrack;
@property (nonatomic, strong) SPTPlayerTrack *previousTrack;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *entryIdentity;
@property (nonatomic, copy) NSString *entryContextURI;
@property (nonatomic) BOOL entryShufflingContext;
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, NSString *> *> *entryFutureIdentities;
@property (nonatomic, copy) NSArray<SGLocalMixPreparedTrack *> *preparedTracks;
@property (nonatomic, copy) NSDictionary *savedNowPlayingInfo;
@property (nonatomic, strong) AVAudioEngine *engine;
@property (nonatomic, strong) AVAudioPlayerNode *playerNode;
@property (nonatomic, strong) id engineConfigObserver;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) UILabel *localBadge;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *handbackIdentity;
@property (nonatomic, strong) SPTPlayerTrack *handbackTrack;
@property (nonatomic) RTLocalMixHandbackPlan handbackPlan;
@property (nonatomic) RTLocalMixExitReason handbackReason;
@property (nonatomic, strong) NSMutableArray<SGLocalMixCommandRegistration *> *remoteRegistrations;
- (void)handleSystemEvent:(NSString *)event interruptionBegan:(BOOL)interruptionBegan;
@end

@implementation SGLocalMixExperimental

- (BOOL)engaged {
    return self.phase != SGLocalMixPhaseIdle;
}

- (void)log:(NSString *)event {
    SGLocalMixDebugLogEvent(event);
}

- (void)resetForcePreference {
    if (SGFlag(SGKeyLocalMixForceEnter, NO)) SGSetEnabled(SGKeyLocalMixForceEnter, NO);
    self.forceRequested = NO;
}

- (BOOL)routeKnown {
    return AVAudioSession.sharedInstance.currentRoute.outputs.count > 0;
}

- (BOOL)stateHasStableQueue:(SPTPlayerState *)state {
    BOOL complete = NO;
    NSArray *identities = futureIdentities(state, &complete);
    NSString *contextURI = SGURIString(state.contextURI) ?: @"";
    return complete && state.options &&
        state.options.shufflingContext == self.entryShufflingContext &&
        [contextURI isEqualToString:self.entryContextURI] &&
        [identities isEqual:self.entryFutureIdentities];
}

- (BOOL)stateIsParkedSpotify:(SPTPlayerState *)state {
    if (!state || SGPlayer() != self.spotifyPlayer || !SGPlayerPlaybackIsLocal() ||
        ![trackIdentity(state.track) isEqual:self.entryIdentity] ||
        !state.isPaused || state.isPlaying || state.isLoading || ![self stateHasStableQueue:state] ||
        state.sleepTimer.type != 0 || !state.options ||
        state.options.repeatingContext || state.options.repeatingTrack) return NO;
    double position = state.positionAsOfTimestamp;
    return isfinite(position) && fabs(position - self.parkedPosition) <= 1.5;
}

- (void)startTimer {
    if (self.timer) return;
    self.timer = [NSTimer timerWithTimeInterval:kPollInterval target:self
        selector:@selector(tick:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
}

- (void)invalidateTimer {
    [self.timer invalidate];
    self.timer = nil;
}

- (void)finishAttemptWithoutPlayback:(NSString *)reason {
    [self log:[NSString stringWithFormat:@"event=force-enter-refused reason=%@", reason]];
    [self invalidateTimer];
    self.phase = SGLocalMixPhaseIdle;
    self.preparedTracks = nil;
    [self resetForcePreference];
}

- (NSString *)entryRefusalForState:(SPTPlayerState *)state queueComplete:(BOOL)queueComplete {
    if (!state || !self.spotifyPlayer || SGPlayer() != self.spotifyPlayer) return @"player-unavailable";
    if (!SGPlayerPlaybackIsLocal()) return @"spotify-not-local";
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return @"not-foreground";
    if (![self routeKnown]) return @"no-output-route";
    if (!state.isPlaying || state.isPaused || state.isLoading) return @"spotify-not-playing";
    if (!queueComplete || state.future.count < kRunTrackCount - 1) return @"queue-incomplete";
    if (!state.options) return @"playback-options-unknown";
    if (state.options.repeatingContext || state.options.repeatingTrack) return @"repeat-enabled";
    if (state.sleepTimer.type != 0) return @"sleep-timer-active";
    if (!trackIdentity(state.track)) return @"current-track-not-spotify-track";
    return nil;
}

- (void)attemptEntry {
    if (!self.forceRequested || self.phase != SGLocalMixPhaseIdle ||
        !SGFlag(SGKeyLocalMixDebugEnabled, NO)) return;
    if (SGFlag(SGKeyLocalMixDryRun, NO)) {
        [self finishAttemptWithoutPlayback:@"dry-run-enabled"];
        return;
    }

    self.spotifyPlayer = SGPlayer();
    SPTPlayerState *state = SGPlayerState();
    BOOL queueComplete = NO;
    NSArray<NSDictionary<NSString *, NSString *> *> *identities = futureIdentities(state, &queueComplete);
    NSString *refusal = [self entryRefusalForState:state queueComplete:queueComplete];
    if (refusal) {
        [self finishAttemptWithoutPlayback:refusal];
        return;
    }
    if (!identities || identities.count < kRunTrackCount - 1) {
        [self finishAttemptWithoutPlayback:@"three-track-run-unavailable"];
        return;
    }

    NSMutableArray<SPTPlayerTrack *> *tracks = [NSMutableArray arrayWithCapacity:kRunTrackCount];
    [tracks addObject:state.track];
    [tracks addObjectsFromArray:[state.future subarrayWithRange:NSMakeRange(0, kRunTrackCount - 1)]];
    for (SPTPlayerTrack *track in tracks) {
        if (!trackIdentity(track)) {
            [self finishAttemptWithoutPlayback:@"run-contains-non-track"];
            return;
        }
    }

    self.entryTrack = state.track;
    self.entryIdentity = trackIdentity(state.track);
    self.entryContextURI = SGURIString(state.contextURI) ?: @"";
    self.entryShufflingContext = state.options.shufflingContext;
    self.entryFutureIdentities = identities;
    self.afterRunTrack = state.future.count > kRunTrackCount - 1
        ? state.future[kRunTrackCount - 1] : nil;
    id previous = [state.reverse isKindOfClass:NSArray.class] ? [state.reverse lastObject] : nil;
    self.previousTrack = [previous isKindOfClass:NSClassFromString(@"SPTPlayerTrack")] ? previous : nil;
    self.originalPlaying = state.isPlaying && !state.isPaused;
    self.savedNowPlayingInfo = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
    self.phase = SGLocalMixPhasePreparing;
    uint64_t serial = ++self.attemptSerial;
    [self log:@"event=force-enter-preflight runTrackCount=3 spotifyBeforePlaying=1 spotifyBeforePaused=0"];

    NSMutableArray<NSDictionary *> *requests = [NSMutableArray arrayWithCapacity:tracks.count];
    for (SPTPlayerTrack *track in tracks) {
        [requests addObject:@{@"track": track, @"uri": trackURI(track)}];
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray<SGLocalMixPreparedTrack *> *prepared = [NSMutableArray arrayWithCapacity:requests.count];
        NSError *failure = nil;
        BOOL formatsCompatible = YES;
        AVAudioFormat *firstFormat = nil;
        for (NSDictionary *request in requests) {
            NSURL *url = SGPixieExportURLForTrackURI(request[@"uri"], &failure);
            if (!url) break;
            AVAudioFile *file = [[AVAudioFile alloc] initForReading:url error:&failure];
            AVAudioFormat *format = file.processingFormat;
            double rate = format.sampleRate;
            if (!file || !isfinite(rate) || rate <= 0 || !format.channelCount ||
                file.length <= 0 || (uint64_t)file.length > UINT32_MAX) {
                if (!failure) failure = [NSError errorWithDomain:@"Retrine.LocalMix" code:1 userInfo:nil];
                break;
            }
            if (!firstFormat) firstFormat = format;
            else if (!sameProcessingFormat(firstFormat, format)) formatsCompatible = NO;
            SGLocalMixPreparedTrack *item = [SGLocalMixPreparedTrack new];
            item.track = request[@"track"];
            item.url = url;
            item.file = file;
            item.duration = (double)file.length / rate;
            [prepared addObject:item];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (serial != self.attemptSerial || self.phase != SGLocalMixPhasePreparing ||
                !self.forceRequested) return;
            if (failure || prepared.count != kRunTrackCount) {
                [self log:[NSString stringWithFormat:@"event=error stage=pixie-preflight code=%ld",
                           (long)failure.code]];
                [self finishAttemptWithoutPlayback:@"pixie-export-or-decode-failed"];
                return;
            }
            SPTPlayerState *latest = SGPlayerState();
            if (SGPlayer() != self.spotifyPlayer || ![self stateHasStableQueue:latest] ||
                ![trackIdentity(latest.track) isEqual:self.entryIdentity]) {
                [self finishAttemptWithoutPlayback:@"spotify-track-or-queue-changed-during-preflight"];
                return;
            }
            RTLocalMixExperimentReadiness readiness = {
                .forceEnabled = self.forceRequested,
                .dryRun = SGFlag(SGKeyLocalMixDryRun, NO),
                .playbackLocal = SGPlayerPlaybackIsLocal(),
                .spotifyPlaying = latest.isPlaying && !latest.isPaused && !latest.isLoading,
                .foreground = UIApplication.sharedApplication.applicationState == UIApplicationStateActive,
                .routeKnown = [self routeKnown],
                .queueStable = latestQueueComplete,
                .repeatOff = latest.options && !latest.options.repeatingContext && !latest.options.repeatingTrack,
                .sleepTimerOff = latest.sleepTimer.type == 0,
                .allRunTracksLocalAndExported = prepared.count == kRunTrackCount,
                .allRunTracksFormatCompatible = formatsCompatible,
                .audioSessionVerified = false,
                .remoteControlsVerified = false,
                .spotifyHandbackVerified = false,
                .runTrackCount = prepared.count,
                .startPositionSeconds = latest.position,
                .currentTrackDurationSeconds = prepared.firstObject.duration,
            };
            if (!RTLocalMixExperimentMayEnter(readiness)) {
                [self finishAttemptWithoutPlayback:formatsCompatible
                    ? @"hard-safety-check-failed" : @"run-source-formats-differ"];
                return;
            }
            self.preparedTracks = prepared;
            self.phase = SGLocalMixPhasePausingSpotify;
            self.parkedPosition = latest.position;
            self.phaseDeadline = CACurrentMediaTime() + kWatchdogInterval;
            [self log:[NSString stringWithFormat:
                @"event=spotify-pause-request spotifyBeforePlaying=%d spotifyBeforePaused=%d runTrackCount=%lu",
                latest.isPlaying, latest.isPaused, (unsigned long)prepared.count]];
            [(id<SPTPlayer>)self.spotifyPlayer pause:nil];
            [self startTimer];
            [self tick:nil];
        });
    });
}

- (BOOL)spotifyQueueStillMatches:(SPTPlayerState *)state {
    return [self stateHasStableQueue:state];
}

- (void)beginEngineAtPosition:(double)position {
    if (self.phase != SGLocalMixPhasePausingSpotify || !self.preparedTracks.count) return;
    SGLocalMixPreparedTrack *first = self.preparedTracks.firstObject;
    double rate = first.file.processingFormat.sampleRate;
    if (!isfinite(position) || position < 0 || position >= first.duration ||
        !isfinite(rate) || rate <= 0) {
        [self log:@"event=error stage=initial-position-invalid"];
        [self beginHandbackForReason:RTLocalMixExitError seekPosition:NAN];
        return;
    }

    AVAudioFramePosition startFrame = (AVAudioFramePosition)llround(position * rate);
    if (startFrame < 0 || startFrame >= first.file.length) {
        [self log:@"event=error stage=initial-frame-invalid"];
        [self beginHandbackForReason:RTLocalMixExitError seekPosition:NAN];
        return;
    }
    self.parkedPosition = position;
    self.trackStartPosition = position;
    self.currentIndex = 0;
    self.trackStartHostTime = CACurrentMediaTime();
    self.watchdogHasSample = NO;

    uint64_t timeline = 0;
    NSMutableArray<NSNumber *> *timelineStarts = [NSMutableArray arrayWithCapacity:self.preparedTracks.count];
    for (NSUInteger index = 0; index < self.preparedTracks.count; ++index) {
        SGLocalMixPreparedTrack *item = self.preparedTracks[index];
        item.scheduledStartFrame = index == 0 ? startFrame : 0;
        AVAudioFramePosition count = item.file.length - item.scheduledStartFrame;
        if (count <= 0 || (uint64_t)count > UINT32_MAX) {
            [self log:[NSString stringWithFormat:@"event=error stage=segment-invalid trackIndex=%lu",
                       (unsigned long)index]];
            [self beginHandbackForReason:RTLocalMixExitError seekPosition:NAN];
            return;
        }
        item.scheduledFrameCount = (AVAudioFrameCount)count;
        [timelineStarts addObject:@(timeline)];
        timeline += (uint64_t)count;
    }
    self.timelineStartFrames = timelineStarts;

    self.engine = [AVAudioEngine new];
    self.playerNode = [AVAudioPlayerNode new];
    [self.engine attachNode:self.playerNode];
    [self.engine connect:self.playerNode to:self.engine.mainMixerNode
                  format:first.file.processingFormat];

    uint64_t epoch = atomic_fetch_add_explicit(&sg_callbackEpoch, 1, memory_order_relaxed) + 1;
    atomic_store_explicit(&sg_callbackState, epoch << 3, memory_order_release);
    self.callbackRunEpoch = epoch;
    for (NSUInteger index = 0; index < self.preparedTracks.count; ++index) {
        SGLocalMixPreparedTrack *item = self.preparedTracks[index];
        uint64_t callbackBit = UINT64_C(1) << index;
        [self.playerNode scheduleSegment:item.file startingFrame:item.scheduledStartFrame
            frameCount:item.scheduledFrameCount atTime:nil completionHandler:^{
                uint64_t value = atomic_load_explicit(&sg_callbackState, memory_order_acquire);
                while ((value >> 3) == epoch) {
                    uint64_t updated = value | callbackBit;
                    if (atomic_compare_exchange_weak_explicit(&sg_callbackState, &value, updated,
                            memory_order_acq_rel, memory_order_acquire)) break;
                }
            }];
    }

    NSError *error = nil;
    if (![self.engine startAndReturnError:&error]) {
        [self log:[NSString stringWithFormat:@"event=error stage=engine-start code=%ld", (long)error.code]];
        [self stopAudioEngine];
        [self beginHandbackForReason:RTLocalMixExitError seekPosition:NAN];
        return;
    }
    [self.playerNode play];
    if (!self.playerNode.isPlaying) {
        [self log:@"event=error stage=player-node-not-playing"];
        [self stopAudioEngine];
        [self beginHandbackForReason:RTLocalMixExitError seekPosition:NAN];
        return;
    }

    self.phase = SGLocalMixPhasePlaying;
    __weak typeof(self) weakSelf = self;
    self.engineConfigObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:AVAudioEngineConfigurationChangeNotification object:self.engine queue:nil
        usingBlock:^(NSNotification *note) {
            (void)note;
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf handleSystemEvent:@"engine-configuration-change" interruptionBegan:NO];
            });
        }];
    self.lastWatchdogTime = CACurrentMediaTime();
    self.lastWatchdogPosition = position;
    self.lastNowPlayingUpdate = 0;
    [self installRemoteCommands];
    [self showLocalBadge];
    [self updateNowPlaying];
    [self log:[NSString stringWithFormat:
        @"event=local-run-start trackIndex=0 startPosition=%.3f spotifyPaused=%d runTrackCount=3",
        position, SGPlayerState().isPaused]];
}

- (void)stopAudioEngine {
    if (self.engineConfigObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:self.engineConfigObserver];
        self.engineConfigObserver = nil;
    }
    if (self.playerNode) [self.playerNode stop];
    if (self.engine) [self.engine stop];
    self.playerNode = nil;
    self.engine = nil;
}

- (AVAudioTime *)currentPlayerTime {
    AVAudioTime *renderTime = [self.playerNode lastRenderTime];
    if (!renderTime) return nil;
    return [self.playerNode playerTimeForNodeTime:renderTime];
}

- (double)currentLocalPosition {
    if (!self.preparedTracks.count || self.currentIndex >= self.preparedTracks.count)
        return self.parkedPosition;
    SGLocalMixPreparedTrack *track = self.preparedTracks[self.currentIndex];
    double position = self.trackStartPosition +
        MAX(0.0, CACurrentMediaTime() - self.trackStartHostTime);
    AVAudioTime *time = [self currentPlayerTime];
    if (time.isSampleTimeValid && isfinite(time.sampleRate) && time.sampleRate > 0) {
        int64_t start = (int64_t)self.timelineStartFrames[self.currentIndex].unsignedLongLongValue;
        int64_t elapsedFrames = time.sampleTime - start;
        if (elapsedFrames >= 0) position = self.trackStartPosition + (double)elapsedFrames / time.sampleRate;
    }
    return MIN(track.duration, MAX(0.0, position));
}

- (void)advanceCompletedTracks {
    uint64_t state = atomic_load_explicit(&sg_callbackState, memory_order_acquire);
    if ((state >> 3) != self.callbackRunEpoch) return;
    uint64_t completed = state & UINT64_C(7);
    while (self.currentIndex < self.preparedTracks.count &&
           (completed & (UINT64_C(1) << self.currentIndex))) {
        if (self.currentIndex + 1 >= self.preparedTracks.count) {
            [self beginHandbackForReason:RTLocalMixExitRunEnd seekPosition:NAN];
            return;
        }
        self.currentIndex++;
        self.trackStartPosition = 0;
        self.trackStartHostTime = CACurrentMediaTime();
        [self log:[NSString stringWithFormat:@"event=local-track-start trackIndex=%lu",
                   (unsigned long)self.currentIndex]];
        [self updateNowPlaying];
    }
}

- (void)tick:(NSTimer *)timer {
    (void)timer;
    if (self.phase == SGLocalMixPhasePausingSpotify) {
        SPTPlayerState *state = SGPlayerState();
        if (SGPlayer() != self.spotifyPlayer ||
            ![trackIdentity(state.track) isEqual:self.entryIdentity] || ![self spotifyQueueStillMatches:state]) {
            [self log:@"event=error stage=spotify-changed-during-pause"];
            [self abortPauseAndRestoreIfSafe:state];
            return;
        }
        if (state.isPaused && !state.isPlaying && !state.isLoading) {
            [self log:[NSString stringWithFormat:@"event=spotify-pause-confirmed position=%.3f",
                       state.positionAsOfTimestamp]];
            [self beginEngineAtPosition:state.positionAsOfTimestamp];
            return;
        }
        if (CACurrentMediaTime() >= self.phaseDeadline) {
            [self log:@"event=error stage=spotify-pause-timeout"];
            [self abortPauseAndRestoreIfSafe:state];
        }
        return;
    }
    if (self.phase == SGLocalMixPhasePlaying) {
        [self advanceCompletedTracks];
        if (self.phase != SGLocalMixPhasePlaying) return;
        if (!self.engine.isRunning || !self.playerNode.isPlaying) {
            [self log:[NSString stringWithFormat:@"event=error stage=audio-engine-stopped trackIndex=%lu",
                       (unsigned long)self.currentIndex]];
            [self beginHandbackForReason:RTLocalMixExitError seekPosition:NAN];
            return;
        }
        CFTimeInterval now = CACurrentMediaTime();
        if (now - self.lastNowPlayingUpdate >= 1.0) [self updateNowPlaying];
        if (now - self.lastWatchdogTime >= kWatchdogInterval) [self checkWatchdogAtTime:now];
        return;
    }
    if (self.phase == SGLocalMixPhaseHandingBack) [self pollHandback];
}

- (void)checkWatchdogAtTime:(CFTimeInterval)now {
    SPTPlayerState *state = SGPlayerState();
    BOOL parked = [self stateIsParkedSpotify:state];
    double position = [self currentLocalPosition];
    AVAudioTime *playerTime = [self currentPlayerTime];
    BOOL clockValid = playerTime.isSampleTimeValid && isfinite(playerTime.sampleRate) && playerTime.sampleRate > 0;
    BOOL clockAdvanced = clockValid && (!self.watchdogHasSample || playerTime.sampleTime > self.lastNodeSample);
    [self log:[NSString stringWithFormat:
        @"event=watchdog spotifyParked=%d spotifyPlaying=%d spotifyPaused=%d trackIndex=%lu localPosition=%.3f clockValid=%d clockAdvanced=%d",
        parked, state.isPlaying, state.isPaused, (unsigned long)self.currentIndex, position, clockValid, clockAdvanced]];
    if (!parked) {
        [self log:@"event=spotify-interference reason=watchdog-state-or-queue-change"];
        [self beginHandbackForReason:RTLocalMixExitWatchdog seekPosition:NAN];
        return;
    }
    if (!clockValid || (self.watchdogHasSample && !clockAdvanced)) {
        [self log:@"event=error stage=local-player-clock-stalled"];
        [self beginHandbackForReason:RTLocalMixExitWatchdog seekPosition:NAN];
        return;
    }
    self.watchdogHasSample = YES;
    self.lastNodeSample = playerTime.sampleTime;
    if (fabs(position - self.lastWatchdogPosition) < 0.05) {
        [self log:@"event=error stage=local-position-stalled"];
        [self beginHandbackForReason:RTLocalMixExitWatchdog seekPosition:NAN];
        return;
    }
    self.lastWatchdogPosition = position;
    self.lastWatchdogTime = now;
}

- (void)abortPauseAndRestoreIfSafe:(SPTPlayerState *)state {
    BOOL same = [trackIdentity(state.track) isEqual:self.entryIdentity];
    [self stopAudioEngine];
    [self resetNowPlayingForTarget:self.entryTrack position:self.parkedPosition shouldPlay:self.originalPlaying];
    if (same && state.isPaused && self.originalPlaying) [(id<SPTPlayer>)self.spotifyPlayer resume:nil];
    [self log:[NSString stringWithFormat:
        @"event=handoff-result expectedTrackIndex=0 expectedPosition=%.3f actualPosition=%.3f expectedPlaying=%d actualPlaying=%d trackMatch=%d stage=pause-abort",
        self.parkedPosition, state.position, self.originalPlaying, state.isPlaying, same]];
    [self finishRun];
}

- (void)beginHandbackForReason:(RTLocalMixExitReason)reason seekPosition:(double)seekPosition {
    if (self.phase == SGLocalMixPhaseIdle || self.phase == SGLocalMixPhaseHandingBack) return;
    if (self.phase == SGLocalMixPhasePreparing) {
        ++self.attemptSerial;
        [self finishAttemptWithoutPlayback:exitName(reason)];
        return;
    }
    if (self.phase == SGLocalMixPhasePausingSpotify) {
        [self abortPauseAndRestoreIfSafe:SGPlayerState()];
        return;
    }

    if (!self.preparedTracks.count) {
        [self log:@"event=error stage=handback-without-prepared-tracks"];
        [self abortPauseAndRestoreIfSafe:SGPlayerState()];
        return;
    }
    if (self.currentIndex >= self.preparedTracks.count) {
        [self log:@"event=error stage=handback-track-index-invalid fallback=entry"];
        self.currentIndex = 0;
    }
    SGLocalMixPreparedTrack *current = self.preparedTracks[self.currentIndex];
    double finalDuration = self.preparedTracks.lastObject.duration;
    BOOL hasAfterTrack = self.afterRunTrack != nil;
    BOOL wasPlaying = self.originalPlaying;
    if (reason == RTLocalMixExitRouteChanged && ![self routeKnown]) wasPlaying = NO;
    if (!RTLocalMixPlanHandback(reason, self.currentIndex, self.preparedTracks.count,
            [self currentLocalPosition], seekPosition, current.duration, finalDuration,
            wasPlaying, hasAfterTrack, &_handbackPlan)) {
        [self log:[NSString stringWithFormat:
            @"event=error stage=handback-plan-invalid reason=%@ fallback=entry-paused",
            exitName(reason)]];
        reason = RTLocalMixExitError;
        self.handbackPlan = (RTLocalMixHandbackPlan){
            .targetIndex = 0,
            .targetPositionSeconds = self.parkedPosition,
            .shouldPlay = NO,
            .useSpotifyPrevious = false,
        };
    }

    self.handbackReason = reason;
    if (self.handbackPlan.useSpotifyPrevious) {
        self.handbackTrack = self.previousTrack;
    } else if (self.handbackPlan.targetIndex == (int32_t)self.preparedTracks.count) {
        self.handbackTrack = self.afterRunTrack;
    } else if (self.handbackPlan.targetIndex >= 0 &&
               (NSUInteger)self.handbackPlan.targetIndex < self.preparedTracks.count) {
        self.handbackTrack = self.preparedTracks[(NSUInteger)self.handbackPlan.targetIndex].track;
    }
    self.handbackIdentity = trackIdentity(self.handbackTrack);
    if (!self.handbackIdentity) {
        self.handbackTrack = self.entryTrack;
        self.handbackIdentity = self.entryIdentity;
        self.handbackPlan.targetIndex = 0;
        self.handbackPlan.targetPositionSeconds = self.parkedPosition;
        self.handbackPlan.shouldPlay = NO;
        self.handbackPlan.useSpotifyPrevious = NO;
        [self log:@"event=error stage=handback-target-unavailable fallback=original-paused"];
    }

    [self log:[NSString stringWithFormat:
        @"event=handback-begin reason=%@ expectedTrackIndex=%d expectedPosition=%.3f expectedPlaying=%d localTrackIndex=%lu",
        exitName(reason), self.handbackPlan.targetIndex, self.handbackPlan.targetPositionSeconds,
        self.handbackPlan.shouldPlay, (unsigned long)self.currentIndex]];
    self.phase = SGLocalMixPhaseHandingBack;
    self.phaseDeadline = CACurrentMediaTime() + kWatchdogInterval;
    self.handbackPolls = 0;
    self.seekIssued = NO;
    self.resumeIssued = NO;
    self.lastSpotifyPauseRequest = 0;
    [self stopAudioEngine];
    [self invalidateTimer];
    [self removeLocalBadge];
    [self removeRemoteCommands];
    [self resetNowPlayingForTarget:self.handbackTrack
        position:self.handbackPlan.targetPositionSeconds shouldPlay:self.handbackPlan.shouldPlay];
    [self startTimer];
    [self issueSpotifyTargetCommand];
    [self pollHandback];
}

- (void)issueSpotifyTargetCommand {
    id<SPTPlayer> player = (id<SPTPlayer>)self.spotifyPlayer;
    SPTPlayerState *state = SGPlayerState();
    if (!player || SGPlayer() != self.spotifyPlayer || ![player respondsToSelector:@selector(pause:)] ||
        ![player respondsToSelector:@selector(seekTo:)]) {
        [self log:@"event=error stage=spotify-handback-api-unavailable"];
        return;
    }
    if (state.isPlaying || !state.isPaused) {
        [player pause:nil];
        self.lastSpotifyPauseRequest = CACurrentMediaTime();
    }
    if (self.handbackPlan.useSpotifyPrevious) {
        if (![player respondsToSelector:@selector(skipToPreviousTrackWithOptions:)]) {
            [self log:@"event=error stage=spotify-previous-api-unavailable"];
            return;
        }
        [player seekTo:0];
        [player skipToPreviousTrackWithOptions:nil];
        return;
    }
    if ([trackIdentity(state.track) isEqual:self.handbackIdentity]) {
        [player seekTo:self.handbackPlan.targetPositionSeconds];
        self.seekIssued = YES;
        return;
    }
    if (![player respondsToSelector:@selector(skipToNextTrackWithOptions:track:)]) {
        [self log:@"event=error stage=spotify-track-skip-api-unavailable"];
        return;
    }
    BOOL targetIsFuture = NO;
    for (id item in state.future) {
        if ([item isKindOfClass:NSClassFromString(@"SPTPlayerTrack")] &&
            [trackIdentity(item) isEqual:self.handbackIdentity]) {
            targetIsFuture = YES;
            break;
        }
    }
    if (!targetIsFuture) {
        [self log:@"event=error stage=spotify-handback-target-not-in-current-queue"];
        return;
    }
    [player skipToNextTrackWithOptions:nil track:self.handbackTrack];
}

- (void)pollHandback {
    if (self.phase != SGLocalMixPhaseHandingBack) return;
    self.handbackPolls++;
    SPTPlayerState *state = SGPlayerState();
    if (SGPlayer() != self.spotifyPlayer) {
        [self log:@"event=error stage=spotify-player-changed-during-handback"];
        [self finishHandbackWithState:state success:NO];
        return;
    }
    if (state.isPlaying && !state.isPaused && !self.resumeIssued) {
        CFTimeInterval now = CACurrentMediaTime();
        if (now - self.lastSpotifyPauseRequest >= 0.5) {
            [(id<SPTPlayer>)self.spotifyPlayer pause:nil];
            self.lastSpotifyPauseRequest = now;
            [self log:@"event=spotify-interference during=handback action=repause"];
        }
        return;
    }
    if (![trackIdentity(state.track) isEqual:self.handbackIdentity]) {
        if (CACurrentMediaTime() >= self.phaseDeadline || self.handbackPolls >= 20) {
            [self finishHandbackWithState:state success:NO];
        }
        return;
    }
    if (self.handbackPlan.shouldPlay && self.resumeIssued && state.isPlaying && !state.isPaused) {
        [self finishHandbackWithState:state success:YES];
        return;
    }
    if (self.handbackPlan.shouldPlay && self.resumeIssued && !state.isPlaying && !state.isPaused) {
        if (CACurrentMediaTime() >= self.phaseDeadline || self.handbackPolls >= 20)
            [self finishHandbackWithState:state success:NO];
        return;
    }
    if (!state.isPaused || state.isPlaying) {
        CFTimeInterval now = CACurrentMediaTime();
        if (now - self.lastSpotifyPauseRequest >= 0.5) {
            [(id<SPTPlayer>)self.spotifyPlayer pause:nil];
            self.lastSpotifyPauseRequest = now;
        }
        return;
    }
    if (!self.seekIssued) {
        [(id<SPTPlayer>)self.spotifyPlayer seekTo:self.handbackPlan.targetPositionSeconds];
        self.seekIssued = YES;
        return;
    }
    double actualPosition = state.positionAsOfTimestamp;
    BOOL positionMatches = isfinite(actualPosition) &&
        fabs(actualPosition - self.handbackPlan.targetPositionSeconds) <= 1.5;
    if (!positionMatches) {
        if (CACurrentMediaTime() >= self.phaseDeadline || self.handbackPolls >= 20)
            [self finishHandbackWithState:state success:NO];
        return;
    }
    if (self.handbackPlan.shouldPlay && !self.resumeIssued) {
        [(id<SPTPlayer>)self.spotifyPlayer resume:nil];
        self.resumeIssued = YES;
        return;
    }
    if (!self.handbackPlan.shouldPlay || (state.isPlaying && !state.isPaused)) {
        [self finishHandbackWithState:state success:YES];
        return;
    }
    if (CACurrentMediaTime() >= self.phaseDeadline || self.handbackPolls >= 20)
        [self finishHandbackWithState:state success:NO];
}

- (void)finishHandbackWithState:(SPTPlayerState *)state success:(BOOL)success {
    BOOL trackMatches = [trackIdentity(state.track) isEqual:self.handbackIdentity];
    double actualPosition = state.positionAsOfTimestamp;
    BOOL playMatches = self.handbackPlan.shouldPlay ? (state.isPlaying && !state.isPaused)
        : (state.isPaused || !state.isPlaying);
    BOOL positionMatches = isfinite(actualPosition) &&
        fabs(actualPosition - self.handbackPlan.targetPositionSeconds) <= 1.5;
    success = success && trackMatches && playMatches && positionMatches;
    [self log:[NSString stringWithFormat:
        @"event=handback-result reason=%@ expectedTrackIndex=%d trackMatch=%d expectedPosition=%.3f actualPosition=%.3f positionMatch=%d expectedPlaying=%d actualPlaying=%d actualPaused=%d success=%d",
        exitName(self.handbackReason), self.handbackPlan.targetIndex, trackMatches,
        self.handbackPlan.targetPositionSeconds, actualPosition, positionMatches,
        self.handbackPlan.shouldPlay, state.isPlaying, state.isPaused, success]];
    [self finishRun];
}

- (void)resetNowPlayingForTarget:(SPTPlayerTrack *)track position:(double)position shouldPlay:(BOOL)shouldPlay {
    MPNowPlayingInfoCenter *center = MPNowPlayingInfoCenter.defaultCenter;
    if ([trackIdentity(track) isEqual:self.entryIdentity] && self.savedNowPlayingInfo.count) {
        NSMutableDictionary *restored = [self.savedNowPlayingInfo mutableCopy];
        restored[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(position);
        restored[MPNowPlayingInfoPropertyPlaybackRate] = @(shouldPlay ? 1.0 : 0.0);
        center.nowPlayingInfo = restored;
    } else {
        center.nowPlayingInfo = nil;
    }
    center.playbackState = shouldPlay ? MPNowPlayingPlaybackStatePlaying : MPNowPlayingPlaybackStatePaused;
}

- (void)finishRun {
    [self invalidateTimer];
    [self removeLocalBadge];
    [self removeRemoteCommands];
    [self stopAudioEngine];
    self.phase = SGLocalMixPhaseIdle;
    self.preparedTracks = nil;
    self.entryTrack = nil;
    self.afterRunTrack = nil;
    self.previousTrack = nil;
    self.entryIdentity = nil;
    self.entryContextURI = nil;
    self.entryFutureIdentities = nil;
    self.handbackIdentity = nil;
    self.handbackTrack = nil;
    self.savedNowPlayingInfo = nil;
    self.spotifyPlayer = nil;
    [self resetForcePreference];
}

- (void)showLocalBadge {
    UIWindow *window = SGAppWindow();
    if (!window || self.localBadge) return;
    UILabel *badge = [UILabel new];
    badge.text = SGL(@"settings.automix.localmix.badge", @"LOCAL");
    badge.textColor = UIColor.whiteColor;
    badge.backgroundColor = [UIColor colorWithRed:0.72 green:0.08 blue:0.10 alpha:0.96];
    badge.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    badge.textAlignment = NSTextAlignmentCenter;
    badge.userInteractionEnabled = NO;
    badge.layer.cornerRadius = 9;
    badge.layer.masksToBounds = YES;
    [badge sizeToFit];
    CGFloat width = badge.bounds.size.width + 16;
    badge.frame = CGRectMake(window.safeAreaInsets.left + 12, window.safeAreaInsets.top + 8, width, 22);
    [window addSubview:badge];
    self.localBadge = badge;
}

- (void)removeLocalBadge {
    [self.localBadge removeFromSuperview];
    self.localBadge = nil;
}

- (double)currentTrackDuration {
    return self.preparedTracks.count > self.currentIndex
        ? self.preparedTracks[self.currentIndex].duration : 0;
}

- (void)updateNowPlaying {
    if (self.phase != SGLocalMixPhasePlaying || self.currentIndex >= self.preparedTracks.count) return;
    SGLocalMixPreparedTrack *item = self.preparedTracks[self.currentIndex];
    double position = [self currentLocalPosition];
    MPNowPlayingInfoCenter *center = MPNowPlayingInfoCenter.defaultCenter;
    center.nowPlayingInfo = @{
        MPMediaItemPropertyTitle: item.track.trackTitle ?: @"",
        MPMediaItemPropertyArtist: item.track.artistName ?: @"",
        MPMediaItemPropertyPlaybackDuration: @(item.duration),
        MPNowPlayingInfoPropertyElapsedPlaybackTime: @(position),
        MPNowPlayingInfoPropertyPlaybackRate: @1.0,
        MPNowPlayingInfoPropertyDefaultPlaybackRate: @1.0,
    };
    center.playbackState = MPNowPlayingPlaybackStatePlaying;
    self.lastNowPlayingUpdate = CACurrentMediaTime();
}

- (void)addRemoteCommand:(MPRemoteCommand *)command action:(SGLocalMixRemoteAction)action {
    SGLocalMixCommandRegistration *registration = [SGLocalMixCommandRegistration new];
    registration.command = command;
    registration.wasEnabled = command.enabled;
    __weak typeof(self) weakSelf = self;
    registration.target = [command addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        double position = NAN;
        if (action == SGLocalMixRemoteSeek &&
            [event isKindOfClass:MPChangePlaybackPositionCommandEvent.class])
            position = ((MPChangePlaybackPositionCommandEvent *)event).positionTime;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf handleRemoteAction:action seekPosition:position];
        });
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    command.enabled = YES;
    [self.remoteRegistrations addObject:registration];
}

- (void)installRemoteCommands {
    if (self.remoteRegistrations.count) return;
    self.remoteRegistrations = [NSMutableArray array];
    MPRemoteCommandCenter *center = MPRemoteCommandCenter.sharedCommandCenter;
    [self addRemoteCommand:center.playCommand action:SGLocalMixRemotePlay];
    [self addRemoteCommand:center.pauseCommand action:SGLocalMixRemotePause];
    [self addRemoteCommand:center.togglePlayPauseCommand action:SGLocalMixRemotePause];
    [self addRemoteCommand:center.nextTrackCommand action:SGLocalMixRemoteNext];
    [self addRemoteCommand:center.previousTrackCommand action:SGLocalMixRemotePrevious];
    [self addRemoteCommand:center.changePlaybackPositionCommand action:SGLocalMixRemoteSeek];
    [self log:@"event=remote-controls-installed commands=play,pause,toggle,next,previous,seek"];
}

- (void)removeRemoteCommands {
    for (SGLocalMixCommandRegistration *registration in self.remoteRegistrations) {
        [registration.command removeTarget:registration.target];
        registration.command.enabled = registration.wasEnabled;
    }
    self.remoteRegistrations = nil;
}

- (void)handleRemoteAction:(SGLocalMixRemoteAction)action seekPosition:(double)seekPosition {
    if (self.phase != SGLocalMixPhasePlaying) return;
    RTLocalMixExitReason reason = RTLocalMixExitWatchdog;
    NSString *name = @"play";
    switch (action) {
        case SGLocalMixRemotePlay:
            reason = RTLocalMixExitWatchdog;
            name = @"play";
            break;
        case SGLocalMixRemotePause:
            reason = RTLocalMixExitPause;
            name = @"pause";
            break;
        case SGLocalMixRemoteNext:
            reason = RTLocalMixExitNext;
            name = @"next";
            break;
        case SGLocalMixRemotePrevious:
            reason = RTLocalMixExitPrevious;
            name = @"previous";
            break;
        case SGLocalMixRemoteSeek:
            reason = RTLocalMixExitSeek;
            name = @"seek";
            if (!isfinite(seekPosition) || seekPosition < 0 ||
                seekPosition > [self currentTrackDuration]) {
                [self log:@"event=error stage=remote-seek-out-of-range"];
                [self beginHandbackForReason:RTLocalMixExitError seekPosition:NAN];
                return;
            }
            break;
    }
    [self log:[NSString stringWithFormat:@"event=remote-command command=%@", name]];
    [self beginHandbackForReason:reason seekPosition:seekPosition];
}

- (void)handleSystemEvent:(NSString *)event interruptionBegan:(BOOL)interruptionBegan {
    if (self.phase != SGLocalMixPhasePlaying) return;
    if ([event isEqualToString:@"route-change"]) {
        [self beginHandbackForReason:RTLocalMixExitRouteChanged seekPosition:NAN];
    } else if ([event isEqualToString:@"interruption"] && interruptionBegan) {
        [self beginHandbackForReason:RTLocalMixExitInterruption seekPosition:NAN];
    } else if ([event isEqualToString:@"engine-configuration-change"]) {
        [self beginHandbackForReason:RTLocalMixExitError seekPosition:NAN];
    }
}

- (void)observeState:(SPTPlayerState *)state {
    if (self.phase == SGLocalMixPhaseIdle || !state) return;
    if (self.phase == SGLocalMixPhasePausingSpotify) {
        [self tick:nil];
        return;
    }
    if (self.phase == SGLocalMixPhaseHandingBack) {
        [self pollHandback];
        return;
    }
    if (self.phase != SGLocalMixPhasePlaying) return;
    BOOL sameTrack = [trackIdentity(state.track) isEqual:self.entryIdentity];
    BOOL stableQueue = [self spotifyQueueStillMatches:state];
    BOOL repeatOff = state.options && !state.options.repeatingContext && !state.options.repeatingTrack;
    BOOL sleepTimerOff = state.sleepTimer.type == 0;
    BOOL parked = [self stateIsParkedSpotify:state];
    if (parked) return;
    [self log:[NSString stringWithFormat:
        @"event=spotify-interference trackIndex=%lu stateTrackMatches=%d queueMatches=%d spotifyPlaying=%d spotifyPaused=%d spotifyPosition=%.3f",
        (unsigned long)self.currentIndex, sameTrack, stableQueue,
        state.isPlaying, state.isPaused, state.positionAsOfTimestamp]];
    if (!sleepTimerOff)
        [self beginHandbackForReason:RTLocalMixExitInterruption seekPosition:NAN];
    else if (!repeatOff || !stableQueue)
        [self beginHandbackForReason:RTLocalMixExitQueueChanged seekPosition:NAN];
    else
        [self beginHandbackForReason:RTLocalMixExitWatchdog seekPosition:NAN];
}

- (void)setForced:(BOOL)enabled {
    if (!enabled) {
        self.forceRequested = NO;
        if (self.phase == SGLocalMixPhasePreparing) {
            ++self.attemptSerial;
            [self finishAttemptWithoutPlayback:@"force-switch-off"];
        } else if (self.phase == SGLocalMixPhasePausingSpotify) {
            [self abortPauseAndRestoreIfSafe:SGPlayerState()];
        } else if (self.phase == SGLocalMixPhasePlaying) {
            [self beginHandbackForReason:RTLocalMixExitError seekPosition:NAN];
        }
        return;
    }
    self.forceRequested = YES;
    [self attemptEntry];
}

- (void)stopForDebugDisable {
    self.forceRequested = NO;
    if (self.phase == SGLocalMixPhasePreparing) {
        ++self.attemptSerial;
        [self finishAttemptWithoutPlayback:@"debug-switch-off"];
    } else if (self.phase == SGLocalMixPhasePausingSpotify) {
        [self abortPauseAndRestoreIfSafe:SGPlayerState()];
    } else if (self.phase == SGLocalMixPhasePlaying) {
        [self beginHandbackForReason:RTLocalMixExitError seekPosition:NAN];
    } else {
        [self resetForcePreference];
    }
}

- (void)resetOnLaunch {
    if (SGFlag(SGKeyLocalMixDebugEnabled, NO) && SGFlag(SGKeyLocalMixForceEnter, NO)) {
        SGSetEnabled(SGKeyLocalMixForceEnter, NO);
        [self log:@"event=stale-force-toggle-cleared-on-launch"];
    }
}

@end

static SGLocalMixExperimental *controller(void) {
    static SGLocalMixExperimental *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [SGLocalMixExperimental new]; });
    return instance;
}

static void onMain(dispatch_block_t block) {
    if (NSThread.isMainThread) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

void SGLocalMixExperimentalSetForced(BOOL enabled) {
    onMain(^{ [controller() setForced:enabled]; });
}

BOOL SGLocalMixExperimentalObserveState(SPTPlayerState *state) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [controller() observeState:state]; });
        return YES;
    }
    [controller() observeState:state];
    return [controller() engaged];
}

void SGLocalMixExperimentalHandleSystemEvent(NSString *event, BOOL interruptionBegan) {
    onMain(^{ [controller() handleSystemEvent:event interruptionBegan:interruptionBegan]; });
}

void SGLocalMixExperimentalStopForDebugDisable(void) {
    onMain(^{ [controller() stopForDebugDisable]; });
}

void SGLocalMixExperimentalResetOnLaunch(void) {
    onMain(^{ [controller() resetOnLaunch]; });
}
#endif
