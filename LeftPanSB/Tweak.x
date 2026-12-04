#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import "LPSettings.h"
#import "LPGestureController.h"

// Declared so Logos can hook the method without a private SpringBoard header.
@interface SpringBoard : UIApplication
@end

static void LPPreferencesChanged(CFNotificationCenterRef center, void *observer,
                                 CFStringRef name, const void *object,
                                 CFDictionaryRef userInfo) {
    [[LPGestureController shared] applySettings];
}

%hook SpringBoard

- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    // The system gesture manager is not always ready at this point; install()
    // retries for a few seconds on the main queue.
    dispatch_async(dispatch_get_main_queue(), ^{
        [[LPGestureController shared] install];
    });
}

%end

%ctor {
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    NULL,
                                    LPPreferencesChanged,
                                    (__bridge CFStringRef)kLPReloadNotification,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
}
