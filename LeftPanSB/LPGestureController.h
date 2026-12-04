#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

// Best-effort lookup of the foreground app's bundle identifier, entirely from
// SpringBoard-side private classes. Returns nil on the home screen / lock screen
// or when the selectors moved in a future firmware.
FOUNDATION_EXPORT NSString *LPFrontmostBundleID(void);

@interface LPGestureController : NSObject

+ (instancetype)shared;

// Registers one UIPanGestureRecognizer with SpringBoard's system gesture manager.
// Retries for a few seconds because _UISystemGestureManager is not always ready
// at applicationDidFinishLaunching: time.
- (void)install;

// Called on the ReloadPrefs darwin notification: live settings, no respring.
- (void)applySettings;

@end
