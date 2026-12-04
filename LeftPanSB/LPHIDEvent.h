#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

typedef NS_ENUM(NSInteger, LPHIDTouchPhase) {
    LPHIDTouchPhaseDown = 0,
    LPHIDTouchPhaseMove = 1,
    LPHIDTouchPhaseUp = 2,
};

// One synthetic finger sample. Coordinates are in screen points.
@interface LPHIDStep : NSObject
@property (nonatomic, assign) CGFloat x;
@property (nonatomic, assign) CGFloat y;
@property (nonatomic, assign) LPHIDTouchPhase phase;
@property (nonatomic, assign) NSTimeInterval delayAfter; // seconds before next step

+ (instancetype)stepWithX:(CGFloat)x y:(CGFloat)y phase:(LPHIDTouchPhase)phase;
@end

// Synthesizes real IOHID digitizer events from SpringBoard. No target app is
// injected: events travel through the system HID queue exactly like a finger.
@interface LPHIDEventSender : NSObject
+ (instancetype)shared;
@property (nonatomic, assign, readonly) BOOL ready;

// Call once at startup. Captures the touch sender id from the first real touch
// (or restores a cached one from before a reboot).
- (void)startCapturingSenderID;

// Called from the HID capture callback once a real digitizer touch is seen.
- (void)commitSenderID:(uint64_t)senderID;

- (void)postSequence:(NSArray<LPHIDStep *> *)steps;

@end
