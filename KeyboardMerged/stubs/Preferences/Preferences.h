// 仅供编译/链接期使用的 Preferences.framework 私有头声明（不打包进 deb）
// 继承链必须与真机一致：PSListController : PSViewController : UIViewController
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@class PSSpecifier;

@interface PSViewController : UIViewController
- (instancetype)initWithSpecifier:(PSSpecifier *)specifier;
- (void)setSpecifier:(PSSpecifier *)specifier;
@end

@interface PSListController : PSViewController {
    NSArray *_specifiers;
}
- (NSArray *)specifiers;
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
- (void)reloadSpecifiers;
@end

@interface PSSpecifier : NSObject
@end
