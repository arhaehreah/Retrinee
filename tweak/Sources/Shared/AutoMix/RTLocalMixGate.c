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

bool RTLocalMixExperimentMayEnter(RTLocalMixExperimentReadiness readiness) {
    /* This device experiment bypasses only unverified session, control-routing and hand-back readiness. */
    return readiness.forceEnabled &&
        !readiness.dryRun &&
        readiness.playbackLocal &&
        readiness.spotifyPlaying &&
        readiness.foreground &&
        readiness.routeKnown &&
        readiness.queueStable &&
        readiness.repeatOff &&
        readiness.sleepTimerOff &&
        readiness.allRunTracksLocalAndExported &&
        readiness.allRunTracksFormatCompatible &&
        readiness.runTrackCount >= 3 &&
        isfinite(readiness.startPositionSeconds) &&
        readiness.startPositionSeconds >= 0.0 &&
        isfinite(readiness.currentTrackDurationSeconds) &&
        readiness.startPositionSeconds < readiness.currentTrackDurationSeconds;
}

bool RTLocalMixPlanHandback(RTLocalMixExitReason reason, size_t currentIndex, size_t runTrackCount,
                            double currentPositionSeconds, double seekPositionSeconds,
                            double currentTrackDurationSeconds, double finalTrackDurationSeconds,
                            bool wasPlaying, bool hasTrackAfterRun, RTLocalMixHandbackPlan *plan) {
    if (!plan || !runTrackCount || runTrackCount > INT32_MAX || currentIndex >= runTrackCount ||
        !isfinite(currentPositionSeconds) || currentPositionSeconds < 0.0 ||
        !isfinite(currentTrackDurationSeconds) || currentTrackDurationSeconds <= 0.0 ||
        currentPositionSeconds > currentTrackDurationSeconds) return false;

    RTLocalMixHandbackPlan result = {
        .targetIndex = (int32_t)currentIndex,
        .targetPositionSeconds = currentPositionSeconds,
        .shouldPlay = wasPlaying,
        .useSpotifyPrevious = false,
    };

    switch (reason) {
        case RTLocalMixExitPause:
            result.shouldPlay = false;
            break;
        case RTLocalMixExitNext:
            if (currentIndex + 1 < runTrackCount) {
                result.targetIndex = (int32_t)(currentIndex + 1);
                result.targetPositionSeconds = 0.0;
            } else if (hasTrackAfterRun) {
                result.targetIndex = (int32_t)runTrackCount;
                result.targetPositionSeconds = 0.0;
            } else {
                if (!isfinite(finalTrackDurationSeconds) || finalTrackDurationSeconds <= 0.0) return false;
                result.targetIndex = (int32_t)(runTrackCount - 1);
                result.targetPositionSeconds = finalTrackDurationSeconds;
                result.shouldPlay = false;
            }
            break;
        case RTLocalMixExitPrevious:
            if (currentIndex) {
                result.targetIndex = (int32_t)(currentIndex - 1);
                result.targetPositionSeconds = 0.0;
            } else {
                result.targetIndex = -1;
                result.targetPositionSeconds = 0.0;
                result.useSpotifyPrevious = true;
            }
            break;
        case RTLocalMixExitSeek:
            if (!isfinite(seekPositionSeconds) || seekPositionSeconds < 0.0 ||
                seekPositionSeconds > currentTrackDurationSeconds) return false;
            result.targetPositionSeconds = seekPositionSeconds;
            break;
        case RTLocalMixExitRunEnd:
        case RTLocalMixExitNonLocalNext:
            if (hasTrackAfterRun) {
                result.targetIndex = (int32_t)runTrackCount;
                result.targetPositionSeconds = 0.0;
            } else {
                if (!isfinite(finalTrackDurationSeconds) || finalTrackDurationSeconds <= 0.0) return false;
                result.targetIndex = (int32_t)(runTrackCount - 1);
                result.targetPositionSeconds = finalTrackDurationSeconds;
                result.shouldPlay = false;
            }
            break;
        case RTLocalMixExitError:
        case RTLocalMixExitQueueChanged:
        case RTLocalMixExitRouteChanged:
        case RTLocalMixExitWatchdog:
            break;
        case RTLocalMixExitInterruption:
            result.shouldPlay = false;
            break;
        default:
            return false;
    }

    *plan = result;
    return true;
}
