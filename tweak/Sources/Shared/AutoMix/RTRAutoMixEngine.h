#import <Foundation/Foundation.h>

#define SGKeyRTRAutoMixEnabled @"spotifyglass.automix.remix"
#define SGKeyRTRAutoMixStyle @"spotifyglass.automix.remix.style"
#define RTRAutoMixCrossfadeDidChangeNotification @"RTRAutoMixCrossfadeDidChange"

#if SG_DRIVER
@interface RTRAutoMixEngine : NSObject
+ (instancetype)sharedEngine;
- (void)start;
- (void)setEnabled:(BOOL)enabled;
- (BOOL)isCrossfading;
- (double)crossfadeProgress;
- (double)crossfadeDuration;
- (NSTimeInterval)crossfadeStartedAt;
@end

void RTRAutoMixEngineStart(void);
void RTRAutoMixEngineSetEnabled(BOOL enabled);
#endif
