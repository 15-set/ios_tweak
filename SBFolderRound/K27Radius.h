#include "K27Ratio.h"
// Use one presentation-space fraction for the two sizes of background.
// Never touch the folder icon layer itself, the scroll view or its icons.
static void k27Paint(UIView *v, CGFloat ratio) {
    if (!v) return;
    CALayer *l=v.layer;
    CGFloat side=MIN(l.bounds.size.width,l.bounds.size.height);
    if (!isfinite(side) || side<=0) return;
    CGFloat r=side*ratio;
    l.cornerCurve=kCACornerCurveContinuous;
    l.masksToBounds=YES;
    l.cornerRadius=r;
    if ([l.mask isKindOfClass:CAShapeLayer.class]) {
        CAShapeLayer *mask=(CAShapeLayer *)l.mask;
        CGRect b=mask.bounds;
        if (CGRectIsEmpty(b)) b=l.bounds;
        mask.path=[UIBezierPath bezierPathWithRoundedRect:b cornerRadius:ratio*MIN(b.size.width,b.size.height)].CGPath;
    }
}
@interface SFR27BackgroundSync : NSObject
@property(nonatomic,weak) UIView *root;
@property(nonatomic) unsigned epoch;
@property(nonatomic) BOOL closing;
@property(nonatomic) double start;
@property(nonatomic) unsigned frames;
@property(nonatomic) CGFloat scale;
@property(nonatomic) CGFloat radius;
@end
@implementation SFR27BackgroundSync
- (void)tick:(CADisplayLink *)link {
    @try {
        double elapsed=CACurrentMediaTime()-self.start;
        if (self.epoch!=k25epoch || elapsed>.85 || !sfrEnabled) { [link invalidate]; return; }
        UIView *root=self.root;
        if (!root.window || root!=sfrActiveFolderIcon) {
            if (elapsed>.12) [link invalidate];
            return;
        }
        UIView *small=nil, *clip=nil, *bg=nil, *material=nil;
        for (UIView *v in root.subviews) {
            if ([v isKindOfClass:NSClassFromString(@"MTMaterialView")]) small=v;
            if ([v isKindOfClass:NSClassFromString(@"SBIconBadgeView")]) continue;
            for (UIView *c in v.subviews) {
                if ([c isKindOfClass:NSClassFromString(@"SBFloatyFolderBackgroundClipView")]) clip=c;
            }
        }
        if (!clip || !small) return;
        for (UIView *v in clip.subviews) if ([v isKindOfClass:NSClassFromString(@"SBFolderBackgroundView")]) bg=v;
        for (UIView *v in bg.subviews) if ([v isKindOfClass:NSClassFromString(@"MTMaterialView")]) material=v;
        CALayer *p=small.layer.presentationLayer;
        if (!p || !p.superlayer) return;
        CALayer *top=p;
        for (int i=0;i<32 && top.superlayer;i++) top=top.superlayer;
        CGRect rect=[p convertRect:p.bounds toLayer:top];
        CGFloat side=MIN(rect.size.width,rect.size.height);
        CGFloat expanded=MIN(clip.bounds.size.width,clip.bounds.size.height);
        CGFloat closed=MIN(small.bounds.size.width,small.bounds.size.height)*self.scale;
        if (!isfinite(side+expanded+closed) || side<=0 || closed<=0 || expanded<=closed) return;
        CGFloat ratio=k27Ratio(side,closed,expanded,self.radius);
        [CATransaction begin];
        @try {
            [CATransaction setDisableActions:YES];
            k27Paint(small,ratio); // clip is only a measurement source; leave its native mask intact.
            k27Paint(bg,ratio); k27Paint(material,ratio);
        } @finally { [CATransaction commit]; }
        unsigned n=self.frames++;
        if (self.epoch<=160 && (n==0 || n==6 || n==16 || n==26)) {
            NSString *line=[NSString stringWithFormat:@"SFR29 frame event=%u close=%d n=%u size=%.3f corner=%.2f side=%.2f target=%.4f small=%.2f clip=%.2f prevSmall=%.2f prevClip=%.2f",self.epoch,self.closing,n,self.scale,self.radius,side,ratio,small.layer.cornerRadius,clip.layer.cornerRadius,p.cornerRadius,clip.layer.presentationLayer.cornerRadius];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{sfrLogDirect(line.UTF8String);});
        }
    } @catch(NSException *e) { [link invalidate]; sfrLogOnce(1<<13,"SFR27 tick error"); }
}
@end
static void k27Start(UIView *root,unsigned ev,BOOL closing, CGFloat measured) {
    if (!sfrEnabled || ![root isKindOfClass:NSClassFromString(@"SBFolderIconImageView")]) return;
    SFR27BackgroundSync *job=[SFR27BackgroundSync new];
    job.root=root; job.epoch=ev; job.start=CACurrentMediaTime(); job.closing=closing;
    job.radius=sfrCorner;
    job.scale=k29Scale(closing, measured, k27Size);
    if (ev<=160) {
        NSString *line=[NSString stringWithFormat:@"SFR29 sync event=%u close=%d pref=%.3f measured=%.3f size=%.3f corner=%.2f t=%.3f",ev,closing,k27Size,measured,job.scale,job.radius,job.start];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{sfrLogDirect(line.UTF8String);});
    }
    CADisplayLink *link=[CADisplayLink displayLinkWithTarget:job selector:@selector(tick:)];
    [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    [job tick:link];
}
