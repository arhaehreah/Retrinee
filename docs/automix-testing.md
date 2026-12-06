# AutoMix analysis and handoff testing

The current implementation is analysis/planning plus a debug-only handoff probe. It does not render or play an AutoMix transition.

## Step A: analysis and planning

On Linux or macOS, run the portable analyzer/planner tests:

```sh
sh harness/automix/core-check.sh
```

They cover synthetic click tracks at 100, 120, 124 and 128 BPM and half/double time, beat-grid stability, loudness response, key classification, planner fallbacks, and quality-gate metric thresholds. The quality-gate tests exercise the portable measurement predicate; they do not render audio or prove audible quality.

On macOS with Xcode and an iOS Simulator, build the export-index/cache harness:

```sh
sh harness/automix/analysis-check.sh
sh harness/automix/analysis-check.sh <SIMULATOR-UDID>
```

The first command builds the app; the second also installs and launches it. This harness tests the read-only Pixie export-index lookup, path validation, cache round-trip, and source-fingerprint invalidation. Its fixture is not valid audio, so it does not test `AVAudioFile` decoding or analysis of a real export.

The app's analysis is opportunistic: AutoMix must be enabled; Spotify must be playing locally in the foreground; both tracks must have indexed Pixie M4A exports; Low Power Mode must be off and thermal state below serious. Missing exports, decode errors, or unavailable analysis leave Spotify's transition unchanged. The queue's “Planned: …” indicator is not an active mix.

## Step B: direct local-audio handoff probe

See [automix-spike.md](./automix-spike.md) for the probe's procedure, limitations, and current verdict. Run it only on a test device with a FLEX build and a track whose seek position can safely be changed. The probe pauses Spotify, plays four seconds from the current Pixie M4A through a private `AVAudioEngine`, then seeks and resumes Spotify; it is not safe to treat as a transparent playback test.

## Not covered yet

There is no production transition renderer, two-deck engine, real-time transition indicator, loop extender, per-deck processing, or handoff state machine. Those belong to the deferred Step C and must not be inferred from these tests. The simulator and device behaviors still require Apple-platform validation; the portable harness alone is not a release qualification.
