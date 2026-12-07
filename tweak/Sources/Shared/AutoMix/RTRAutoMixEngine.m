#if SG_DRIVER
#import "RTRAutoMixEngine.h"
#import "AutoMix.h"
#import "RTMixPlanner.h"
#import "RTSmartMixModel.h"
#import "SGAutoMixAnalysis.h"
#import "SGAutoMixPixieExports.h"
#import "SGTransitionFacts.h"
#import "SGLocalMixDebug.h"
#import "Shared/Player/PlayerState.h"
#import "Core/SGLog.h"
#import "Core/SGPrefs.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AudioUnit/AudioUnitParameters.h>
#import <AudioUnit/AudioUnitProperties.h>
#import <math.h>
#import <mach/mach_time.h>
#import <stdatomic.h>

#define RTRLog(fmt, ...) do { \
    NSString *rtr_line_ = [NSString stringWithFormat:(fmt), ##__VA_ARGS__]; \
    SGLog(@"%@", rtr_line_); \
    SGLocalMixDebugLogEvent(rtr_line_); \
} while (0)

static const double kRTRMinimumMixSeconds = 12.0;
static const double kRTRMaximumMixSeconds = 16.0;

typedef NS_ENUM(NSUInteger, RTRAutoMixPhase) {
    RTRAutoMixPhaseIdle,
    RTRAutoMixPhasePausing,
    RTRAutoMixPhaseMixing,
    RTRAutoMixPhaseHandingBack,
};

static NSString *trackURI(SPTPlayerTrack *track) {
    NSString *uri = SGURIString(track.URI);
    return [uri hasPrefix:@"spotify:track:"] ? uri : nil;
}

static NSString *pairKey(NSString *fromURI, NSString *fromUID, NSString *toURI, NSString *toUID) {
    return [NSString stringWithFormat:@"%@\n%@\n%@\n%@", fromURI, fromUID ?: @"", toURI, toUID ?: @""];
}

static BOOL sameTrack(SPTPlayerTrack *left, SPTPlayerTrack *right) {
    return left && right && [trackURI(left) isEqualToString:trackURI(right)] &&
        (left.UID == right.UID || [left.UID isEqualToString:right.UID]);
}

static AVAudioFile *openFloatFile(NSURL *url, NSError **error) {
    return [[AVAudioFile alloc] initForReading:url commonFormat:AVAudioPCMFormatFloat32
                                  interleaved:NO error:error];
}

static AUParameter *volumeParameter(AVAudioMixerNode *mixer) {
    AUParameterTree *tree = mixer.auAudioUnit.parameterTree;
    for (AUParameter *parameter in tree.allParameters) {
        if ([parameter.identifier isEqualToString:@"volume"] ||
            [parameter.identifier isEqualToString:@"outputVolume"]) return parameter;
    }
    return nil;
}

@interface RTRAutoMixEngine () <SGPlayerStateObserver>
- (void)evaluate:(SPTPlayerState *)state;
- (void)tick;
- (void)timerTick:(NSTimer *)timer;
- (void)preparePairFrom:(SPTPlayerTrack *)from to:(SPTPlayerTrack *)to
                    key:(NSString *)key generation:(NSUInteger)generation;
- (void)beginTransitionFrom:(SPTPlayerTrack *)from to:(SPTPlayerTrack *)to
                      state:(SPTPlayerState *)state duration:(double)duration;
- (BOOL)startAudioCrossfade:(double)duration outgoingPosition:(double)position;
- (void)beginHandback;
- (void)pollHandback:(SPTPlayerState *)state;
- (void)stopAndRestoreSpotify:(NSString *)reason;
- (void)finishWithoutResume;
- (void)finishRun:(NSString *)reason;
- (void)publishCrossfadeState;
- (void)stopAudio;
- (void)startTimer;
- (void)stopTimer;
@end

