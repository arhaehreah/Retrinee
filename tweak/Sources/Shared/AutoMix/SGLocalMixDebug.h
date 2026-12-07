#import <UIKit/UIKit.h>

@class SPTPlayerState;

#define SGKeyLocalMixDebugEnabled @"spotifyglass.automix.localmix.debug"
#define SGKeyLocalMixDryRun @"spotifyglass.automix.localmix.dryrun"
#define SGKeyLocalMixForceEnter @"spotifyglass.automix.localmix.forceEnter"

#if SG_DRIVER
void SGLocalMixDebugInitialize(void);
void SGLocalMixDebugSetEnabled(BOOL enabled);
void SGLocalMixDebugShareLog(void);
void SGLocalMixDebugLogEvent(NSString *event);
void SGLocalMixExperimentalSetForced(BOOL enabled);
BOOL SGLocalMixExperimentalObserveState(SPTPlayerState *state);
void SGLocalMixExperimentalHandleSystemEvent(NSString *event, BOOL interruptionBegan);
void SGLocalMixExperimentalStopForDebugDisable(void);
void SGLocalMixExperimentalResetOnLaunch(void);
#endif
