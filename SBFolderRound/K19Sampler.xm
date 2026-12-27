// king19: short-lived display-link sampler. Values are buffered on main and flushed once off-main.
static __weak id sfrK19ActiveSampler = nil;
static NSSet<NSValue *> *sfrK19TrackedViews = nil;

// king21: keep the folder model identity and re-scan live SBIconView hosts.
static id sfrK21KVC(id obj, NSString *key) {
    if (!obj) return nil;
    @try { return [obj valueForKey:key]; } @catch (NSException *e) { return nil; }
}
static id sfrK21IconModel(UIView *v) {
    if (!v) return nil;
    for (NSString *key in @[@"icon", @"representedIcon", @"folderIcon"]) {
        id x = sfrK21KVC(v, key);
        if (x && x != [NSNull null]) return x;
    }
    return nil;
}
static BOOL sfrK21SameModel(id a, id b) {
    return a && b && a == b;
}
static void sfrK21LogHostSetter(UIView *v, const char *what, CGRect b, CGAffineTransform t);
static CGRect sfrK21WindowRect(UIView *v) {
    if (!v || !v.window) return CGRectNull;
    @try {
        CALayer *p=(CALayer *)v.layer.presentationLayer;
        if (p) return [p convertRect:p.bounds toLayer:v.window.layer];
        return [v convertRect:v.bounds toView:v.window];
    } @catch (NSException *e) { return CGRectNull; }
}
static void sfrK21FindHosts(UIView *root, id model, NSMutableArray<UIView *> *out, int *budget) {
    if (!root || !budget || *budget <= 0 || out.count >= 8) return;
    (*budget)--;
    const char *cn=object_getClassName(root) ?: "";
    if (strstr(cn,"SBIconView") && !strstr(cn,"SBFolderIconImageView")) {
        id m=sfrK21IconModel(root);
        if (model && sfrK21SameModel(m,model)) {
            if (![out containsObject:root]) [out addObject:root];
        }
    }
    for (UIView *v in root.subviews) sfrK21FindHosts(v,model,out,budget);
}
static NSString *sfrK19T(CATransform3D t) { return [NSString stringWithFormat:@"%.5f,%.5f,%.5f,%.5f",t.m11,t.m22,t.m41,t.m42]; }
static void sfrK19AsyncFlush(NSString *batch) {
    if (!batch.length) return;
    static dispatch_queue_t q; static dispatch_once_t once; dispatch_once(&once,^{q=dispatch_queue_create("com.king.sbfolderround.king19.log",DISPATCH_QUEUE_SERIAL);});
    dispatch_async(q, ^{ sfrLogDirect(batch.UTF8String); });
}
static NSString *sfrK19AnimValue(id v) { return v ? [v description] : @"nil"; }
static NSString *sfrK19AnimInfo(CAAnimation *a) {
    if(!a)return @"nil"; if([a isKindOfClass:[CAPropertyAnimation class]]){CAPropertyAnimation *p=(id)a; return [NSString stringWithFormat:@"class=%@ keyPath=%@ additive=%d cumulative=%d duration=%.4f begin=%.5f speed=%.4f offset=%.4f from=%@ to=%@ by=%@",NSStringFromClass(a.class),p.keyPath,p.additive,p.cumulative,a.duration,a.beginTime,a.speed,a.timeOffset,sfrK19AnimValue([p valueForKey:@"fromValue"]),sfrK19AnimValue([p valueForKey:@"toValue"]),sfrK19AnimValue([p valueForKey:@"byValue"])]; }
    return [NSString stringWithFormat:@"class=%@ duration=%.4f begin=%.5f speed=%.4f offset=%.4f",NSStringFromClass(a.class),a.duration,a.beginTime,a.speed,a.timeOffset];
}
static void sfrK21LogHostSetter(UIView *v, const char *what, CGRect b, CGAffineTransform t);
@interface SFRKing19Sampler : NSObject
@property(nonatomic,strong) CADisplayLink *link;
@property(nonatomic,strong) NSMutableString *rows;
@property(nonatomic,strong) NSArray<UIView *> *views;
@property(nonatomic,weak) id animator;
@property(nonatomic,weak) UIView *icon;
@property(nonatomic,weak) UIView *wrapper;
@property(nonatomic,weak) UIView *outer;
@property(nonatomic,assign) unsigned int event;
@property(nonatomic,assign) CFTimeInterval start;
@property(nonatomic,assign) CFTimeInterval last;
@property(nonatomic,assign) CFTimeInterval lastTarget;
@property(nonatomic,assign) double prevX;
@property(nonatomic,assign) double prevY;
@property(nonatomic,assign) BOOL watchClose;
@property(nonatomic,assign) int stable;
@property(nonatomic,assign) int count;
@property(nonatomic,weak) UIView *hostView;
@property(nonatomic,strong) id hostModel;
@property(nonatomic,strong) NSMutableDictionary<NSValue *, NSString *> *k22ChainState;
- (void)tick:(CADisplayLink *)link;
- (void)finish:(const char *)why;
- (void)k21AppendHostSetter:(UIView *)v what:(NSString *)what bounds:(NSValue *)bounds transform:(NSValue *)transform;
- (void)k22LogAncestorChainForHost:(UIView *)host;
@end
static void sfrK21LogHostSetter(UIView *v, const char *what, CGRect b, CGAffineTransform t) {
    SFRKing19Sampler *sampler=(SFRKing19Sampler *)sfrK19ActiveSampler;
    if (!sampler || ![NSThread isMainThread] || !v) return;
    id model=sampler.hostModel; id vm=sfrK21IconModel(v);
    if (!((model && vm && model == vm) || sampler.hostView == v)) return;
    NSValue *bv=[NSValue value:&b withObjCType:@encode(CGRect)];
    NSValue *tv=[NSValue value:&t withObjCType:@encode(CGAffineTransform)];
    [sampler k21AppendHostSetter:v what:[NSString stringWithUTF8String:what ?: "?"] bounds:bv transform:tv];
}
static void sfrK19Collect(UIView *root, NSMutableArray<UIView *> *views, int *budget, BOOL inScroll) {
    if (!root || *budget <= 0 || views.count >= 22) return;
    (*budget)--;
    const char *cn=object_getClassName(root) ?: "";
    BOOL nowScroll=inScroll || strstr(cn,"SBFloatyFolderScrollView");
    BOOL wanted = strstr(cn,"SBFloatyFolderBackgroundClipView") || strstr(cn,"SBFolderBackgroundView") || strstr(cn,"SBFloatyFolderView") || strstr(cn,"MTMaterialView") || (nowScroll && strstr(cn,"SBIconView"));
    if (wanted && ![views containsObject:root]) [views addObject:root];
    for (UIView *v in root.subviews) sfrK19Collect(v,views,budget,nowScroll);
}
static NSArray<UIView *> *sfrK19Views(UIView *icon, UIView *wrapper) {
    NSMutableArray *a=[NSMutableArray array];
    if(icon)[a addObject:icon]; if(wrapper && ![a containsObject:wrapper])[a addObject:wrapper];
    UIView *outer=wrapper.superview;
    for(int i=0;outer && i<6;i++,outer=outer.superview) if(![a containsObject:outer])[a addObject:outer];
    UIView *bg=nil; @try { if([icon respondsToSelector:@selector(backgroundView)]) bg=[(id)icon backgroundView]; } @catch(NSException *e){}
    int budget=100; if(bg)sfrK19Collect(bg,a,&budget,NO); budget=160; if(sfrActiveFolderView)sfrK19Collect((UIView *)sfrActiveFolderView,a,&budget,NO);
    return a;
}
@implementation SFRKing19Sampler
- (void)k21AppendHostSetter:(UIView *)v what:(NSString *)what bounds:(NSValue *)bounds transform:(NSValue *)transform {
    if (!v || !what.length) return;
    CGRect b=CGRectZero; CGAffineTransform t=CGAffineTransformIdentity;
    [bounds getValue:&b]; [transform getValue:&t];
    [self.rows appendFormat:@"\nSFRK21SET event=%u t=%.6f cls=%@ ptr=%p model=%p setter=%@ requestedBounds=%@ requestedAffine=[%.4f,%.4f,%.4f,%.4f,%.3f,%.3f] afterFrame=%@ afterBounds=%@ afterCenter=%@ afterModelT=%@ parent=%p window=%d",
      self.event,CACurrentMediaTime(),NSStringFromClass(v.class),(void *)v,(void *)sfrK21IconModel(v),what,NSStringFromCGRect(b),t.a,t.b,t.c,t.d,t.tx,t.ty,NSStringFromCGRect(v.frame),NSStringFromCGRect(v.bounds),NSStringFromCGPoint(v.center),sfrK19T(v.layer.transform),(void *)v.superview,v.window?1:0];
}
- (void)k22LogAncestorChainForHost:(UIView *)host {
    if (!host) return;
    @try {
        NSMutableArray<UIView *> *chain=[NSMutableArray array];
        NSMutableString *signature=[NSMutableString string];
        UIWindow *window=host.window;
        UIWindowScene *scene=window.windowScene;
        UIView *cur=host;
        for (int depth=0;cur && depth<8;depth++,cur=cur.superview) {
            [chain addObject:cur];
            [signature appendFormat:@"%p/%p>",(void *)cur,(void *)cur.superview];
        }
        [signature appendFormat:@"window=%p scene=%p",(void *)window,(void *)scene];
        NSValue *key=[NSValue valueWithPointer:(__bridge const void *)host];
        NSString *old=self.k22ChainState[key];
        BOOL changed=!old || ![old isEqualToString:signature];
        if (!changed && self.count>6 && (self.count%12)!=0) return;
        self.k22ChainState[key]=signature;
        NSInteger sceneState=scene ? (NSInteger)scene.activationState : -1;
        [self.rows appendFormat:@"\nSFRK22CHAIN event=%u n=%d host=%p model=%p window=%p scene=%p sceneState=%ld windowLevel=%.1f windowHidden=%d windowAlpha=%.3f windowBounds=%@ screenBounds=%@ depth=%lu changed=%d",self.event,self.count,(void *)host,(void *)sfrK21IconModel(host),(void *)window,(void *)scene,(long)sceneState,window?window.windowLevel:0.0,window?window.hidden:1,window?window.alpha:0.0,window?NSStringFromCGRect(window.bounds):@"null",window?NSStringFromCGRect(window.screen.bounds):@"null",(unsigned long)chain.count,changed?1:0];
        for (NSUInteger depth=0;depth<chain.count;depth++) {
            UIView *node=chain[depth];
            CALayer *presentation=(CALayer *)node.layer.presentationLayer;
            CGRect rect=sfrK21WindowRect(node);
            [self.rows appendFormat:@"\nSFRK22NODE event=%u n=%d host=%p depth=%lu cls=%s ptr=%p parent=%p model=%p frame=%@ bounds=%@ center=%@ modelT=%@ pT=%@ pB=%@ pPos=%@ windowRect=%@ hidden=%d alpha=%.3f keys=%@",self.event,self.count,(void *)host,(unsigned long)depth,object_getClassName(node)?:"",(void *)node,(void *)node.superview,(void *)(node==host?sfrK21IconModel(node):nil),NSStringFromCGRect(node.frame),NSStringFromCGRect(node.bounds),NSStringFromCGPoint(node.center),sfrK19T(node.layer.transform),presentation?sfrK19T(presentation.transform):@"nil",presentation?NSStringFromCGRect(presentation.bounds):@"nil",presentation?NSStringFromCGPoint(presentation.position):@"nil",CGRectIsNull(rect)?@"null":NSStringFromCGRect(rect),node.hidden,node.alpha,node.layer.animationKeys?:@[]];
        }
    } @catch (NSException *e) {}
}
- (void)tick:(CADisplayLink *)dl {
    if (![NSThread isMainThread]) return;
    CFTimeInterval now=CACurrentMediaTime(), dt=self.last ? (now-self.last)*1000.0 : 0; self.last=now;
    CFTimeInterval target=dl.targetTimestamp; double period=self.lastTarget ? (target-self.lastTarget)*1000.0 : 0; self.lastTarget=target;
    CALayer *ol=(CALayer *)self.outer.layer.presentationLayer; CALayer *wl=(CALayer *)self.wrapper.layer.presentationLayer;
    double x=ol?ol.transform.m11:self.outer.layer.transform.m11, y=ol?ol.transform.m22:self.outer.layer.transform.m22;
    [self.rows appendFormat:@"\nSFRK19FRAME event=%u n=%d t=%.6f msSinceExit=%.2f callbackGapMs=%.2f targetPeriodMs=%.2f outer=%p model=%@ p=%@ outerBounds=%@ outerPos=%@ outerKeys=%@ wrapper=%p wModel=%@ wP=%@ wBounds=%@ wPos=%@ wKeys=%@",
      self.event,++self.count,now,(now-self.start)*1000.0,dt,period,(void *)self.outer,sfrK19T(self.outer.layer.transform),ol?sfrK19T(ol.transform):@"nil",NSStringFromCGRect(self.outer.bounds),NSStringFromCGPoint(self.outer.layer.position),self.outer.layer.animationKeys ?: @[],(void *)self.wrapper,sfrK19T(self.wrapper.layer.transform),wl?sfrK19T(wl.transform):@"nil",NSStringFromCGRect(self.wrapper.bounds),NSStringFromCGPoint(self.wrapper.layer.position),self.wrapper.layer.animationKeys ?: @[]];

    // king21: after the old transition host detaches, find any live SBIconView
    // carrying the same icon model in SpringBoard windows. Read-only and bounded.
    if (self.hostModel) {
        id live=sfrK21IconModel(self.hostView);
        if (!live || live != self.hostModel) self.hostModel=live;
    }
    if (self.count <= 40 || (self.count % 6) == 0) @try {
        NSMutableArray<UIView *> *hosts=[NSMutableArray array];
        if (self.hostView) [hosts addObject:self.hostView];
        if (self.hostModel) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    int budget=500; sfrK21FindHosts(w,self.hostModel,hosts,&budget);
                    if (hosts.count >= 8) break;
                }
                if (hosts.count >= 8) break;
            }
        }
        [self.rows appendFormat:@"\nSFRK21HOSTS event=%u n=%d model=%p count=%lu",self.event,self.count,(void *)self.hostModel,(unsigned long)hosts.count];
        for (UIView *v in hosts) {
            CALayer *vp=(CALayer *)v.layer.presentationLayer; CGRect wr=sfrK21WindowRect(v);
            [self.rows appendFormat:@"\nSFRK21HOST event=%u n=%d role=folderModelMatch cls=%s ptr=%p model=%p parent=%p window=%d frame=%@ bounds=%@ center=%@ modelT=%@ pT=%@ pB=%@ pPos=%@ windowRect=%@ hidden=%d alpha=%.3f keys=%@",
              self.event,self.count,object_getClassName(v) ?: "",(void *)v,(void *)sfrK21IconModel(v),(void *)v.superview,v.window?1:0,NSStringFromCGRect(v.frame),NSStringFromCGRect(v.bounds),NSStringFromCGPoint(v.center),sfrK19T(v.layer.transform),vp?sfrK19T(vp.transform):@"nil",vp?NSStringFromCGRect(vp.bounds):@"nil",vp?NSStringFromCGPoint(vp.position):@"nil",CGRectIsNull(wr)?@"null":NSStringFromCGRect(wr),v.hidden,v.alpha,v.layer.animationKeys ?: @[]];
            [self k22LogAncestorChainForHost:v];
        }
    } @catch (NSException *e) {}
    int grid=0;
    for(UIView *v in self.views){ CALayer *p=(CALayer *)v.layer.presentationLayer; const char *cn=object_getClassName(v) ?: "";
      BOOL isGrid=strstr(cn,"SBIconView") && !strstr(cn,"SBFolderIconImageView") && v!=self.wrapper.superview; if(isGrid && grid++>=9)continue;
      CGRect rect=CGRectNull; @try { if(v.window){ CALayer *wl=(CALayer *)v.layer.presentationLayer; rect=wl?[wl convertRect:wl.bounds toLayer:v.window.layer]:[v convertRect:v.bounds toView:v.window]; } } @catch(NSException *e){}
      [self.rows appendFormat:@"\nSFRK19VIEW event=%u n=%d role=%@ cls=%s ptr=%p parent=%p modelB=%@ modelC=%@ modelT=%@ pT=%@ pB=%@ pPos=%@ windowRect=%@ hidden=%d alpha=%.3f corner=%.3f mask=%@ contentsRect=%@",
       self.event,self.count,isGrid?@"gridCandidate":@"backgroundCandidate",cn,(void *)v,(void *)v.superview,NSStringFromCGRect(v.bounds),NSStringFromCGPoint(v.center),sfrK19T(v.layer.transform),p?sfrK19T(p.transform):@"nil",p?NSStringFromCGRect(p.bounds):@"nil",p?NSStringFromCGPoint(p.position):@"nil",CGRectIsNull(rect)?@"null":NSStringFromCGRect(rect),v.hidden,v.alpha,v.layer.cornerRadius,v.layer.mask?NSStringFromCGRect(v.layer.mask.bounds):@"nil",NSStringFromCGRect(v.layer.contentsRect)];
    }
    BOOL anyKeys=self.outer.layer.animationKeys.count || self.wrapper.layer.animationKeys.count; for(UIView *v in self.views) if(v.layer.animationKeys.count){anyKeys=YES;break;}
    if(self.count>=3 && fabs(x-self.prevX)<0.002 && fabs(y-self.prevY)<0.002 && !anyKeys) self.stable++; else self.stable=0;
    self.prevX=x; self.prevY=y;
    if(!self.watchClose && self.stable>=3)[self finish:"stable3"];
    else if((now-self.start)>=(self.watchClose ? 1.8 : 1.5))[self finish:self.watchClose ? "closeTail1p8s" : "timeout1p5s"];
    else if(self.count >= (self.watchClose ? 240 : 90))[self finish:self.watchClose ? "max240" : "max90"];
}
- (void)finish:(const char *)why {
    [self.link invalidate]; self.link=nil;
    [self.rows appendFormat:@"\nSFRK19END event=%u frames=%d reason=%s elapsedMs=%.2f",self.event,self.count,why,(CACurrentMediaTime()-self.start)*1000.0];
    sfrK19AsyncFlush([self.rows copy]); if(sfrK19ActiveSampler==self){sfrK19ActiveSampler=nil;sfrK19TrackedViews=nil;}
}
@end
static void sfrK19Start(unsigned int event,id animator,UIView *icon,UIView *wrapper,BOOL watchClose) {
    if(![NSThread isMainThread])return;
    SFRKing19Sampler *old=(SFRKing19Sampler *)sfrK19ActiveSampler; if(old)[old finish:"superseded"];
    SFRKing19Sampler *s=[SFRKing19Sampler new]; s.event=event;s.watchClose=watchClose;s.animator=animator;s.icon=icon;s.wrapper=wrapper;s.outer=wrapper.superview.superview;s.start=CACurrentMediaTime();s.rows=[NSMutableString stringWithFormat:@"SFRK19BEGIN event=%u animator=%p icon=%p wrapper=%p outer=%p maxFrames=%d maxDurationMs=%d",event,animator,(void *)icon,(void *)wrapper,(void *)s.outer,watchClose?240:90,watchClose?1800:1500];s.views=sfrK19Views(icon,wrapper); s.hostView=wrapper.superview; s.hostModel=sfrK21IconModel(s.hostView); s.k22ChainState=[NSMutableDictionary dictionary]; [s.rows appendFormat:@"\nSFRK21IDENTITY event=%u host=%p model=%p icon=%@",event,(void *)s.hostView,(void *)s.hostModel,sfrK21KVC(s.hostModel,@"displayName") ?: @"nil"];
    [s.rows appendFormat:@"\nSFRK19ANIM event=%u role=outer ptr=%p keys=%@",event,(void *)s.outer,s.outer.layer.animationKeys ?: @[]];
    for(NSString *key in s.outer.layer.animationKeys){CAAnimation *a=[s.outer.layer animationForKey:key];[s.rows appendFormat:@"\nSFRK19ANIMDETAIL event=%u role=outer key=%@ %@",event,key,sfrK19AnimInfo(a)];}
    [s.rows appendFormat:@"\nSFRK19ANIM event=%u role=wrapper ptr=%p keys=%@",event,(void *)wrapper,wrapper.layer.animationKeys ?: @[]];
    for(NSString *key in wrapper.layer.animationKeys){CAAnimation *a=[wrapper.layer animationForKey:key];[s.rows appendFormat:@"\nSFRK19ANIMDETAIL event=%u role=wrapper key=%@ %@",event,key,sfrK19AnimInfo(a)];}
    NSMutableSet *ids=[NSMutableSet set]; for(UIView *v in s.views)[ids addObject:[NSValue valueWithPointer:(__bridge const void *)v]]; sfrK19TrackedViews=[ids copy]; sfrK19ActiveSampler=s;
    s.link=[CADisplayLink displayLinkWithTarget:s selector:@selector(tick:)]; [s.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
static void sfrK19Setter(UIView *v,const char *what,CGRect b,CGAffineTransform t) {
    if(!sfrK19ActiveSampler || ![NSThread isMainThread] || ![sfrK19TrackedViews containsObject:[NSValue valueWithPointer:(__bridge const void *)v]])return;
    SFRKing19Sampler *s=(SFRKing19Sampler *)sfrK19ActiveSampler;
    [s.rows appendFormat:@"\nSFRK19SET event=%u t=%.6f cls=%@ ptr=%p setter=%s requestedBounds=%@ requestedAffine=[%.4f,%.4f,%.4f,%.4f,%.3f,%.3f] afterFrame=%@ afterBounds=%@ afterCenter=%@ afterModelT=%@",s.event,CACurrentMediaTime(),NSStringFromClass(v.class),(void *)v,what,NSStringFromCGRect(b),t.a,t.b,t.c,t.d,t.tx,t.ty,NSStringFromCGRect(v.frame),NSStringFromCGRect(v.bounds),NSStringFromCGPoint(v.center),sfrK19T(v.layer.transform)];
}

