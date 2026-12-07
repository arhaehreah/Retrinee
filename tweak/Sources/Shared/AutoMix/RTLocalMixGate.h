#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    RTLocalMixBlockedDebugOff = 1u << 0,
    RTLocalMixBlockedDryRun = 1u << 1,
    RTLocalMixBlockedRemotePlayback = 1u << 2,
    RTLocalMixBlockedBackground = 1u << 3,
    RTLocalMixBlockedUnknownRoute = 1u << 4,
    RTLocalMixBlockedUnverifiedAudioSession = 1u << 5,
    RTLocalMixBlockedUnroutedControls = 1u << 6,
    RTLocalMixBlockedUnprojectedNowPlaying = 1u << 7,
    RTLocalMixBlockedUnroutedLiveActivity = 1u << 8,
    RTLocalMixBlockedUnprojectedQueue = 1u << 9,
    RTLocalMixBlockedUnroutedMiniPlayer = 1u << 10,
    RTLocalMixBlockedUnverifiedHandback = 1u << 11,
    RTLocalMixBlockedIncompleteQueue = 1u << 12,
    RTLocalMixBlockedMissingExport = 1u << 13,
    RTLocalMixBlockedRepeatEnabled = 1u << 14,
    RTLocalMixBlockedSleepTimer = 1u << 15,
    RTLocalMixBlockedPlaybackEngineUnavailable = 1u << 16
} RTLocalMixBlocker;

typedef struct {
    bool debugEnabled;
    bool dryRun;
    bool playbackLocal;
    bool foreground;
    bool routeKnown;
    bool audioSessionVerified;
    bool transportControlsRouted;
    bool nowPlayingProjected;
    bool liveActivityControlsRouted;
    bool queueProjected;
    bool miniPlayerControlsRouted;
    bool handbackVerified;
    bool queueComplete;
    bool allTracksHaveExports;
    bool repeatOff;
    bool sleepTimerOff;
    bool playbackEngineAvailable;
} RTLocalMixReadiness;

uint32_t RTLocalMixBlockingReasons(RTLocalMixReadiness readiness);
bool RTLocalMixMayEnter(RTLocalMixReadiness readiness);
bool RTLocalMixHandoffPoint(double trackDurationSeconds, double *positionSeconds);

typedef struct {
    bool forceEnabled;
    bool dryRun;
    bool playbackLocal;
    bool spotifyPlaying;
    bool foreground;
    bool routeKnown;
    bool queueStable;
    bool repeatOff;
    bool sleepTimerOff;
    bool allRunTracksLocalAndExported;
    bool allRunTracksFormatCompatible;
    bool audioSessionVerified;
    bool remoteControlsVerified;
    bool spotifyHandbackVerified;
    size_t runTrackCount;
    double startPositionSeconds;
    double currentTrackDurationSeconds;
} RTLocalMixExperimentReadiness;

typedef enum {
    RTLocalMixExitPause,
    RTLocalMixExitNext,
    RTLocalMixExitPrevious,
    RTLocalMixExitSeek,
    RTLocalMixExitRunEnd,
    RTLocalMixExitError,
    RTLocalMixExitNonLocalNext,
    RTLocalMixExitQueueChanged,
    RTLocalMixExitRouteChanged,
    RTLocalMixExitInterruption,
    RTLocalMixExitWatchdog
} RTLocalMixExitReason;

typedef struct {
    int32_t targetIndex;
    double targetPositionSeconds;
    bool shouldPlay;
    bool useSpotifyPrevious;
} RTLocalMixHandbackPlan;

bool RTLocalMixExperimentMayEnter(RTLocalMixExperimentReadiness readiness);
bool RTLocalMixPlanHandback(RTLocalMixExitReason reason, size_t currentIndex, size_t runTrackCount,
                            double currentPositionSeconds, double seekPositionSeconds,
                            double currentTrackDurationSeconds, double finalTrackDurationSeconds,
                            bool wasPlaying, bool hasTrackAfterRun, RTLocalMixHandbackPlan *plan);

#ifdef __cplusplus
}
#endif
