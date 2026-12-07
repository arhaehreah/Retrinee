#include "RTLocalMixGate.h"

#include <math.h>
#include <stddef.h>
#include <stdio.h>

static unsigned failures;

static void check(bool passed, const char *name) {
    if (passed) {
        printf("ok   %s\n", name);
        return;
    }
    fprintf(stderr, "FAIL %s\n", name);
    ++failures;
}

static RTLocalMixReadiness ready(void) {
    return (RTLocalMixReadiness){
        .debugEnabled = true,
        .dryRun = false,
        .playbackLocal = true,
        .foreground = true,
        .routeKnown = true,
        .audioSessionVerified = true,
        .transportControlsRouted = true,
        .nowPlayingProjected = true,
        .liveActivityControlsRouted = true,
        .queueProjected = true,
        .miniPlayerControlsRouted = true,
        .handbackVerified = true,
        .queueComplete = true,
        .allTracksHaveExports = true,
        .repeatOff = true,
        .sleepTimerOff = true,
        .playbackEngineAvailable = true,
    };
}

static void checkEachGateFailsClosed(void) {
    const unsigned offsets[] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16};
    for (size_t i = 0; i < sizeof(offsets) / sizeof(offsets[0]); ++i) {
        RTLocalMixReadiness state = ready();
        bool *gates[] = {
            &state.debugEnabled, &state.dryRun, &state.playbackLocal, &state.foreground,
            &state.routeKnown, &state.audioSessionVerified, &state.transportControlsRouted,
            &state.nowPlayingProjected, &state.liveActivityControlsRouted, &state.queueProjected,
            &state.miniPlayerControlsRouted, &state.handbackVerified, &state.queueComplete,
            &state.allTracksHaveExports, &state.repeatOff, &state.sleepTimerOff,
            &state.playbackEngineAvailable,
        };
        *gates[i] = !*gates[i];
        char name[64];
        snprintf(name, sizeof(name), "readiness gate %u fails closed", offsets[i]);
        check(!RTLocalMixMayEnter(state), name);
        check((RTLocalMixBlockingReasons(state) & (1u << offsets[i])) != 0, "blocking reason is reported");
    }
}

static RTLocalMixExperimentReadiness experimentReady(void) {
    return (RTLocalMixExperimentReadiness){
        .forceEnabled = true,
        .dryRun = false,
        .playbackLocal = true,
        .spotifyPlaying = true,
        .foreground = true,
        .routeKnown = true,
        .queueStable = true,
        .repeatOff = true,
        .sleepTimerOff = true,
        .allRunTracksLocalAndExported = true,
        .allRunTracksFormatCompatible = true,
        .audioSessionVerified = false,
        .remoteControlsVerified = false,
        .spotifyHandbackVerified = false,
        .runTrackCount = 3,
        .startPositionSeconds = 12.5,
        .currentTrackDurationSeconds = 180.0,
    };
}

static void checkExperimentAdmission(void) {
    RTLocalMixExperimentReadiness state = experimentReady();
    check(RTLocalMixExperimentMayEnter(state),
          "force experiment admits the three-track run without verified product integrations");
    bool *gates[] = {
        &state.forceEnabled, &state.dryRun, &state.playbackLocal, &state.spotifyPlaying, &state.foreground,
        &state.routeKnown, &state.queueStable, &state.repeatOff, &state.sleepTimerOff,
        &state.allRunTracksLocalAndExported, &state.allRunTracksFormatCompatible,
    };
    const char *names[] = {
        "force switch", "dry-run mode", "local playback", "Spotify playing", "foreground",
        "known route", "stable queue", "repeat off", "sleep timer off", "all local exports",
        "compatible source formats",
    };
    for (size_t i = 0; i < sizeof(gates) / sizeof(gates[0]); ++i) {
        RTLocalMixExperimentReadiness blocked = experimentReady();
        bool *blockedGates[] = {
            &blocked.forceEnabled, &blocked.dryRun, &blocked.playbackLocal, &blocked.spotifyPlaying, &blocked.foreground,
            &blocked.routeKnown, &blocked.queueStable, &blocked.repeatOff, &blocked.sleepTimerOff,
            &blocked.allRunTracksLocalAndExported, &blocked.allRunTracksFormatCompatible,
        };
        *blockedGates[i] = i == 1;
        char name[80];
        snprintf(name, sizeof(name), "experiment refuses missing %s", names[i]);
        check(!RTLocalMixExperimentMayEnter(blocked), name);
    }
    state.runTrackCount = 2;
    check(!RTLocalMixExperimentMayEnter(state), "experiment requires at least three tracks");
    state = experimentReady();
    state.allRunTracksFormatCompatible = false;
    check(!RTLocalMixExperimentMayEnter(state), "experiment rejects incompatible source formats");
    state = experimentReady();
    state.startPositionSeconds = NAN;
    check(!RTLocalMixExperimentMayEnter(state), "experiment rejects unknown start position");
}

