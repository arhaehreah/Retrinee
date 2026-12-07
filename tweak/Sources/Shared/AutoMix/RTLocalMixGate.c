#include "RTLocalMixGate.h"

#include <math.h>

uint32_t RTLocalMixBlockingReasons(RTLocalMixReadiness readiness) {
    uint32_t blockers = 0;
    if (!readiness.debugEnabled) blockers |= RTLocalMixBlockedDebugOff;
    if (readiness.dryRun) blockers |= RTLocalMixBlockedDryRun;
    if (!readiness.playbackLocal) blockers |= RTLocalMixBlockedRemotePlayback;
    if (!readiness.foreground) blockers |= RTLocalMixBlockedBackground;
    if (!readiness.routeKnown) blockers |= RTLocalMixBlockedUnknownRoute;
    if (!readiness.audioSessionVerified) blockers |= RTLocalMixBlockedUnverifiedAudioSession;
    if (!readiness.transportControlsRouted) blockers |= RTLocalMixBlockedUnroutedControls;
    if (!readiness.nowPlayingProjected) blockers |= RTLocalMixBlockedUnprojectedNowPlaying;
    if (!readiness.liveActivityControlsRouted) blockers |= RTLocalMixBlockedUnroutedLiveActivity;
    if (!readiness.queueProjected) blockers |= RTLocalMixBlockedUnprojectedQueue;
    if (!readiness.miniPlayerControlsRouted) blockers |= RTLocalMixBlockedUnroutedMiniPlayer;
    if (!readiness.handbackVerified) blockers |= RTLocalMixBlockedUnverifiedHandback;
    if (!readiness.queueComplete) blockers |= RTLocalMixBlockedIncompleteQueue;
    if (!readiness.allTracksHaveExports) blockers |= RTLocalMixBlockedMissingExport;
    if (!readiness.repeatOff) blockers |= RTLocalMixBlockedRepeatEnabled;
    if (!readiness.sleepTimerOff) blockers |= RTLocalMixBlockedSleepTimer;
    if (!readiness.playbackEngineAvailable) blockers |= RTLocalMixBlockedPlaybackEngineUnavailable;
    return blockers;
}

bool RTLocalMixMayEnter(RTLocalMixReadiness readiness) {
    return RTLocalMixBlockingReasons(readiness) == 0;
}

bool RTLocalMixHandoffPoint(double trackDurationSeconds, double *positionSeconds) {
    if (!positionSeconds || !isfinite(trackDurationSeconds) || trackDurationSeconds <= 0.0) return false;
    *positionSeconds = trackDurationSeconds;
    return true;
}
