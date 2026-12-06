// 仅供链接期使用的 stub：声明 Preferences 私有类的继承链与方法签名，
// 让编译器按「真机的真实继承关系」生成代码。该 stub 不打包进 deb，
// 运行时由系统真实的 Preferences.framework 提供实现。
//
// v1.0.3 关键修复：PSViewController 必须声明为 UIViewController 子类。
// 旧版错误地声明成 NSObject 子类，导致 self.view / addChildViewController:
// 等调用全部按 NSObject 处理，编译期类型错误、运行期面板加载即崩溃。
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@class PSSpecifier;

@interface PSViewController : UIViewController
- (instancetype)initWithSpecifier:(PSSpecifier *)specifier;
- (void)setSpecifier:(PSSpecifier *)specifier;
@end
@implementation PSViewController
// 空实现仅为消除 incomplete-implementation 警告；stub 不打包进 deb。
- (instancetype)initWithSpecifier:(PSSpecifier *)specifier { return [super init]; }
- (void)setSpecifier:(PSSpecifier *)specifier { }
@end

@interface PSListController : PSViewController
@end
@implementation PSListController
@end

@interface PSListItemsController : PSListController
@end
@implementation PSListItemsController
@end

@interface PSSpecifier : NSObject
@end
@implementation PSSpecifier
@end