@implementation RTRAutoMixEngine {
    RTRAutoMixPhase _phase;
    NSUInteger _generation;
    NSString *_currentPairKey;
    NSString *_preparedPairKey;
    NSString *_loggedPairKey;
    NSString *_missedPairKey;
    NSURL *_outgoingURL;
    NSURL *_incomingURL;
    SPTPlayerTrack *_outgoingTrack;
    SPTPlayerTrack *_incomingTrack;
    id<SPTPlayer> _spotifyPlayer;
    NSTimer *_timer;
    CFTimeInterval _deadline;
    CFTimeInterval _crossfadeStartedAt;
    double _mixDuration;
    double _outgoingPosition;
    BOOL _seekIssued;
    BOOL _resumeIssued;
    RTMixPlan _activePlan;
    BOOL _hasActivePlan;
    AVAudioEngine *_engine;
    AVAudioFile *_outgoingFile;
    AVAudioFile *_incomingFile;
    AVAudioPlayerNode *_outgoingNode;
    AVAudioPlayerNode *_incomingNode;
    AVAudioMixerNode *_outgoingMixer;
    AVAudioMixerNode *_incomingMixer;
    _Atomic bool _outgoingFinished;
    _Atomic bool _incomingFinished;
    BOOL _started;
    BOOL _spotifyPreferencesSuspended;
}

+ (instancetype)sharedEngine {
    static RTRAutoMixEngine *engine;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ engine = [RTRAutoMixEngine new]; });
    return engine;
}

- (BOOL)enabled {
    return SG_DRIVER && _spotifyPreferencesSuspended &&
        SGFlag(SGKeyLocalMixDebugEnabled, NO) &&
        SGFlag(SGKeyRTRAutoMixEnabled, NO) &&
        !SGFlag(SGKeyLocalMixDryRun, NO) &&
        !SGFlag(SGKeyLocalMixForceEnter, NO);
}

- (BOOL)isCrossfading {
    return _phase == RTRAutoMixPhaseMixing;
}

- (double)crossfadeProgress {
    if (!self.isCrossfading || _mixDuration <= 0.0) return 0.0;
    return fmax(0.0, fmin(1.0, (CACurrentMediaTime() - _crossfadeStartedAt) / _mixDuration));
}

- (double)crossfadeDuration {
    return self.isCrossfading ? _mixDuration : 0.0;
}

- (NSTimeInterval)crossfadeStartedAt {
    return self.isCrossfading ? _crossfadeStartedAt : 0.0;
}

- (void)publishCrossfadeState {
    NSDictionary *state = @{
        @"active": @(self.isCrossfading),
        @"progress": @(self.crossfadeProgress),
        @"duration": @(self.crossfadeDuration),
        @"startedAt": @(self.crossfadeStartedAt),
    };
    [NSNotificationCenter.defaultCenter postNotificationName:RTRAutoMixCrossfadeDidChangeNotification
                                                       object:self userInfo:state];
}

- (void)start {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self start]; });
        return;
    }
    if (_started) return;
    _started = YES;
    SGAddPlayerStateObserver(self);
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(analysisChanged:)
        name:RTAutoMixStateChanged object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(systemEvent:)
        name:AVAudioSessionRouteChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(systemEvent:)
        name:AVAudioSessionInterruptionNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(systemEvent:)
        name:AVAudioEngineConfigurationChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(systemEvent:)
        name:UIApplicationDidEnterBackgroundNotification object:nil];
    if (self.enabled) [self evaluate:SGPlayerState()];
}

- (void)setEnabled:(BOOL)enabled {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setEnabled:enabled]; });
        return;
    }
    if (!enabled) {
        RTRLog(@"smart remix: disabled");
        [self stopAndRestoreSpotify:@"disabled"];
        _spotifyPreferencesSuspended = NO;
        if (!SGAutoMixSuspendForSmartRemix(NO))
            RTRLog(@"smart remix: Spotify preference restoration is pending");
        SGAutoMixAnalysisReconcile();
    } else if (SGFlag(SGKeyLocalMixDebugEnabled, NO)) {
        if (!SGFlag(SGKeyLocalMixDryRun, NO) && !SGFlag(SGKeyLocalMixForceEnter, NO)) {
            BOOL wasEnabled = self.enabled;
            if (!SGAutoMixSuspendForSmartRemix(YES)) {
                if (_phase != RTRAutoMixPhaseIdle)
                    [self stopAndRestoreSpotify:@"Spotify transition preferences unavailable"];
                _spotifyPreferencesSuspended = NO;
                RTRLog(@"smart remix: refused; could not suspend Spotify Automix and Crossfade");
                return;
            }
            _spotifyPreferencesSuspended = YES;
            if (!wasEnabled)
                RTRLog(@"smart remix: enabled; Spotify Automix suspended, debug-only, Pixie exports required");
            _missedPairKey = nil;
        } else {
            _spotifyPreferencesSuspended = NO;
            SGAutoMixSuspendForSmartRemix(NO);
            RTRLog(@"smart remix: refused; dry run or Local Mix is active");
            return;
        }
        SGAutoMixAnalysisReconcile();
        [self evaluate:SGPlayerState()];
    } else {
        _spotifyPreferencesSuspended = NO;
        SGAutoMixSuspendForSmartRemix(NO);
        RTRLog(@"smart remix: refused; enable Local Mix debug first");
    }
}

