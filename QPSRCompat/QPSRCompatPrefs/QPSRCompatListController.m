//
//  QPSRCompatListController.m
//  偏好面板：渲染 Resources/Root.plist 里的开关。
//  开关由 PSSwitchCell 通过 defaults(com.netskao.qpsrcompat)/key(Enabled) 读写，
//  和 Tweak.x 里的 QPEnabled() 使用同一个域，无需额外同步。
//

#import <Preferences/PSListController.h>

@interface QPSRCompatListController : PSListController
@end

@implementation QPSRCompatListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

@end
