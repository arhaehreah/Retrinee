// The AutoMix page (App/ModSettings.x links it from the root, under either look): a preview of the transition the
// rows make (AutoMixPreview.m), the switch, then the style and the blend length, which read Spotify's own settings
// and gray out while the switch is off, and, while it is on, the redesigned player's three options.
// It has no restart note: Spotify's player takes a new setting at the next track change, and the player follows
// its options at once.
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "AutoMix.h"
#import "AutoMixPreview.h"
#if SG_DRIVER
#import "SGLocalMixDebug.h"
#endif

// Spotify's own crossfade slider (Settings > Playback) runs from 0, which is off and is the switch here, to 12 s.
static const double kShortest = 1, kLongest = 12, kUnread = 5;

// The blend length as the slider shows it.
static double blendSeconds(void) {
    SGTransitionSettings s;
    return SGTransitionSettingsRead(&s) ? MAX(kShortest, MIN(kLongest, s.milliseconds / 1000.0)) : kUnread;
}

@interface SGAutoMixPage : SGModPage
@property (nonatomic, strong) SGAutoMixPreview *preview;
@end

@implementation SGAutoMixPage

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.tableHeaderView = self.preview;
    // Spotify's Playback page writes the same settings, whether this page shows or not.
    [NSNotificationCenter.defaultCenter addObserver:self.preview selector:@selector(reload) name:SGTransitionSettingsDidChangeNotification object:nil];
}

// Handed back to the table only when its size changes: the table lays out again on every handing back.
- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    UITableView *table = self.tableView;
    CGFloat width = table.bounds.size.width;
    self.preview.layoutMargins = UIEdgeInsetsMake(0, table.layoutMargins.left, 0, table.layoutMargins.right);
    CGSize size = CGSizeMake(width, [self.preview heightForWidth:width]);
    if (CGSizeEqualToSize(self.preview.bounds.size, size)) return;
    self.preview.frame = (CGRect){CGPointZero, size};
    table.tableHeaderView = self.preview;
}

@end

static SGModRow *playerOption(NSString *title, NSString *key) {
    SGModRow *row = SGOptionRow(title, nil, key);
    row.visible = ^BOOL { return SGFlag(SGKeyAutoMix, NO); };
    row.changed = ^(BOOL on) {
        [NSNotificationCenter.defaultCenter postNotificationName:SGAutoMixPlayerOptionsDidChangeNotification object:nil];
    };
    return row;
}