- (void)analysisChanged:(NSNotification *)notification {
    (void)notification;
    _loggedPairKey = nil;
    [self evaluate:SGPlayerState()];
}

- (void)systemEvent:(NSNotification *)notification {
    NSString *reason = [notification.name isEqualToString:UIApplicationDidEnterBackgroundNotification]
        ? @"background" : @"audio-route-or-interruption";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_phase != RTRAutoMixPhaseIdle) [self stopAndRestoreSpotify:reason];
    });
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    [self playerStateDidReport:state];
}

- (void)playerStateDidReport:(SPTPlayerState *)state {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self playerStateDidReport:state]; });
        return;
    }
    if (_phase != RTRAutoMixPhaseIdle) {
        if (!self.enabled) {
            [self stopAndRestoreSpotify:@"feature-disabled-or-conflicting-experiment"];
            return;
        }
        [self tick];
        return;
    }
    [self evaluate:state];
}

- (void)evaluate:(SPTPlayerState *)state {
    if (!self.enabled || !SGPlayerPlaybackIsLocal() || !state ||
        !state.isPlaying || state.isPaused || state.isLoading ||
        !state.options || state.options.repeatingContext || state.options.repeatingTrack ||
        state.sleepTimer.type != 0 ||
        NSProcessInfo.processInfo.lowPowerModeEnabled ||
        NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateSerious ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive ||
        AVAudioSession.sharedInstance.currentRoute.outputs.count == 0) {
        return;
    }

    SPTPlayerTrack *from = [state.track isKindOfClass:NSClassFromString(@"SPTPlayerTrack")] ? state.track : nil;
    id next = [state.future isKindOfClass:NSArray.class] ? state.future.firstObject : nil;
    SPTPlayerTrack *to = [next isKindOfClass:NSClassFromString(@"SPTPlayerTrack")] ? next : nil;
    NSString *fromURI = trackURI(from), *toURI = trackURI(to);
    if (!fromURI.length || !toURI.length) return;
    NSString *key = pairKey(fromURI, from.UID, toURI, to.UID);
    if (![_currentPairKey isEqualToString:key]) {
        _currentPairKey = key;
        _loggedPairKey = nil;
        _missedPairKey = nil;
        _preparedPairKey = nil;
        _outgoingURL = nil;
        _incomingURL = nil;
        _hasActivePlan = NO;
        ++_generation;
    }

    RTMixPlan plan = {0};
    if (!RTAutoMixPlanForTransition(fromURI, from.UID, toURI, to.UID, &plan)) return;
    RTRAutoMixStyle style = (RTRAutoMixStyle)SGInt(SGKeyRTRAutoMixStyle, RTRAutoMixStyleDefault);
    double tempoTolerance = RTMixPlanSmartRemixTempoTolerance(style);
    RTSmartMixPrediction prediction = RTSmartMixModelPredict(&plan, style);
    BOOL compatible = prediction.eligible;
    if (!compatible) {
        if (![_loggedPairKey isEqualToString:key]) {
            RTRLog(@"smart remix: no mix model-score=%.3f bpm-delta=%.3f tolerance=%.0f%% key-distance=%.1f energy-delta=%.3f reasons=0x%x",
                  prediction.score,
                  plan.tempoDifferenceRatio, tempoTolerance * 100.0, plan.keyDistance,
                  plan.energyDifference, plan.fallbackReasons);
            _loggedPairKey = key;
        }
        return;
    }
    _activePlan = plan;
    _hasActivePlan = YES;
    double desiredDuration = prediction.durationSeconds;
    if (![_loggedPairKey isEqualToString:key]) {
        RTRLog(@"smart remix: eligible model-score=%.3f bpm-delta=%.3f tolerance=%.0f%% camelot-distance=%.1f energy-delta=%.3f loudness-delta=%.2f LU style=%ld fade=%.1fs",
              prediction.score,
              plan.tempoDifferenceRatio, tempoTolerance * 100.0, plan.keyDistance,
              plan.energyDifference, plan.loudnessDifferenceLU, (long)style, desiredDuration);
        _loggedPairKey = key;
    }
    if (!_preparedPairKey && !_outgoingURL && !_incomingURL) {
        [self preparePairFrom:from to:to key:key generation:_generation];
    }
    double remaining = state.duration - state.positionAsOfTimestamp;
    if (_preparedPairKey && [_preparedPairKey isEqualToString:key] &&
        ![_missedPairKey isEqualToString:key] &&
        isfinite(remaining) && remaining <= desiredDuration && remaining >= kRTRMinimumMixSeconds) {
        [self beginTransitionFrom:from to:to state:state duration:remaining];
    } else if (remaining < kRTRMinimumMixSeconds && remaining > 0 &&
               ![_missedPairKey isEqualToString:key]) {
        RTRLog(@"smart remix: missed transition window remaining=%.2f; Spotify unchanged", remaining);
        _missedPairKey = key;
    }
}

