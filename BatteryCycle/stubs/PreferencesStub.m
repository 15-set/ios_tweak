// 仅供链接期使用的 stub：导出 PSListController / PSSpecifier 等 ObjC 类符号，
// 让 tweak 的 LC_LOAD_DYLIB 指向真实 Preferences.framework 路径（与 HotspotPro 一致）。
// 该 stub 不打包进 deb，运行时由系统真实的 Preferences.framework 提供实现。
#import <Foundation/Foundation.h>

@interface PSViewController : NSObject
@end
@implementation PSViewController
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