UIViewController *SGAutoMixSettingsPage(void) {
    SGAutoMixPreview *preview = [[SGAutoMixPreview alloc] initWithReading:^SGAutoMixPreviewReading {
        if (!SGFlag(SGKeyAutoMix, NO)) return (SGAutoMixPreviewReading){SGAutoMixPreviewOff, lround(blendSeconds())};
        SGAutoMixPreviewStyle style = SGAutoMixCurrentStyle() != SGAutoMixCrossfade ? SGAutoMixPreviewBeatMatched : SGAutoMixPreviewCrossfade;
        return (SGAutoMixPreviewReading){style, lround(blendSeconds())};
    }];
    __weak SGAutoMixPreview *weakPreview = preview;
    __block __weak SGAutoMixPage *weakPage;   // set once the page is made, for the style row below

    SGModRow *toggle = SGOptionRow(SGL(@"settings.automix.title", @"AutoMix"), nil, SGKeyAutoMix);
    toggle.changed = ^(BOOL on) {
        SGAutoMixApply(on);
        [weakPreview reload];
    };

    NSArray<NSString *> *styles = @[SGL(@"settings.automix.style.choice.beatmatched", @"Beat-matched"), SGL(@"settings.automix.style.choice.crossfade", @"Crossfade"),
                                    SGL(@"settings.automix.style.choice.adaptive", @"Adaptive (Apple-style)")];
    SGModRow *style = SGMenuRow(SGL(@"settings.automix.style.title", @"Style"), styles, ^NSString *{ return styles[(NSUInteger)SGAutoMixCurrentStyle()]; },
                                ^(NSInteger index) {
                                    SGAutoMixSetStyle(index);
                                    [weakPreview reload];
                                    [weakPage refreshVisibility];   // Adaptive hides the Blend length row
                                });
    style.waitsOn = SGKeyAutoMix;

    SGModRow *blend = SGSliderRow(SGL(@"settings.automix.blendlength.title", @"Blend length"), nil, kShortest, kLongest, 1,
        ^double { return blendSeconds(); },
        ^(double value) {
            SGAutoMixSetSeconds(lround(value));
            [weakPreview reload];
        },
        ^NSString *(double value) { return [NSString stringWithFormat:SGL(@"settings.automix.blendlength.format", @"%ld s"), lround(value)]; });
    blend.waitsOn = SGKeyAutoMix;
    // Adaptive chooses the length for every song pair itself, so the one length has nothing to set.
    blend.visible = ^BOOL { return SGAutoMixCurrentStyle() != SGAutoMixAdaptive; };

    NSArray<SGModRow *> *player = @[
        playerOption(SGL(@"settings.automix.showindicator.title", @"Show transition indicator"), SGKeyAutoMixShowIndicator),
        playerOption(SGL(@"settings.automix.showprogress.title", @"Transitions in the progress bar"), SGKeyAutoMixShowProgress),
        playerOption(SGL(@"settings.automix.showqueue.title", @"Transitions in the queue"), SGKeyAutoMixShowQueue),
        playerOption(SGL(@"settings.automix.artwork.title", @"Artwork moves with the mix"), SGKeyAutoMixArtwork),
    ];

    // Spotify's Automix covers only some playlists Spotify made; the user's own need its Mix toggle in Spotify's queue or the playlist's ⋯ menu (#52, #74).
    NSString *note = SGL(@"settings.automix.footer.style", @"Beat-matched works only on some playlists Spotify made. For your own playlists, also turn on Mix in Spotify's queue or the playlist's ⋯ menu. Adaptive adds a blend length chosen for each pair of songs, from their tempo where Spotify gives it and from their lengths otherwise; it does not stretch or re-key a song.");
    if (!SGAutoMixAccountAllows())
        note = [NSString stringWithFormat:@"%@ %@", SGL(@"settings.automix.footer.note", @"AutoMix needs Premium, or Spoof Premium under Premium, ads & privacy."), note];
    NSMutableArray<SGModSection *> *sections = [NSMutableArray arrayWithArray:@[
        SGNotedSection(nil, @[toggle, style, blend], note),
        SGNotedSection(nil, player, SGL(@"settings.automix.player.footer", @"In the redesigned player. The transition indicator and progress bands show only known-time crossfades; Spotify gives no times for its beat-matched blends.")),
    ]];
#if SG_DRIVER
    SGModRow *localMixDebug = SGOptionRow(
        SGL(@"settings.automix.localmix.debug.title", @"Local Mix debug"),
        SGL(@"settings.automix.localmix.debug.subtitle", @"Debug build only. Off by default; playback changes require the experimental switch."),
        SGKeyLocalMixDebugEnabled);
    localMixDebug.changed = ^(BOOL on) { SGLocalMixDebugSetEnabled(on); };
    SGModRow *forceEnter = SGOptionRow(
        SGL(@"settings.automix.localmix.force.title", @"Force enter Local Mix (experimental)"),
        SGL(@"settings.automix.localmix.force.subtitle", @"Test only: pause Spotify and play the current track plus its next two exported tracks locally. Hand-back may fail."),
        SGKeyLocalMixForceEnter);
    forceEnter.changed = ^(BOOL on) { SGLocalMixExperimentalSetForced(on); };
    forceEnter.waitsOn = SGKeyLocalMixDebugEnabled;
    SGModRow *dryRun = SGOptionRow(
        SGL(@"settings.automix.localmix.dryrun.title", @"Dry run"),
        SGL(@"settings.automix.localmix.dryrun.subtitle", @"Observe runs and plan handoffs only; never touch Spotify playback."),
        SGKeyLocalMixDryRun);
    dryRun.waitsOn = SGKeyLocalMixDebugEnabled;
    SGModRow *shareLog = SGActionRow(
        SGL(@"settings.automix.localmix.share.title", @"Share debug log"),
        SGL(@"settings.automix.localmix.share.subtitle", @"Contains playback state and timing, not track names, IDs, tokens or device names."),
        ^{ SGLocalMixDebugShareLog(); });
    shareLog.waitsOn = SGKeyLocalMixDebugEnabled;
    [sections insertObject:SGNotedSection(
        SGL(@"settings.automix.localmix.section", @"Local Mix prototype"),
        @[localMixDebug, forceEnter, dryRun, shareLog],
        SGL(@"settings.automix.localmix.gate", @"The experimental switch bypasses unverified product-readiness checks on this debug build only. Spotify may not count local playback in its history.")) atIndex:0];
#endif
    SGAutoMixPage *page = [[SGAutoMixPage alloc] initWithTitle:SGL(@"settings.automix.title", @"AutoMix") intro:nil sections:sections footer:nil];
    page.preview = preview;
    weakPage = page;
    return page;
}
