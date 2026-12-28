// Only the live miniatures inside this close transition. Never change model transforms.
static NSString *const k26Key=@"com.dao.sfr26.liveMini";
static NSHashTable<UIView *> *k26Targets;
static void k26Clear(void) {
    NSHashTable<UIView *> *old=k26Targets;
    k26Targets=nil;
    for (UIView *v in old.allObjects) [v.layer removeAnimationForKey:k26Key];
}
static void k26Close(UIView *root, unsigned ev, CGFloat *measured) {
    UIView *shell=root.superview;
    if (!root.window || ![root isKindOfClass:NSClassFromString(@"SBFolderIconImageView")] ||
        ![shell isKindOfClass:NSClassFromString(@"SBFTouchPassThroughView")] ||
        ![shell.superview isKindOfClass:NSClassFromString(@"SBIconView")] ||
        ![shell.superview.superview isKindOfClass:NSClassFromString(@"SBFTouchPassThroughView")] ||
        ![shell.superview.superview.superview isKindOfClass:NSClassFromString(@"SBFolderContainerView")]) return;
    // K23 may already have a matching desktop scale and skip its own animation.
    CGFloat s=shell.transform.a;
    if (shell==sfrMatchedWrapper) {
        CAAnimation *anim=[shell.layer animationForKey:kMatch];
        if (![anim isKindOfClass:CAKeyframeAnimation.class]) return;
        NSValue *end=((CAKeyframeAnimation *)anim).values.lastObject;
        s=end.CATransform3DValue.m11;
    }
    if (!isfinite(s) || s<.299 || s>1.501) return;
    *measured=s;
    if (fabs(s-1)<.002) return;
    NSMutableArray<UIView *> *targets=[NSMutableArray array];
    unsigned seen=0, busy=0;
    for (UIView *container in root.subviews) for (UIView *clip in container.subviews) {
        if (![clip isKindOfClass:NSClassFromString(@"SBFloatyFolderBackgroundClipView")]) continue;
        for (UIView *scroll in clip.subviews) {
            if (![scroll isKindOfClass:NSClassFromString(@"SBFloatyFolderScrollView")]) continue;
            for (UIView *list in scroll.subviews) {
                if (![list isKindOfClass:NSClassFromString(@"SBIconListView")] || list.hidden ||
                    !CGRectIntersectsRect(scroll.bounds,list.frame)) continue;
                for (UIView *item in list.subviews) {
                    if (![item isKindOfClass:NSClassFromString(@"SBIconView")]) continue;
                    if (++seen>16) return;
                    for (UIView *v in item.subviews) {
                        if (![v isKindOfClass:NSClassFromString(@"SBFTouchPassThroughView")] || v.window!=root.window) continue;
                        CATransform3D m=v.layer.transform;
                        if (!CATransform3DIsAffine(m) || !isfinite(m.m11+m.m22+m.m12+m.m21+m.m41+m.m42) ||
                            fabs(m.m11-s)>.005 || fabs(m.m22-s)>.005 ||
                            fabs(m.m12)+fabs(m.m21)+fabs(m.m41)+fabs(m.m42)>.001) continue;
                        if (v.layer.animationKeys.count) { ++busy; continue; }
                        [targets addObject:v];
                    }
                }
            }
        }
    }
    if (targets.count) {
        k26Targets=[NSHashTable weakObjectsHashTable];
        for (UIView *v in targets) {
            CAKeyframeAnimation *a=[CAKeyframeAnimation animationWithKeyPath:@"transform"];
            NSValue *start=[NSValue valueWithCATransform3D:v.layer.transform];
            NSValue *end=[NSValue valueWithCATransform3D:CATransform3DIdentity];
            a.values=@[start,end,end]; a.keyTimes=@[@0,@0.25,@1];
            a.timingFunctions=@[[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut],
                                [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear]];
            a.duration=.80; // auto-expire even if the close is interrupted without a callback
            [k26Targets addObject:v];
            [v.layer addAnimation:a forKey:k26Key];
        }
    }
    static unsigned logged=0;
    if (logged++<80) {
        NSString *msg=[NSString stringWithFormat:@"SFR26 close event=%u scale=%.4f seen=%u applied=%lu busy=%u",ev,s,seen,(unsigned long)targets.count,busy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{ sfrLogDirect(msg.UTF8String); });
    }
}
