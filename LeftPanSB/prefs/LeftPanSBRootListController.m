#import "LeftPanSBRootListController.h"

@implementation LeftPanSBRootListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    // SpringBoard reloads its settings live; no respring needed.
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.25mao.leftpan.sb/ReloadPrefs"),
                                         NULL, NULL, YES);
}

@end