- (void)preparePairFrom:(SPTPlayerTrack *)from to:(SPTPlayerTrack *)to
                    key:(NSString *)key generation:(NSUInteger)generation {
    _preparedPairKey = key;
    NSString *fromURI = trackURI(from), *toURI = trackURI(to);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *failure = nil;
        NSURL *outURL = SGPixieExportURLForTrackURI(fromURI, &failure);
        NSURL *inURL = outURL ? SGPixieExportURLForTrackURI(toURI, &failure) : nil;
        AVAudioFile *outFile = outURL ? openFloatFile(outURL, &failure) : nil;
        AVAudioFile *inFile = inURL ? openFloatFile(inURL, &failure) : nil;
        AVAudioFormat *outFormat = outFile.processingFormat;
        AVAudioFormat *inFormat = inFile.processingFormat;
        double sampleRate = outFormat.sampleRate;
        BOOL usable = outFile && inFile && isfinite(sampleRate) && sampleRate >= 8000 &&
            sampleRate <= 192000 && outFormat.channelCount > 0 && outFormat.channelCount <= 2 &&
            inFormat.sampleRate == sampleRate && inFormat.channelCount == outFormat.channelCount &&
            outFile.length > (AVAudioFramePosition)(kRTRMinimumMixSeconds * sampleRate) &&
            inFile.length > (AVAudioFramePosition)(kRTRMinimumMixSeconds * sampleRate);
        if (!usable && !failure)
            failure = [NSError errorWithDomain:@"Retrine.SmartRemix" code:1
                userInfo:@{NSLocalizedDescriptionKey: @"Pixie exports have incompatible audio formats or are too short."}];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self->_generation || ![self->_currentPairKey isEqualToString:key] ||
                !self.enabled) return;
            if (!usable) {
                RTRLog(@"smart remix: export preflight failed code=%ld", (long)failure.code);
                return;
            }
            self->_outgoingURL = outURL;
            self->_incomingURL = inURL;
            RTRLog(@"smart remix: Pixie pair ready channels=%u sample-rate=%.0f",
                  outFormat.channelCount, sampleRate);
        });
    });
}

- (void)beginTransitionFrom:(SPTPlayerTrack *)from to:(SPTPlayerTrack *)to
                      state:(SPTPlayerState *)state duration:(double)duration {
    id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
    if (!player || ![player respondsToSelector:@selector(pause:)] ||
        ![player respondsToSelector:@selector(skipToNextTrackWithOptions:track:)]) {
        RTRLog(@"smart remix: player transport API unavailable");
        return;
    }
    _outgoingTrack = from;
    _incomingTrack = to;
    _spotifyPlayer = player;
    _mixDuration = duration;
    _outgoingPosition = state.positionAsOfTimestamp;
    _phase = RTRAutoMixPhasePausing;
    _deadline = CACurrentMediaTime() + 2.0;
    RTRLog(@"smart remix: pausing Spotify for %.2fs crossfade", duration);
    [player pause:nil];
    [self startTimer];
}