static void checkHandbackPlans(void) {
    RTLocalMixHandbackPlan plan = {0};
    check(RTLocalMixPlanHandback(RTLocalMixExitPause, 1, 3, 42.0, 0, 190, 200, true, true, &plan) &&
          plan.targetIndex == 1 && plan.targetPositionSeconds == 42.0 && !plan.shouldPlay,
          "pause hands back current track paused at local position");
    check(RTLocalMixPlanHandback(RTLocalMixExitNext, 0, 3, 50.0, 0, 180, 200, true, true, &plan) &&
          plan.targetIndex == 1 && plan.targetPositionSeconds == 0 && plan.shouldPlay,
          "next hands back to following local track");
    check(RTLocalMixPlanHandback(RTLocalMixExitNext, 2, 3, 100.0, 0, 200, 200, true, true, &plan) &&
          plan.targetIndex == 3 && plan.targetPositionSeconds == 0 && plan.shouldPlay,
          "next hands back to track after local run");
    check(RTLocalMixPlanHandback(RTLocalMixExitNext, 2, 3, 100.0, 0, 200, 200, true, false, &plan) &&
          plan.targetIndex == 2 && plan.targetPositionSeconds == 200 && !plan.shouldPlay,
          "next at exhausted queue stops at final track end");
    check(RTLocalMixPlanHandback(RTLocalMixExitPrevious, 2, 3, 50.0, 0, 200, 200, true, true, &plan) &&
          plan.targetIndex == 1 && plan.targetPositionSeconds == 0 && plan.shouldPlay,
          "previous hands back to prior local track");
    check(RTLocalMixPlanHandback(RTLocalMixExitPrevious, 0, 3, 50.0, 0, 180, 200, true, true, &plan) &&
          plan.useSpotifyPrevious && plan.targetIndex == -1 && plan.shouldPlay,
          "previous from first local track uses Spotify previous command");
    check(RTLocalMixPlanHandback(RTLocalMixExitSeek, 1, 3, 50.0, 27.5, 180, 200, true, true, &plan) &&
          plan.targetIndex == 1 && plan.targetPositionSeconds == 27.5 && plan.shouldPlay,
          "seek hands back to requested local position");
    check(RTLocalMixPlanHandback(RTLocalMixExitRunEnd, 2, 3, 200, 0, 200, 200, true, true, &plan) &&
          plan.targetIndex == 3 && plan.targetPositionSeconds == 0 && plan.shouldPlay,
          "run end hands back to next Spotify track");
    check(RTLocalMixPlanHandback(RTLocalMixExitNonLocalNext, 2, 3, 200, 0, 200, 200, true, true, &plan) &&
          plan.targetIndex == 3 && plan.targetPositionSeconds == 0 && plan.shouldPlay,
          "non-local next hands back to next Spotify track");
    check(RTLocalMixPlanHandback(RTLocalMixExitQueueChanged, 1, 3, 42, 0, 180, 200, true, true, &plan) &&
          plan.targetIndex == 1 && plan.targetPositionSeconds == 42 && plan.shouldPlay,
          "queue change hands back to current local track position");
    check(RTLocalMixPlanHandback(RTLocalMixExitRouteChanged, 1, 3, 42, 0, 180, 200, true, true, &plan) &&
          plan.targetIndex == 1 && plan.targetPositionSeconds == 42 && plan.shouldPlay,
          "route change hands back to current local track position");
    check(RTLocalMixPlanHandback(RTLocalMixExitWatchdog, 1, 3, 42, 0, 180, 200, true, true, &plan) &&
          plan.targetIndex == 1 && plan.targetPositionSeconds == 42 && plan.shouldPlay,
          "watchdog hands back to current local track position");
    check(RTLocalMixPlanHandback(RTLocalMixExitError, 1, 3, 42, 0, 180, 200, true, true, &plan) &&
          plan.targetIndex == 1 && plan.targetPositionSeconds == 42 && plan.shouldPlay,
          "error hands back to current local track position");
    check(RTLocalMixPlanHandback(RTLocalMixExitInterruption, 1, 3, 42, 0, 180, 200, true, true, &plan) &&
          plan.targetIndex == 1 && plan.targetPositionSeconds == 42 && !plan.shouldPlay,
          "interruption hands back paused at current position");
    check(!RTLocalMixPlanHandback(RTLocalMixExitSeek, 1, 3, 50, NAN, 180, 200, true, true, &plan),
          "handback rejects invalid seek position");
    check(!RTLocalMixPlanHandback(RTLocalMixExitError, 3, 3, 50, 0, 180, 200, true, true, &plan),
          "handback rejects out-of-run track index");
}

int main(void) {
    RTLocalMixReadiness state = ready();
    check(RTLocalMixMayEnter(state), "all required readiness gates permit entry");
    checkEachGateFailsClosed();
    checkExperimentAdmission();
    checkHandbackPlans();

    double handoff = -1;
    check(RTLocalMixHandoffPoint(183.25, &handoff) && handoff == 183.25, "finite handoff point");
    check(!RTLocalMixHandoffPoint(0.0, &handoff), "zero duration rejected");
    check(!RTLocalMixHandoffPoint(-1.0, &handoff), "negative duration rejected");
    check(!RTLocalMixHandoffPoint(NAN, &handoff), "NaN duration rejected");
    check(!RTLocalMixHandoffPoint(INFINITY, &handoff), "infinite duration rejected");
    check(!RTLocalMixHandoffPoint(10.0, NULL), "missing output rejected");
    return failures ? 1 : 0;
}
