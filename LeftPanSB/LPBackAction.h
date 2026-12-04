#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import "LPSettings.h"
#import "LPHIDEvent.h"

@interface LPBackAction : NSObject

// Builds the synthetic touch sequence that makes the foreground app's *own*
// UIKit carry out the navigation change. Nothing is injected into that app.
+ (NSArray<LPHIDStep *> *)sequenceForKind:(LPBackKind)kind
                              screenSize:(CGSize)size
                                settings:(LPSettings *)settings;

@end