- (void)startTimer {
    if (_timer) return;
    _timer = [NSTimer timerWithTimeInterval:0.1 target:self selector:@selector(timerTick:)
                                   userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
}

- (void)timerTick:(NSTimer *)timer {
    (void)timer;
    [self tick];
}

- (void)tick {
    if (_phase == RTRAutoMixPhaseIdle) return;
    SPTPlayerState *state = SGPlayerState();
    if (SGPlayer() != _spotifyPlayer) {
        RTRLog(@"smart remix: Spotify player changed; stopping local audio");
        [self finishWithoutResume];
        return;
    }
    if (_phase == RTRAutoMixPhasePausing) {
        if (!sameTrack(state.track, _outgoingTrack) || !state.options ||
            state.options.repeatingContext || state.options.repeatingTrack ||
            !state.future.count || !sameTrack(state.future.firstObject, _incomingTrack)) {
            [self stopAndRestoreSpotify:@"track-or-queue-changed-before-pause"];
            return;
        }
        if (state.isPaused && !state.isPlaying && !state.isLoading) {
            double position = state.positionAsOfTimestamp;
            double remaining = state.duration - position;
            if (!isfinite(position) || remaining < kRTRMinimumMixSeconds ||
                remaining > kRTRMaximumMixSeconds ||
                fabs(position - _outgoingPosition) > 2.0) {
                [self stopAndRestoreSpotify:@"pause-position-outside-mix-window"];
                return;
            }
            _mixDuration = remaining;
            _outgoingPosition = position;
            if (![self startAudioCrossfade:remaining outgoingPosition:position]) {
                [self stopAndRestoreSpotify:@"audio-engine-start-failed"];
                return;
            }
            _phase = RTRAutoMixPhaseMixing;
            _deadline = CACurrentMediaTime() + remaining + 2.0;
            _crossfadeStartedAt = CACurrentMediaTime();
            [self publishCrossfadeState];
            RTRLog(@"smart remix: crossfade started duration=%.3f outgoing-position=%.3f",
                  remaining, position);
            return;
        }
        if (CACurrentMediaTime() >= _deadline)
            [self stopAndRestoreSpotify:@"spotify-pause-timeout"];
        return;
    }
    if (_phase == RTRAutoMixPhaseMixing) {
        if (!sameTrack(state.track, _outgoingTrack) || !state.isPaused || state.isPlaying ||
            !state.future.count || !sameTrack(state.future.firstObject, _incomingTrack)) {
            [self stopAndRestoreSpotify:@"spotify-interference-during-crossfade"];
            return;
        }
        if (atomic_load_explicit(&_outgoingFinished, memory_order_acquire) &&
            atomic_load_explicit(&_incomingFinished, memory_order_acquire)) {
            [self beginHandback];
            return;
        }
        if (CACurrentMediaTime() >= _deadline)
            [self stopAndRestoreSpotify:@"crossfade-watchdog"];
        return;
    }
    if (_phase == RTRAutoMixPhaseHandingBack) [self pollHandback:state];
}

- (BOOL)scheduleVolume:(float)start target:(float)target frames:(AVAudioFrameCount)frames
                 mixer:(AVAudioMixerNode *)mixer {
    AUParameter *parameter = volumeParameter(mixer);
    AUAudioUnit *audioUnit = mixer.AUAudioUnit;
    AUScheduleParameterBlock schedule = audioUnit.scheduleParameterBlock;
    if (!parameter || !(parameter.flags & kAudioUnitParameterFlag_CanRamp) ||
        !schedule || !frames) return NO;
    parameter.value = start;
    schedule(AUEventSampleTimeImmediate, frames, parameter.address, target);
    return YES;
}

- (BOOL)startAudioCrossfade:(double)duration outgoingPosition:(double)position {
    NSError *failure = nil;
    AVAudioFile *outFile = openFloatFile(_outgoingURL, &failure);
    AVAudioFile *inFile = openFloatFile(_incomingURL, &failure);
    if (!outFile || !inFile) {
        RTRLog(@"smart remix: could not reopen Pixie exports code=%ld", (long)failure.code);
        return NO;
    }
    AVAudioFormat *format = outFile.processingFormat;
    AVAudioFormat *incomingFormat = inFile.processingFormat;
    double rate = format.sampleRate;
    AVAudioFramePosition outStart = (AVAudioFramePosition)llround(position * rate);
    AVAudioFrameCount frames = (AVAudioFrameCount)llround(duration * rate);
    if (incomingFormat.sampleRate != rate || incomingFormat.channelCount != format.channelCount ||
        !isfinite(rate) || outStart < 0 || frames == 0 || outStart + frames > outFile.length ||
        (AVAudioFramePosition)frames > inFile.length) {
        RTRLog(@"smart remix: export bounds or formats changed after preflight");
        return NO;
    }

    _engine = [AVAudioEngine new];
    _outgoingFile = outFile;
    _incomingFile = inFile;
    _outgoingNode = [AVAudioPlayerNode new];
    _incomingNode = [AVAudioPlayerNode new];
    _outgoingMixer = [AVAudioMixerNode new];
    _incomingMixer = [AVAudioMixerNode new];
    [_engine attachNode:_outgoingNode];
    [_engine attachNode:_incomingNode];
    [_engine attachNode:_outgoingMixer];
    [_engine attachNode:_incomingMixer];
    [_engine connect:_outgoingNode to:_outgoingMixer format:format];
    [_engine connect:_incomingNode to:_incomingMixer format:incomingFormat];
    [_engine connect:_outgoingMixer to:_engine.mainMixerNode format:format];
    [_engine connect:_incomingMixer to:_engine.mainMixerNode format:incomingFormat];
    _engine.mainMixerNode.outputVolume = 1.0;
    _outgoingMixer.outputVolume = 1.0;
    _incomingMixer.outputVolume = 0.0;

    atomic_store_explicit(&_outgoingFinished, false, memory_order_release);
    atomic_store_explicit(&_incomingFinished, false, memory_order_release);
    __weak typeof(self) weakSelf = self;
    [_outgoingNode scheduleSegment:outFile startingFrame:outStart frameCount:frames atTime:nil
        completionHandler:^{
            RTRAutoMixEngine *engine = weakSelf;
            if (engine) atomic_store_explicit(&engine->_outgoingFinished, true, memory_order_release);
        }];
    [_incomingNode scheduleSegment:inFile startingFrame:0 frameCount:frames atTime:nil
        completionHandler:^{
            RTRAutoMixEngine *engine = weakSelf;
            if (engine) atomic_store_explicit(&engine->_incomingFinished, true, memory_order_release);
        }];
    if (![_engine startAndReturnError:&failure]) {
        RTRLog(@"smart remix: AVAudioEngine start failed code=%ld", (long)failure.code);
        [self stopAudio];
        return NO;
    }

    double loudnessDelta = _hasActivePlan && isfinite(_activePlan.loudnessDifferenceLU)
        ? _activePlan.loudnessDifferenceLU : 0.0;
    float outgoingGain = (float)(loudnessDelta < 0.0 ? pow(10.0, loudnessDelta / 20.0) : 1.0);
    float incomingGain = (float)(loudnessDelta > 0.0 ? pow(10.0, -loudnessDelta / 20.0) : 1.0);
    outgoingGain = fmaxf(0.25f, fminf(1.0f, outgoingGain));
    incomingGain = fmaxf(0.25f, fminf(1.0f, incomingGain));
    RTRLog(@"smart remix: loudness delta=%.2f LU; gains outgoing=%.3f incoming=%.3f",
          loudnessDelta, outgoingGain, incomingGain);
    AVAudioFrameCount rampFrames = (AVAudioFrameCount)llround(duration * rate);
    if (![self scheduleVolume:outgoingGain target:0.0 frames:rampFrames mixer:_outgoingMixer] ||
        ![self scheduleVolume:0.0 target:incomingGain frames:rampFrames mixer:_incomingMixer]) {
        RTRLog(@"smart remix: mixer volume ramp unavailable; refusing unsmoothed playback");
        [self stopAudio];
        return NO;
    }
    AVAudioTime *startTime = [AVAudioTime timeWithHostTime:
        mach_absolute_time() + [AVAudioTime hostTimeForSeconds:0.05]];
    [_outgoingNode playAtTime:startTime];
    [_incomingNode playAtTime:startTime];
    return YES;
}

- (void)stopAudio {
    [_outgoingNode stop];
    [_incomingNode stop];
    [_engine stop];
    _outgoingFile = nil;
    _incomingFile = nil;
    _outgoingNode = nil;
    _incomingNode = nil;
    _outgoingMixer = nil;
    _incomingMixer = nil;
    _engine = nil;
}

- (void)beginHandback {
    [self stopAudio];
    _phase = RTRAutoMixPhaseHandingBack;
    [self publishCrossfadeState];
    _deadline = CACurrentMediaTime() + 2.0;
    _seekIssued = NO;
    _resumeIssued = NO;
    RTRLog(@"smart remix: handing back to Spotify next track at %.3fs", _mixDuration);
    id<SPTPlayer> player = (id<SPTPlayer>)_spotifyPlayer;
    [player skipToNextTrackWithOptions:nil track:_incomingTrack];
    [self pollHandback:SGPlayerState()];
}

- (void)pollHandback:(SPTPlayerState *)state {
    if (!sameTrack(state.track, _incomingTrack)) {
        if (CACurrentMediaTime() >= _deadline) {
            if (sameTrack(state.track, _outgoingTrack) && state.isPaused)
                [(id<SPTPlayer>)_spotifyPlayer resume:nil];
            [self finishWithoutResume];
        }
        return;
    }
    if (CACurrentMediaTime() >= _deadline) {
        if (state.isPaused) {
            [(id<SPTPlayer>)_spotifyPlayer seekTo:_mixDuration];
            [(id<SPTPlayer>)_spotifyPlayer resume:nil];
            RTRLog(@"smart remix: handback timed out; requested recovery at %.3fs", _mixDuration);
            [self finishRun:@"handback-timeout-resume-requested"];
        } else {
            [self finishWithoutResume];
        }
        return;
    }
    if (!state.isPaused || state.isPlaying) {
        if (_resumeIssued) [self finishRun:@"handback-verified"];
        else [(id<SPTPlayer>)_spotifyPlayer pause:nil];
        return;
    }
    if (!_seekIssued) {
        [(id<SPTPlayer>)_spotifyPlayer seekTo:_mixDuration];
        _seekIssued = YES;
        return;
    }
    if (!isfinite(state.positionAsOfTimestamp) ||
        fabs(state.positionAsOfTimestamp - _mixDuration) > 1.5) {
        if (CACurrentMediaTime() >= _deadline) [self finishWithoutResume];
        return;
    }
    [(id<SPTPlayer>)_spotifyPlayer resume:nil];
    _resumeIssued = YES;
}

- (void)stopAndRestoreSpotify:(NSString *)reason {
    if (_phase == RTRAutoMixPhaseIdle) return;
    RTRLog(@"smart remix: stopping reason=%@", reason);
    _missedPairKey = _currentPairKey;
    [self stopAudio];
    SPTPlayerState *state = SGPlayerState();
    if (_phase != RTRAutoMixPhaseHandingBack && SGPlayer() == _spotifyPlayer &&
        sameTrack(state.track, _outgoingTrack) && state.isPaused && !_resumeIssued) {
        [(id<SPTPlayer>)_spotifyPlayer resume:nil];
    }
    [self finishRun:reason];
}

- (void)finishWithoutResume {
    [self stopAudio];
    [self finishRun:@"Spotify state changed; no automatic resume"];
}

- (void)finishRun:(NSString *)reason {
    BOOL wasCrossfading = self.isCrossfading;
    [self stopTimer];
    _phase = RTRAutoMixPhaseIdle;
    if (wasCrossfading) [self publishCrossfadeState];
    _outgoingTrack = nil;
    _incomingTrack = nil;
    _spotifyPlayer = nil;
    _seekIssued = NO;
    _resumeIssued = NO;
    _crossfadeStartedAt = 0.0;
    atomic_store_explicit(&_outgoingFinished, false, memory_order_release);
    atomic_store_explicit(&_incomingFinished, false, memory_order_release);
    RTRLog(@"smart remix: finished (%@)", reason);
}

- (void)stopTimer {
    [_timer invalidate];
    _timer = nil;
}

@end

void RTRAutoMixEngineStart(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        RTRAutoMixEngine *engine = [RTRAutoMixEngine sharedEngine];
        [engine start];
        if (SGFlag(SGKeyRTRAutoMixEnabled, NO))
            [engine setEnabled:YES];
        else
            SGAutoMixSuspendForSmartRemix(NO);
    });
}

void RTRAutoMixEngineSetEnabled(BOOL enabled) {
    [[RTRAutoMixEngine sharedEngine] setEnabled:enabled];
}
#endif
