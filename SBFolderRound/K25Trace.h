// Limited transition trace; never retain the presentation tree across samples.
static unsigned k25epoch, k25count;
static void k25Tree(NSMutableString *out, NSString *role, CALayer *root, NSUInteger cap) {
    [out appendFormat:@"\n%@=%p",role,root];
    if (!root) return;
    NSMutableArray<CALayer *> *q=[NSMutableArray arrayWithObject:root];
    for (NSUInteger i=0;i<q.count;i++) {
        CALayer *l=q[i], *p=l.presentationLayer;
        CALayer *top=p;
        CGFloat alpha=1;
        for(int j=0;top && j<32;j++) {
            alpha*=top.hidden ? 0 : top.opacity;
            if (!top.superlayer) break;
            top=top.superlayer;
        }
        CGRect r=p ? [p convertRect:p.bounds toLayer:top] : CGRectZero;
        [out appendFormat:@"\n%p<%p %s/%s kids=%lu img=%d m=%.2fx%.4f p=%.2fx%.4f top=%p xywh=%.2f,%.2f,%.2f,%.2f opacity=%.3f",l,l.superlayer,object_getClassName(l),l.delegate ? object_getClassName(l.delegate) : "-",(unsigned long)l.sublayers.count,l.contents!=nil,l.bounds.size.width,l.transform.m11,p.bounds.size.width,p.transform.m11,top,r.origin.x,r.origin.y,r.size.width,r.size.height,alpha];
        for(CALayer *c in l.sublayers) { if(q.count>=cap) break; [q addObject:c]; }
    }
}
static void k25Frame(unsigned ev,int n,double t,UIView *folder,UIView *icon,UIView *peer,BOOL rev) {
    @try {
        NSMutableString *out=[NSMutableString stringWithFormat:@"SFR25 frame event=%u n=%d ms=%.2f reverse=%d win=%p/%p/%p matched=%d",ev,n,1000*(CACurrentMediaTime()-t),rev,folder.window,icon.window,peer.window,icon && sfrMatchedWrapper && icon.superview==sfrMatchedWrapper];
        k25Tree(out,@"folder",folder.layer,80);
        k25Tree(out,@"transition",icon.layer,48);
        k25Tree(out,@"wrapper",icon.superview.layer,1);
        k25Tree(out,@"outer",icon.superview.superview.superview.layer,12);
        k25Tree(out,@"desktop",peer.layer,40);
        static dispatch_queue_t queue=dispatch_queue_create("com.dao.sfr25.trace",DISPATCH_QUEUE_SERIAL);
        dispatch_async(queue,^{sfrLogDirect(out.UTF8String);});
    } @catch(NSException *e) { sfrLogOnce(1<<9,"SFR25 trace exception"); }
}
static void k25Follow(unsigned ev,double t,BOOL rev,UIView *icon) {
    @try {
        UIView *host=icon.superview.superview;
        id model=sfrModel(host);
        int budget=600;
        UIView *peer=model ? sfrPeer(icon.window,model,&budget,0) : nil;
        __weak UIView *dst=peer, *src=icon, *folder=sfrActiveFolderView;
        k25Frame(ev,0,t,folder,src,dst,rev);
        const int times[]={16,33,50,80,120,160,210,280,360,430,480,500,517,534,550,590,650};
        for(int i=0;i<17;i++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,times[i]*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                if(ev==k25epoch) k25Frame(ev,i+1,t,folder,src,dst,rev);
            });
        }
    } @catch(NSException *e) { sfrLogOnce(1<<10,"SFR25 lookup exception"); }
}
