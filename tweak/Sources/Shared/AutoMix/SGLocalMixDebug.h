#import <UIKit/UIKit.h>

#define SGKeyLocalMixDebugEnabled @"spotifyglass.automix.localmix.debug"
#define SGKeyLocalMixDryRun @"spotifyglass.automix.localmix.dryrun"

#if SG_DRIVER
void SGLocalMixDebugInitialize(void);
void SGLocalMixDebugSetEnabled(BOOL enabled);
void SGLocalMixDebugShareLog(void);
#endif
