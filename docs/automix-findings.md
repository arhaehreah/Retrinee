# AutoMix findings

Evidence reviewed 2026-12-06. This is a findings document only; no feature code is changed.
Implementation scope, if approved later: extend `tweak/Sources/Shared/AutoMix/` and reuse
`harness/automix/`. Do not add a parallel AutoMix module or change supported-version checks,
Pixie, WireGuard, or UI-mode selection.

## What AutoMix already does

- **Spotify preferences and styles.** `AutoMix.x` reads and writes Spotify's
  `audioAutomix`, `audioCrossfade`, and `audioCrossfadeTime` preferences through
  `SGSpotifyPreferences()`. It checks the getter/setter ABI on
  `_TtC31Preferences_CorePreferencesImpl28SPTPreferencesImplementation` before enabling
  the preference hooks. `SGAutoMixApply` saves the three original values under
  `SGKeyAutoMixSaved` when enabled and restores them when disabled. `applyStyle` leaves
  crossfade on: Crossfade is Automix off; Beat-matched and Adaptive are Automix on.
  The default crossfade time is 5000 ms, and changes are written to Spotify's shared
  Playback preferences. (`tweak/Sources/Shared/AutoMix/AutoMix.x`: `SGTransitionSettingsRead`,
  `SGTransitionSettingsWrite`, `SGAutoMixApply`, `applyStyle`, `%hook
  _TtC31Preferences_CorePreferencesImpl28SPTPreferencesImplementation`;
  `tweak/Sources/Shared/SpotifyPrefs/SpotifyPrefs.h`: `SGSpotifyPreferences`.)

- **What Adaptive decides.** `SGAutoMixAdaptiveController.playerStateDidReport:` examines
  the current and first future `SPTPlayerTrack`; when either URI or their combined metadata
  count changes, it writes a new global Spotify crossfade time for that pair. It reads
  `automix.fade_out_cuepoint.tempo` from the outgoing track,
  `automix.fade_in_cuepoint.tempo` from the incoming track, and each track's `duration`
  (milliseconds). `SGAdaptiveBlendMilliseconds` folds half/double tempos into 80–160 BPM,
  uses four outgoing bars when tempos are close (two bars when the ratio exceeds 1.10),
  chooses a 3000 ms quick fade when the ratio exceeds 1.25. If outgoing tempo is missing,
  it falls back to duration-based timing; if only incoming tempo is missing, it uses four
  outgoing bars. It rounds/clamps to whole seconds in the 2–12 s range and caps at 15% of
  the shorter track when both durations are known. It does not move cue points, calculate
  a transition start beat, time-stretch, or re-key audio. The write sets both
  `audioAutomix` and `audioCrossfade` true; Spotify still performs the transition.
  (`tweak/Sources/Shared/AutoMix/AutoMix.x`: `SGAutoMixAdaptiveController`,
  `metadataNumber`, `startAdaptive`; `tweak/Sources/Shared/AutoMix/AutoMixAdaptive.h`:
  `SGAdaptiveFoldTempo`, `SGAdaptiveBlendMilliseconds`.)

- **Transition facts and their source.** `SGTransitionFacts` is a cached, immutable
  playing-to-first-future pair: `fromURI`, `fromUID`, `toURI`, `toUID`, `kind`,
  `timesKnown`, and `outStart`, `outEnd`, `inStart`, `inEnd` in recording seconds.
  `SGAutoMixRefreshTransition` gets identity and metadata from
  `SPTPlayerState.track`/`.future` (`SPTPlayerTrack.URI`, `.UID`, `.metadata`) and gets
  the three settings from `SGTransitionSettingsRead`. It only publishes facts for local
  playback, a non-repeating track, a known enabled transition, and a playlist context.
  For Crossfade, it derives the outgoing window from `duration - audioCrossfadeTime` to
  `duration`, and the incoming window from zero to the smaller of the fade time and
  incoming duration. For Spotify Automix, it requires `automix.mode == "default"` and
  both tracks' cue-point positions and tempos; it labels the pair
  `SGTransitionKindSpotifyAutomix` but deliberately leaves all times unknown. A cue point
  is not a proven fade boundary. (`tweak/Sources/Shared/AutoMix/SGTransitionFacts.h`:
  `SGTransitionFacts`; `tweak/Sources/Shared/AutoMix/SGTransitionFacts.m`:
  `metadata`, `derive`, `SGAutoMixRefreshTransition`.)

