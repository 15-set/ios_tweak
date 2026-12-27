// king23: a single bounded lookup at close; the desktop is read-only.
static NSString *const kMatch = @"com.dao.sfr23.closeMatch";
static __weak UIView *sfrMatchedWrapper;
static id sfrModel(UIView *v) {
    for (NSString *key in @[@"icon", @"representedIcon", @"folderIcon"]) {
        @try { id x=[v valueForKey:key]; if (x && x!=NSNull.null) return x; }
        @catch (NSException *e) {}
    }
    return nil;
}
static UIView *sfrPeer(UIView *v, id model, int *budget, int depth) {
    if (!v || depth>18 || --*budget<0) return nil;
    if ([v isKindOfClass:NSClassFromString(@"SBIconView")]) {
        if ([v.superview isKindOfClass:NSClassFromString(@"SBIconListView")] && sfrModel(v)==model) return v;
        return nil;
    }
    for (UIView *child in v.subviews) {
        UIView *found=sfrPeer(child,model,budget,depth+1);
        if (found) return found;
        if (*budget<=0) break;
    }
    return nil;
}
static UIView *sfrImage(UIView *v, int depth, int *budget) {
    if (depth>4 || --*budget<0) return nil;
    if ([v isKindOfClass:NSClassFromString(@"SBFolderIconImageView")]) return v;
    for (UIView *child in v.subviews) {
        UIView *found=sfrImage(child,depth+1,budget);
        if (found) return found;
        if (*budget<=0) break;
    }
    return nil;
}
static void sfrInnerSnapshot(UIView *root, int sample) {
    if (!root || ![NSThread isMainThread]) return;
    @try {
        NSMutableArray *q=[NSMutableArray arrayWithObject:root];
        NSMutableArray *rows=[NSMutableArray array];
        for (NSUInteger i=0; i<q.count && i<900 && rows.count<12; i++) {
            UIView *v=q[i];
            if (v!=root && [v isKindOfClass:NSClassFromString(@"SBIconView")]) {
                CALayer *l=v.layer, *p=l.presentationLayer;
                CATransform3D mt=l.transform, pt=p ? p.transform : mt;
                [rows addObject:[NSString stringWithFormat:@"icon=%p cls=%s frame=%@ bounds=%@ model=%.3f,%.3f pres=%.3f,%.3f alpha=%.2f",v,object_getClassName(v),NSStringFromCGRect(v.frame),NSStringFromCGRect(v.bounds),mt.m11,mt.m22,pt.m11,pt.m22,v.alpha]];
            }
            for (UIView *c in v.subviews) if (q.count<900) [q addObject:c];
        }
        NSString *line=[NSString stringWithFormat:@"SFR24 inner sample=%d count=%lu root=%p\n%@",sample,(unsigned long)rows.count,root,[rows componentsJoinedByString:@"\n"]];
        sfrLogDirect(line.UTF8String);
    } @catch (NSException *e) {}
}
static void sfrScheduleInnerSnapshots(void) {
    __weak UIView *weakRoot=sfrActiveFolderView;
    const double delays[]={0.0,0.08,0.16,0.32,0.50,0.80};
    for (int i=0;i<6;i++) {
        int sample=i;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(delays[i]*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
            UIView *root=weakRoot;
            if (root) sfrInnerSnapshot(root,sample);
        });
    }
}
static void sfrClearMatch(void) {
    UIView *old=sfrMatchedWrapper;
    sfrMatchedWrapper=nil;
    [old.layer removeAnimationForKey:kMatch]; // our own temporary overlay only
}
static void sfrCloseMatch(UIView *icon, BOOL reversing) {
    UIView *w=icon.superview, *host=w.superview, *outer=host.superview;
    UIWindow *win=host.window;
    Class touch=NSClassFromString(@"SBFTouchPassThroughView");
    if (!win || ![w isKindOfClass:touch] || ![outer isKindOfClass:touch] ||
        ![host isKindOfClass:NSClassFromString(@"SBIconView")] ||
        ![outer.superview isKindOfClass:NSClassFromString(@"SBFolderContainerView")] ||
        ![icon isKindOfClass:NSClassFromString(@"SBFolderIconImageView")] ||
        !CGAffineTransformIsIdentity(icon.transform) || w.layer.animationKeys.count) return;
    CGAffineTransform a=w.transform;
    if (!isfinite(a.a) || a.a<0.299 || a.a>1.501 || fabs(a.a-a.d)>.001 ||
        fabs(a.b)+fabs(a.c)+fabs(a.tx)+fabs(a.ty)>.001 || !CATransform3DIsAffine(w.layer.transform)) return;
    id model=sfrModel(host);
    if (!model) return;
    int budget=600, sub=48;
    UIView *peer=sfrPeer(win,model,&budget,0);
    if (!peer || peer==host || peer.window!=win || !CGSizeEqualToSize(peer.bounds.size,host.bounds.size)) return;
    UIView *dst=sfrImage(peer,0,&sub);
    CGFloat s=0;
    if (dst && dst.window==win && CGRectGetWidth(icon.bounds)>0 && CGRectGetHeight(icon.bounds)>0) {
        CGRect r=[dst convertRect:dst.bounds toView:peer];
        CGFloat sx=CGRectGetWidth(r)/CGRectGetWidth(icon.bounds), sy=CGRectGetHeight(r)/CGRectGetHeight(icon.bounds);
        if (fabs(sx-sy)<.005) s=sx;
    }
    // If the desktop image isn't instantiated yet, use only a verified custom preference.
    if (s==0 && [sfrPrefValue(@"CustomIconSizeEnabled") boolValue]) s=[sfrPrefValue(@"CustomIconSize") doubleValue];
    if (!isfinite(s) || s<.299 || s>1.501 || (fabs(s-1)<.002 && fabs(a.a-1)<.002)) return;
    CGFloat start=a.a;
    if (fabs(start-s)<.002 && fabs(a.a-s)<.002) return;
    // Normalize the expanded start, then blend to the actual desktop scale while the
    // system's outer spring is still shrinking. No model writes or completion changes.
    CAKeyframeAnimation *match=[CAKeyframeAnimation animationWithKeyPath:@"transform"];
    NSValue *from=[NSValue valueWithCATransform3D:CATransform3DMakeScale(start,start,1)];
    NSValue *to=[NSValue valueWithCATransform3D:CATransform3DMakeScale(s,s,1)];
    match.values=@[from,to,to]; match.keyTimes=@[@0,@0.25,@1];
    match.timingFunctions=@[[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut],
                            [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear]];
    match.duration=.80; match.removedOnCompletion=NO; match.fillMode=kCAFillModeForwards;
    [w.layer addAnimation:match forKey:kMatch];
    sfrMatchedWrapper=w;
    static unsigned int count=0;
    if (count++<24) {
        NSString *line=[NSString stringWithFormat:@"SFR23 close reverse=%d wrapper=%.3f start=%.3f desktop=%.3f measured=%d",reversing,a.a,start,s,dst!=nil];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{sfrLogDirect(line.UTF8String);});
    }
}
