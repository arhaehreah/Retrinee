#if SG_DRIVER
#import <math.h>
#import "Core/SGCore.h"
#import "Shared/AutoMix/RTRAutoMixEngine.h"

@interface RTRNativeAutoMixIndicator : UIView
- (void)refresh;
@end

@implementation RTRNativeAutoMixIndicator {
    UIView *_track;
    UIView *_fill;
    id _observer;
    BOOL _active;
    NSTimeInterval _startedAt;
    CGFloat _laidOutWidth;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.userInteractionEnabled = NO;
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitProgressIndicator;
    self.accessibilityLabel = SGL(@"settings.smart_automix.indicator.label", @"Smart AutoMix crossfade");
    self.hidden = YES;
    _track = [UIView new];
    _track.backgroundColor = [UIColor.whiteColor colorWithAlphaComponent:0.2];
    _track.layer.cornerRadius = 1.5;
    _track.clipsToBounds = YES;
    [self addSubview:_track];
    _fill = [UIView new];
    _fill.backgroundColor = SGColorRGB(0xFA2D48);
    [_track addSubview:_fill];
    __weak typeof(self) weakSelf = self;
    _observer = [NSNotificationCenter.defaultCenter
        addObserverForName:RTRAutoMixCrossfadeDidChangeNotification object:nil queue:nil
        usingBlock:^(NSNotification *note) {
            if (NSThread.isMainThread) [weakSelf refresh];
            else dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf refresh]; });
        }];
    return self;
}

- (NSString *)accessibilityValue {
    NSInteger percent = lround(RTRAutoMixEngine.sharedEngine.crossfadeProgress * 100.0);
    return [NSString stringWithFormat:SGL(@"settings.smart_automix.indicator.value", @"%ld%%"), (long)percent];
}

- (void)dealloc {
    if (_observer) [NSNotificationCenter.defaultCenter removeObserver:_observer];
}

- (void)refresh {
    RTRAutoMixEngine *engine = RTRAutoMixEngine.sharedEngine;
    if (!engine.isCrossfading) {
        _active = NO;
        _startedAt = 0;
        _laidOutWidth = 0;
        [_fill.layer removeAllAnimations];
        self.hidden = YES;
        return;
    }

    self.hidden = NO;
    CGFloat width = _track.bounds.size.width;
    NSTimeInterval startedAt = engine.crossfadeStartedAt;
    if (_active && _startedAt == startedAt && fabs(_laidOutWidth - width) < 0.5) return;

    _active = YES;
    _startedAt = startedAt;
    _laidOutWidth = width;
    double progress = engine.crossfadeProgress;
    double remaining = engine.crossfadeDuration * (1.0 - progress);
    [_fill.layer removeAllAnimations];
    _fill.frame = CGRectMake(0, 0, width * progress, _track.bounds.size.height);
    if (remaining > 0.01) {
        [UIView animateWithDuration:remaining delay:0
                            options:UIViewAnimationOptionCurveLinear | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            self->_fill.frame = CGRectMake(0, 0, width, self->_track.bounds.size.height);
        } completion:nil];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _track.frame = self.bounds;
    [self refresh];
}
@end

static char kRTRNativeAutoMixIndicatorKey;

%hook _TtC20NowPlaying_ModesImpl18FooterElementsUnit
- (void)viewDidLayoutSubviews {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (!host) return;
    RTRNativeAutoMixIndicator *indicator = objc_getAssociatedObject(host, &kRTRNativeAutoMixIndicatorKey);
    if (!indicator) {
        indicator = [[RTRNativeAutoMixIndicator alloc] initWithFrame:CGRectZero];
        objc_setAssociatedObject(host, &kRTRNativeAutoMixIndicatorKey, indicator, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    CGFloat width = MAX(0, host.bounds.size.width - 28);
    indicator.frame = CGRectMake(14, MAX(0, host.bounds.size.height - 3), width, 3);
    if (indicator.superview != host) [host addSubview:indicator];
    [indicator refresh];
}
%end

%ctor {
    if (!SGNativeUI()) return;
    %init;
    SGRequireClasses(@[@"_TtC20NowPlaying_ModesImpl18FooterElementsUnit"]);
}
#endif