- **Other metadata.** Cue-point positions and BPM are read from Spotify's
  `automix.*` track metadata, but are not exposed as properties on `SGTransitionFacts`.
  Adaptive uses the two tempo fields and the two durations only. No key or loudness field
  is read by `SGTransitionFacts` or `SGAdaptiveBlendMilliseconds`. The diagnostic probe
  in `AutoMix.x` logs available `automix.*` and `md_*` keys for the current/next tracks;
  that logging does not make those values part of the facts or Adaptive decision.
  (`AutoMix.x`: `automixKeys`, `trackLine`, `SGAutoMixProbe.playerStateDidReport:`,
  `SGAutoMixAdaptiveController.playerStateDidReport:`; `AutoMixAdaptive.h`:
  `SGAdaptiveBlendMilliseconds`.)

- **Settings, preview, and tests.** `AutoMixSettings.m` owns the switch/style/blend-length
  rows and the existing redesigned-player options `SGKeyAutoMixShowProgress`,
  `SGKeyAutoMixShowQueue`, and `SGKeyAutoMixArtwork`. `AutoMixPreview.m` draws a
  settings-based preview; it is not a measured or scheduled transition. `harness/automix/check.sh`
  builds `check.m` against `SGTransitionFacts.m` and checks fact derivation, caching,
  malformed/missing metadata, and the unknown-time Automix case.
  `harness/automix/adaptive-check.c` exercises Adaptive's tempo/duration decisions.
  `harness/automix/preference-compat.sh` and `preference-compat.m` exercise the shared
  `SpotifyPrefs` capture and Lossless quality-setter ABI guards; they do not directly test
  AutoMix's three preference selectors. `harness/player/automix-scenario.m`,
  `automix-mutation-check.py`, and `stubs-automix.m` support player/UI scenarios.
  (`tweak/Sources/Shared/AutoMix/AutoMixSettings.m`: `SGAutoMixSettingsPage`;
  `AutoMixPreview.m`: `SGAutoMixPreview.reload`, `drawCurves`.)

## Audio tap: what it can and cannot separate

`SpeedPitch.x` attaches `AudioUnitAddRenderNotify` to Spotify's music output unit. Its
`rendered` callback processes `kAudioUnitRenderAction_PostRender` buffers; in the normal
path, Spotify's mixer has already produced the output buffer. `shiftInPlace` passes those
buffers through `SGTimePitchProcess`, and the output-effects callback also receives that
same output. The pull path likewise asks the output's own mixer for samples; it is not a
per-track decoder tap. (`tweak/Sources/Shared/Player/SpeedPitch.x`: `rendered`,
`shiftInPlace`, `pullMixer`, `pullChain`, `feed`; `tweak/Sources/Shared/Player/SGTimePitch.m`:
`SGTimePitchProcess`; `docs/lossless-playback.md`: “Exact PCM integration point”.)

Therefore:

- **Per-track EQ:** impossible at this tap while Spotify is overlapping tracks; only an EQ
  of the already-combined mix is available. There is no separate incoming/outgoing PCM
  stream here. (`SpeedPitch.x`: `rendered`, `shiftInPlace`.)
- **Per-track rate ramps:** `SGTimePitchSetRate` changes the one processed output, so a
  rate ramp here affects both audible tracks together; it cannot ramp just the incoming
  or outgoing track. (`tweak/Sources/Shared/Player/SGTimePitch.m`: `SGTimePitchSetRate`,
  `SGTimePitchProcess`.)
- **Loop-extend during Spotify overlap:** repeating captured output would repeat the
  combined mix, including whichever incoming material is already present. The tap cannot
  extend only the outgoing deck while letting Spotify's incoming deck continue.
  (`SpeedPitch.x`: `rendered`; `SGTimePitch.m`: `SGTimePitchProcess`.)

## Steering Spotify's own transition

The only verified steering surface in this module is the three global preference values
above. `SPTPlayer.h` exposes player state, queue/skip controls, and `seekTo:` for the
current player; `SPTPlayerTrack` exposes identity, metadata, and provider, not an incoming
start offset or transition plan. The reviewed headers contain no setter for incoming
seek-on-start, outgoing trim, or a transition trigger. A prior queue-write experiment
accepted a queue write but Spotify dropped its transition fields and used its own timing.
Thus merely hooking a queue setter does not establish a controllable transition contract.
(`tweak/Sources/Headers/SPTPlayer.h`: `SPTPlayer`, `SPTPlayerTrack`;
`docs/parity.md`: “Apple Music's AutoMix planning the transitions”;
`tweak/Sources/Shared/AutoMix/AutoMix.x`: `SGTransitionSettingsWrite`.)

