#if SG_DRIVER
#import "RTRAutoMixSettingsVC.h"
#import "Core/SGCore.h"
#import "Core/SGPrefs.h"
#import "RTRAutoMixEngine.h"
#import "RTMixPlanner.h"
#import "SGLocalMixDebug.h"

@implementation RTRAutoMixSettingsVC
@end

UIViewController *RTRAutoMixSettingsPage(void) {
    SGModRow *localMixDebug = SGOptionRow(
        SGL(@"settings.automix.localmix.debug.title", @"Local Mix debug"),
        SGL(@"settings.automix.localmix.debug.subtitle", @"Debug build only. Off by default; playback changes require the experimental switch."),
        SGKeyLocalMixDebugEnabled);
    localMixDebug.changed = ^(BOOL on) {
        SGLocalMixDebugSetEnabled(on);
    };

    SGModRow *enabled = SGOptionRow(
        SGL(@"settings.smart_automix.enable.title", @"Enable Smart AutoMix"),
        SGL(@"settings.smart_automix.enable.subtitle", @"Experimental. Mixes indexed Pixie M4A exports instead of Spotify audio, temporarily taking precedence over Spotify AutoMix and Crossfade."),
        SGKeyRTRAutoMixEnabled);
    enabled.changed = ^(BOOL on) {
        RTRAutoMixEngineSetEnabled(on);
    };
    enabled.waitsOn = SGKeyLocalMixDebugEnabled;

    NSArray<NSString *> *styles = @[
        SGL(@"settings.smart_automix.style.default", @"Default"),
        SGL(@"settings.smart_automix.style.pop", @"Pop"),
        SGL(@"settings.smart_automix.style.jazz", @"Jazz"),
        SGL(@"settings.smart_automix.style.rap", @"Rap"),
        SGL(@"settings.smart_automix.style.slow", @"Slow"),
        SGL(@"settings.smart_automix.style.smart_pick", @"Smart Pick"),
        SGL(@"settings.smart_automix.style.local", @"Local"),
    ];
    SGModRow *mixStyle = SGChoiceRow(
        SGL(@"settings.smart_automix.style.title", @"Mix Styles"),
        SGL(@"settings.smart_automix.style.subtitle", @"Choose a fade profile for compatible track pairs."),
        SGKeyRTRAutoMixStyle, styles, RTRAutoMixStyleDefault);
    mixStyle.choiceNotes = @[
        SGL(@"settings.smart_automix.style.note.default", @"Balanced 14-second crossfade."),
        SGL(@"settings.smart_automix.style.note.pop", @"Tighter 12-second crossfade."),
        SGL(@"settings.smart_automix.style.note.jazz", @"Longer 16-second crossfade."),
        SGL(@"settings.smart_automix.style.note.rap", @"Tighter 12-second crossfade."),
        SGL(@"settings.smart_automix.style.note.slow", @"Longer 16-second crossfade."),
        SGL(@"settings.smart_automix.style.note.smart_pick", @"The on-device model chooses a 12, 14 or 16-second fade from the pair's analysis."),
        SGL(@"settings.smart_automix.style.note.local", @"Balanced 14-second crossfade with a 10% BPM limit."),
    ];
    mixStyle.choiceFooter = SGL(
        @"settings.smart_automix.style.footer",
        @"Genre names select fade lengths; they do not classify a track's genre. Jazz allows up to 15% BPM difference; other styles use 10%. Smart Pick uses the on-device model score.");
    mixStyle.waitsOn = SGKeyRTRAutoMixEnabled;

    SGModRow *forceEnter = SGOptionRow(
        SGL(@"settings.automix.localmix.force.title", @"Force enter Local Mix (experimental)"),
        SGL(@"settings.automix.localmix.force.subtitle", @"Test only: pause Spotify and play the current track plus its next two exported tracks locally. Hand-back may fail."),
        SGKeyLocalMixForceEnter);
    forceEnter.changed = ^(BOOL on) {
        if (on) RTRAutoMixEngineSetEnabled(NO);
        else RTRAutoMixEngineSetEnabled(SGFlag(SGKeyRTRAutoMixEnabled, NO));
        SGLocalMixExperimentalSetForced(on);
    };
    forceEnter.waitsOn = SGKeyLocalMixDebugEnabled;

    SGModRow *dryRun = SGOptionRow(
        SGL(@"settings.automix.localmix.dryrun.title", @"Dry run"),
        SGL(@"settings.automix.localmix.dryrun.subtitle", @"Observe runs and plan handoffs only; never touch Spotify playback."),
        SGKeyLocalMixDryRun);
    dryRun.changed = ^(BOOL on) {
        RTRAutoMixEngineSetEnabled(!on && SGFlag(SGKeyRTRAutoMixEnabled, NO));
    };
    dryRun.waitsOn = SGKeyLocalMixDebugEnabled;

    SGModRow *shareLog = SGActionRow(
        SGL(@"settings.automix.localmix.share.title", @"Share debug log"),
        SGL(@"settings.automix.localmix.share.subtitle", @"Contains playback state and timing, not track names, IDs, tokens or device names."),
        ^{ SGLocalMixDebugShareLog(); });
    shareLog.waitsOn = SGKeyLocalMixDebugEnabled;

    return [[RTRAutoMixSettingsVC alloc]
        initWithTitle:SGL(@"settings.smart_automix.title", @"Smart AutoMix")
        intro:SGL(@"settings.smart_automix.intro", @"Debug-build experiment. Both tracks need indexed Pixie M4A exports; Spotify controls and listening history may not reflect the local audio.")
        sections:@[
            SGNotedSection(nil, @[localMixDebug, enabled, mixStyle],
                SGL(@"settings.smart_automix.footer", @"Smart AutoMix is separate from Spotify's AutoMix. A mix runs only when tempo, Camelot key and energy checks pass.")),
            SGNotedSection(
                SGL(@"settings.automix.localmix.section", @"Local Mix prototype"),
                @[forceEnter, dryRun, shareLog],
                SGL(@"settings.automix.localmix.gate", @"The experimental switch bypasses unverified product-readiness checks on this debug build only. Spotify may not count local playback in its history.")),
        ]
        footer:nil];
}
#endif
