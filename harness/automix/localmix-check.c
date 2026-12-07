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

int main(void) {
    RTLocalMixReadiness state = ready();
    check(RTLocalMixMayEnter(state), "all required readiness gates permit entry");
    checkEachGateFailsClosed();

    double handoff = -1;
    check(RTLocalMixHandoffPoint(183.25, &handoff) && handoff == 183.25, "finite handoff point");
    check(!RTLocalMixHandoffPoint(0.0, &handoff), "zero duration rejected");
    check(!RTLocalMixHandoffPoint(-1.0, &handoff), "negative duration rejected");
    check(!RTLocalMixHandoffPoint(NAN, &handoff), "NaN duration rejected");
    check(!RTLocalMixHandoffPoint(INFINITY, &handoff), "infinite duration rejected");
    check(!RTLocalMixHandoffPoint(10.0, NULL), "missing output rejected");
    return failures ? 1 : 0;
}
