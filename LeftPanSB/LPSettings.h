#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

FOUNDATION_EXPORT NSString * const kLPPreferencesDomain;
FOUNDATION_EXPORT NSString * const kLPReloadNotification;

typedef NS_ENUM(NSInteger, LPBackKind) {
    LPBackKindPop = 0,
    LPBackKindDismiss = 1,
};

@interface LPSettings : NSObject

@property (nonatomic, assign, readonly) BOOL enabled;
@property (nonatomic, assign, readonly) CGFloat edgeWidth;        // pt, right edge hot zone
@property (nonatomic, assign, readonly) CGFloat threshold;        // pt, required leftward travel
@property (nonatomic, assign, readonly) CGFloat flickVelocity;    // pt/s, short fast flick
@property (nonatomic, assign, readonly) CGFloat directionRatio;   // |dx| / |dy| lower bound
@property (nonatomic, assign, readonly) NSInteger actionPriority; // 0 pop first, 1 dismiss first
@property (nonatomic, assign, readonly) NSInteger popMethod;      // 0 edge pan, 1 back button tap
@property (nonatomic, assign, readonly) NSInteger dismissMethod;  // 0 sheet pull-down, 1 cancel tap
@property (nonatomic, assign, readonly) BOOL hapticEnabled;
@property (nonatomic, assign, readonly) NSInteger hapticStrength; // 0 light, 1 medium, 2 heavy

+ (instancetype)shared;
- (void)reload;
- (LPBackKind)backKindForBundleID:(NSString *)bundleID;
- (BOOL)isExcluded:(NSString *)bundleID;

@end