| Requested control | What is available |
|---|---|
| Incoming start offset / seek-on-start | No verified field or selector. `seekTo:` seeks the current player, not the queued incoming item. (`tweak/Sources/Headers/SPTPlayer.h`: `seekTo:`; `tweak/Sources/Shared/AutoMix/SGTransitionFacts.m`: `derive`.) |
| Outgoing trim point | No independent trim control. Crossfade's end is inferred from track `duration`; Automix cue positions are read-only metadata in this code. (`tweak/Sources/Shared/AutoMix/SGTransitionFacts.m`: `derive`; `tweak/Sources/Shared/AutoMix/AutoMix.x`: `SGAutoMixProbe.playerStateDidReport:`.) |
| Fade duration | `audioCrossfadeTime` is writable, but global. Adaptive updates that global duration when the current/next pair changes; it does not supply a per-track fade curve. (`tweak/Sources/Shared/AutoMix/AutoMix.x`: `SGTransitionSettingsWrite`, `SGAutoMixSetSeconds`, `SGAutoMixAdaptiveController.playerStateDidReport:`.) |
| Transition trigger time / bar-aligned start | No explicit trigger-time or start-beat setter found. Player reports and duration/cue metadata can inform a display or an inferred boundary, but do not schedule Spotify's transition. (`tweak/Sources/Shared/AutoMix/AutoMixAdaptive.h`: `SGAdaptiveBlendMilliseconds`; `tweak/Sources/Shared/AutoMix/SGTransitionFacts.m`: `derive`; `tweak/Sources/Headers/SPTPlayer.h`: `SPTPlayer`.) |

These are source/API findings, not proof that no private implementation exists in every
Spotify binary. A hook is actionable only if a real method/field is verified for a supported
binary and shown to affect playback; the queue-write observation is contrary evidence for
that route. (`SPTPlayer.h`; `docs/parity.md`; `SGTransitionFacts.m`: `derive`.)

## Pixie files and an independent two-deck player

Pixie's offline cache is not currently a local-file playback API. `SAPExportTrackFromCache`
locates cache candidates, validates them, and writes a complete Ogg export;
`SAPExportValidExistingAudio` checks M4A exports with `AVURLAsset.playable`.
`SAPQueueM4AConversion` and
`SAPExportOggToM4A` produce Apple M4A from Ogg. These exports establish that a local,
validated media file can be produced from some Pixie downloads; they do not establish that
every offline cache is exportable or directly readable by `AVAudioFile`/`AVAssetReader`.
(`NativeDownloads/src/Export/TrackCacheExport.m`: `SAPExportValidExistingAudio`,
`writeExportFile`, `SAPExportTrackFromCache`; `NativeDownloads/src/Export/M4AConversionQueue.m`:
`SAPQueueM4AConversion`; `NativeDownloads/src/Export/M4AExport.m`:
`SAPExportOggToM4A`.)

The local decoder harness demonstrates file decoding/seek behavior for generated FLAC and
ALAC fixtures with `ExtAudioFile` and `AVAssetReader`, not Pixie's exported media or
playback through `AVAudioEngine`. It records simulator-only results and explicitly does not
prove background playback, handoff, or older-device behavior. A decoder test using the
actual local M4A output is therefore a prerequisite; Ogg needs a Vorbis-capable decoder.
(`harness/lossless/README.md`; `harness/lossless/main.m`; `docs/lossless-playback.md`.)

No current AutoMix or Pixie playback path owns a private `AVAudioEngine`. Such a player
would need one audible owner at a time; a handoff must preserve or deliberately replace
Spotify's current occurrence/position and queue semantics, publish accurate Now Playing
metadata and playback clock, and route play/pause/seek/next/previous and interruptions to
the owning deck. Retrine's Live Activity samples Spotify's `SPTPlayerState` and its intents
send commands back to Spotify, while `NowPlayingExtras.x` augments
`MPNowPlayingInfoCenter` data; neither currently follows a private engine. Returning to
Spotify also needs a verified position/queue reconciliation and no audible overlap.
(`docs/lossless-sources.md`: “Playback design to prove”;
`tweak/Sources/Shared/LiveActivity/LiveActivity.x`: player-state update and intent handlers;
`tweak/Sources/Shared/LiveActivity/LiveActivityShared.swift`: playback intents;
`tweak/Sources/Shared/Player/NowPlayingExtras.x`: `MPNowPlayingInfoCenter` hook;
`tweak/Sources/Headers/SPTPlayer.h`: `seekTo:`, skip and transport commands.)

## Transition indicator UI and “in progress”

- `PlayerQueue.m` already implements `blendInto:`. It labels the first Playing Next row
  “Spotify AutoMix” when the kind is known, or “Crossfade, N s”; it observes
  `SGAutoMixTransitionDidChangeNotification` and refreshes the visible queue. It is the
  most direct place for a transition badge/label. (`tweak/Sources/Redesigned/Player/PlayerQueue.m`:
  `blendInto:`, `showBlend`.)
- `PlayerMix.h` already declares `SGRPlayerMixSliderLaidOut`; `PlayerMix.x` uses known
  windows for the outgoing/incoming progress bands and crossfade artwork stage.
  `PlayerControls.x` hands laid-out sliders to that implementation. A compact indicator
  can reuse this pipeline for known Crossfade windows, but Spotify Automix has
  `timesKnown == NO`, so it cannot produce a timed band. (`tweak/Sources/Redesigned/Player/PlayerMix.h`:
  `SGRPlayerMixSliderLaidOut`; `PlayerMix.x`: `reconcile`, `SGRPlayerMixSliderLaidOut`,
  `SGRMixStage`; `SGTransitionFacts.m`: `derive`.)
- `NowPlayingBar.x` identifies and positions the bar's thin progress view and already has
  a queue button on the iPad capsule. A redesign-only badge or progress-line treatment can
  be placed there and driven by the existing AutoMix facts/notifications; it is not
  implemented there today. (`tweak/Sources/Redesigned/NowPlayingBar/NowPlayingBar.x`:
  `styleNowPlayingBar`, `sg_progress`, `makeCapsuleButtons`, `kQueueId`.)
- `SGTransitionFacts` says what transition is upcoming; it has no active/in-progress
  state, mix percentage, or trigger timestamp. `PlayerMix.x` separately infers arrival and
  display progress from player reports for known Crossfades (`sg_arrived`, `SGRMixPhase`,
  `frame:`); this is UI-side inference, not confirmation from Spotify's mixer. No
  equivalent timed inference is available for Spotify Automix's unknown windows.
  (`SGTransitionFacts.h`; `PlayerMix.x`: `reconcile`, `SGRMixStage.frame:`.)

## Feasibility verdict

- **Tier 1 — steer native transitions plus indicator:** **Partial.** Adaptive per-pair
  duration is already implemented, and the queue indicator is already present. A
  redesign indicator can be extended in the existing queue/player/bar paths. Per-track
  cue-point writes, bar-aligned start scheduling, and independent trim/seek-on-start are
  not supported by the verified surfaces; only global crossfade time can be steered.
  (`tweak/Sources/Shared/AutoMix/AutoMix.x`: `SGAutoMixAdaptiveController.playerStateDidReport:`;
  `tweak/Sources/Redesigned/Player/PlayerQueue.m`: `blendInto:`;
  `tweak/Sources/Shared/AutoMix/SGTransitionFacts.m`: `derive`.)
- **Tier 2 — per-track DJ blend inside Spotify:** **Infeasible with current access.**
  The render tap sees the mixed output, not per-stream audio. Reclassify only if real
  incoming/outgoing stream access is demonstrated in a supported Spotify binary.
  (`tweak/Sources/Shared/Player/SpeedPitch.x`: `rendered`, `shiftInPlace`;
  `tweak/Sources/Shared/Player/SGTimePitch.m`: `SGTimePitchProcess`.)
- **Tier 3 — private two-deck `AVAudioEngine` for Pixie downloads:** **Conditionally
  feasible, not verified or implemented.** Pixie's local M4A export gives a plausible
  decode input for eligible downloads, but direct cache decode, `AVAudioEngine` playback,
  and ownership handoff remain unproven. Keep it behind a feature flag and have the
  existing AutoMix module own its settings/coordinator; do not make a parallel AutoMix
  settings or UI system. First validate a real exported file, then the audio session,
  queue/clock handoff, Now Playing, Live Activity, and lock-screen controls.
  (`NativeDownloads/src/Export/TrackCacheExport.m`: `SAPExportTrackFromCache`;
  `NativeDownloads/src/Export/M4AExport.m`: `SAPExportOggToM4A`;
  `harness/lossless/README.md`; `docs/lossless-sources.md`: “Playback design to prove”;
  `tweak/Sources/Shared/LiveActivity/LiveActivity.x`.)
