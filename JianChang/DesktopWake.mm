#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <notify.h>
@interface NSObject (JC135System)
+(id)sharedInstance;
-(BOOL)isUILocked;
-(BOOL)isLockScreenVisible;
-(BOOL)isShowingHomescreen;
-(id)_accessibilityFrontMostApplication;
+(UIWindow *)remoteKeyboardWindowForScreen:(UIScreen *)screen create:(BOOL)create;
+(BOOL)hasInputOrAssistantViewsOnScreen;
-(NSString *)identifier;
@end
static CFStringRef const domain=CFSTR("com.local.jianchang");
static NSString *const maskKey=@"com.local.jianchang.desktop135";
static double now(void){return CACurrentMediaTime();}
static void later(double sec,dispatch_block_t block){dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(sec*NSEC_PER_SEC)),dispatch_get_main_queue(),block);}
static void report(NSString *text){
 NSString *line=[NSString stringWithFormat:@"%@ · D0135\n%@",NSDate.date,text];
 CFPreferencesSetAppValue(CFSTR("JCWarmResult"),(__bridge CFStringRef)line,domain);
 CFPreferencesAppSynchronize(domain);
}
static BOOL enabled(void){Boolean valid=false;Boolean value=CFPreferencesGetAppBooleanValue(CFSTR("JCLogoutDeskWake"),domain,&valid);return valid?value:YES;}
typedef NS_ENUM(int,State){Unknown,Locked,Cover,Busy,Home};
static State state(void){
 @try{
  Class c=NSClassFromString(@"SBLockScreenManager");
  id lock=[c respondsToSelector:@selector(sharedInstance)]?[c sharedInstance]:nil;
  UIApplication *app=UIApplication.sharedApplication;
  if(![lock respondsToSelector:@selector(isUILocked)]||![lock respondsToSelector:@selector(isLockScreenVisible)])return Unknown;
  if([lock isUILocked]||!app.protectedDataAvailable)return Locked;
  if([lock isLockScreenVisible])return Cover;
  if(![app respondsToSelector:@selector(isShowingHomescreen)]||![app respondsToSelector:@selector(_accessibilityFrontMostApplication)])return Unknown;
  if([app _accessibilityFrontMostApplication])return Busy;
  return [app isShowingHomescreen]&&app.applicationState==UIApplicationStateActive?Home:Cover;
 }@catch(NSException *e){return Unknown;}
}
static BOOL editing(UIView *view){
 if(view.isFirstResponder&&[view conformsToProtocol:@protocol(UIKeyInput)])return YES;
 for(UIView *v in view.subviews)if(editing(v))return YES;
 return NO;
}
static BOOL usable(UIWindow *w){
 NSString *kind=NSStringFromClass(w.class).lowercaseString;
 NSString *root=NSStringFromClass(w.rootViewController.class).lowercaseString;
 return w&&w.isKeyWindow&&w.screen==UIScreen.mainScreen&&!w.hidden&&w.alpha>=.9&&w.userInteractionEnabled&&w.rootViewController&&!w.rootViewController.presentedViewController&&(!w.windowScene||w.windowScene.activationState==UISceneActivationStateForegroundActive)&&([kind containsString:@"homescreen"]||[kind containsString:@"iconwindow"]||[root containsString:@"homescreen"])&&CGRectGetWidth(w.bounds)>=UIScreen.mainScreen.bounds.size.width*.85&&CGRectGetHeight(w.bounds)>=UIScreen.mainScreen.bounds.size.height*.85;
}
static UIWindow *desktop(void){
 UIApplication *a=UIApplication.sharedApplication;
 if(usable(a.keyWindow))return a.keyWindow;
 for(UIWindow *w in a.windows)if(usable(w))return w;
 return nil;
}
static UIWindow *surface(BOOL create){
 Class c=NSClassFromString(@"UIRemoteKeyboardWindow");
 if(![c respondsToSelector:@selector(remoteKeyboardWindowForScreen:create:)])return nil;
 UIWindow *w=[c remoteKeyboardWindowForScreen:UIScreen.mainScreen create:create];
 return [w isKindOfClass:c]&&[w isKindOfClass:UIWindow.class]&&!w.isKeyWindow&&w.screen==UIScreen.mainScreen?w:nil;
}
static BOOL wetype(UITextInputMode *mode){
 if(![mode respondsToSelector:@selector(identifier)])return NO;
 Method m=class_getInstanceMethod(object_getClass(mode),@selector(identifier));
 if(!m||method_getNumberOfArguments(m)!=2)return NO;
 char ret[8]={0};method_getReturnType(m,ret,sizeof ret);
 if(ret[0]!='@')return NO;
 NSString *key=[(id)mode identifier];
 return [key isKindOfClass:NSString.class]&&([key isEqual:@"com.tencent.wetype.keyboard"]||[key hasPrefix:@"com.tencent.wetype.keyboard@"]);
}
@interface JC135Probe:UITextField
@property(nonatomic,strong) UITextInputMode *preferred;
@end
@implementation JC135Probe
-(UITextInputMode *)textInputMode{return self.preferred ?: super.textInputMode;}
@end
@interface JC135Desktop:NSObject<UIGestureRecognizerDelegate,UITextFieldDelegate>
-(void)arm;
@end
static JC135Desktop *session;
@implementation JC135Desktop{
 int token,phase; // 0 waiting, 1 showing, 2 shown, 3 hiding, 4 closed
 NSUInteger ticket;
 double firstHome,started,shown,seekUntil;
 BOOL targetConfirmed,yielding,changedInteraction;
 __weak UIWindow *host;
 UIWindow *keyboard;
 JC135Probe *field;
 UITapGestureRecognizer *tap;
}
-(BOOL)intact{return keyboard&&keyboard==surface(NO)&&[keyboard.layer animationForKey:maskKey];}
-(void)finish:(NSString *)reason{
 if(phase==4)return;
 phase=4;ticket++;
 [NSNotificationCenter.defaultCenter removeObserver:self];
 if(token>=0){notify_cancel(token);token=-1;}
 tap.delegate=nil;[host removeGestureRecognizer:tap];tap=nil;
 @try{if(field.isFirstResponder)[field resignFirstResponder];}@catch(NSException *e){}
 [field removeFromSuperview];field=nil;
 if(changedInteraction){keyboard.userInteractionEnabled=YES;changedInteraction=NO;}
 [keyboard.layer removeAnimationForKey:maskKey];keyboard=nil;host=nil;
 if(started>0){
  NSString *mode=targetConfirmed?@"当前模式：微信输入法":@"未确认微信输入法，不能判定扩展已热";
  reason=[NSString stringWithFormat:@"%@\n%@\n请求后 %.0f ms 结束",reason,mode,(now()-started)*1000];
 }
 report(reason);session=nil;
}
-(void)yield:(NSString *)reason{
 if(phase==4||yielding)return;
 yielding=YES;
 dispatch_async(dispatch_get_main_queue(),^{[self finish:reason];});
}
-(BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)t{
 if(g==tap&&t.type==UITouchTypeDirect)[self yield:@"桌面触摸优先，已退出"];
 return NO;
}
-(BOOL)textField:(UITextField *)f shouldChangeCharactersInRange:(NSRange)r replacementString:(NSString *)s{(void)f;(void)r;(void)s;return NO;}
-(void)interrupt:(NSNotification *)n{
 if([n.name isEqual:UIWindowDidResignKeyNotification]&&n.object!=host)return;
 if(n.object==field)return;
 if(phase>0||firstHome>0)[self yield:@"窗口或输入焦点已切换，已退出"];
}
-(void)hide{
 if(phase!=2||yielding)return;
 @try{
  if(state()!=Home||!host.isKeyWindow||!field.isFirstResponder||![self intact]){[self finish:@"桌面或遮挡已变化，已退出"];return;}
  @try{targetConfirmed=wetype(UITextInputMode.currentInputMode);}@catch(NSException *e){}
  phase=3;
  if(![field resignFirstResponder]&&phase!=4)[self finish:@"系统未接受收起"];
 }@catch(NSException *e){[self finish:@"收起时系统状态已变化"];}
}
-(void)event:(NSNotification *)n{
 if(phase==4||yielding)return;
 NSNumber *local=n.userInfo[UIKeyboardIsLocalUserInfoKey];
 if(local&&!local.boolValue)return;
 if([n.name isEqual:UIKeyboardDidHideNotification]){
  if(phase==3)[self yield:@"桌面静默弹收完成（收到显示、收起通知）"];
  else if(phase==1||phase==2)[self yield:@"键盘提前收起，已退出"];
  return;
 }
 if(phase==0&&firstHome>0){[self yield:@"已有键盘活动，跳过"];return;}
 if(phase!=1||![n.name isEqual:UIKeyboardDidShowNotification]||!field.isFirstResponder)return;
 NSValue *end=n.userInfo[UIKeyboardFrameEndUserInfoKey];
 if(!end||CGRectGetHeight(CGRectIntersection(end.CGRectValue,UIScreen.mainScreen.bounds))<90)return;
 phase=2;shown=now();
 later(.20,^{[self hide];});
}
-(void)begin:(UIWindow *)w{
 Class ui=NSClassFromString(@"UIKeyboard");
 if(![ui respondsToSelector:@selector(hasInputOrAssistantViewsOnScreen)]||[ui hasInputOrAssistantViewsOnScreen]||editing(w)||UIAccessibilityIsVoiceOverRunning()){
  [self finish:@"已有输入或无法确认键盘空闲，跳过"];return;
 }
 keyboard=surface(YES);
 if(!keyboard||keyboard==w||keyboard.windowLevel<=w.windowLevel||[keyboard.layer animationForKey:maskKey]){[self finish:@"未取得可静默遮挡的键盘窗口"];return;}
 CABasicAnimation *a=[CABasicAnimation animationWithKeyPath:@"opacity"];
 a.fromValue=@0;a.toValue=@0;a.duration=3.2;a.removedOnCompletion=YES;
 [keyboard.layer addAnimation:a forKey:maskKey];
 if(keyboard.userInteractionEnabled){changedInteraction=YES;keyboard.userInteractionEnabled=NO;}
 if(![self intact]||!usable(w)||state()!=Home||yielding){[self finish:@"静默条件已变化，未请求键盘"];return;}
 field=[[JC135Probe alloc]initWithFrame:CGRectMake(-100,10,60,30)];
 field.returnKeyType=UIReturnKeySend;field.enablesReturnKeyAutomatically=YES;
 field.accessibilityElementsHidden=YES;field.isAccessibilityElement=NO;field.delegate=self;
 UITextInputMode *choice=nil;unsigned count=0;
 for(UITextInputMode *m in UITextInputMode.activeInputModes)if(wetype(m)){choice=m;count++;}
 if(count==1)field.preferred=choice;
 [w addSubview:field];
 if(![self intact]||!usable(w)||state()!=Home||yielding||editing(w)){[self finish:@"请求前已离开空闲桌面"];return;}
 started=now();phase=1;
 later(2.5,^{if(self->phase!=4)[self finish:self->phase==3?@"已请求收起，未确认收起完成":self->shown?@"已显示，未完成收起":@"未收到键盘显示完成通知"];});
 if(![field becomeFirstResponder]&&phase!=4)[self finish:@"系统未接受隐藏框获焦"];
}
-(void)check{
 if(phase!=0||yielding)return;
 @try{
  State s=state();
  if(s==Busy){[self finish:@"已进入应用，未请求键盘"];return;}
  if(firstHome>0&&now()-firstHome>=2.8){[self finish:@"未等到空闲桌面主窗口"];return;}
  UIWindow *w=nil;
  if(s==Home){
   if(!firstHome)firstHome=now();
   w=desktop();
   if(!host&&w){
    host=w;tap=[[UITapGestureRecognizer alloc]initWithTarget:nil action:nil];tap.delegate=self;
    tap.cancelsTouchesInView=NO;tap.delaysTouchesBegan=NO;tap.delaysTouchesEnded=NO;
    [w addGestureRecognizer:tap];
   }
   if(w&&w==host){[self begin:w];return;}
  }
  if(s==Locked&&!firstHome)return;
  unsigned long rev=++ticket;
  if(firstHome>0||((s==Cover||s==Unknown)&&now()<seekUntil))later(.04,^{if(rev==self->ticket)[self check];});
 }@catch(NSException *e){[self finish:@"桌面或键盘接口异常，已退出"];}
}
-(void)wake:(NSNotification *)n{
 (void)n;
 if(phase!=0||yielding)return;
 seekUntil=now()+3.0;
 unsigned long rev=++ticket;
 later(0,^{if(rev==self->ticket)[self check];});
}
-(void)arm{
 token=-1;
 NSNotificationCenter *nc=NSNotificationCenter.defaultCenter;
 for(NSString *name in @[UIApplicationDidBecomeActiveNotification,UIApplicationProtectedDataDidBecomeAvailable,UISceneDidActivateNotification,UIWindowDidBecomeKeyNotification])
  [nc addObserver:self selector:@selector(wake:) name:name object:nil];
 for(NSString *name in @[UIApplicationWillResignActiveNotification,UIApplicationProtectedDataWillBecomeUnavailable,UIWindowDidResignKeyNotification,UITextFieldTextDidBeginEditingNotification,UITextViewTextDidBeginEditingNotification,UIApplicationDidReceiveMemoryWarningNotification])
  [nc addObserver:self selector:@selector(interrupt:) name:name object:nil];
 for(NSString *name in @[UIKeyboardWillShowNotification,UIKeyboardDidShowNotification,UIKeyboardDidHideNotification])
  [nc addObserver:self selector:@selector(event:) name:name object:nil];
 if(notify_register_dispatch("com.apple.springboard.lockstate",&token,dispatch_get_main_queue(),^(int t){
  if(self->phase==0)[self wake:nil];else if(self->phase!=4&&state()!=Home)[self yield:@"锁屏状态变化，已退出"];
 })!=NOTIFY_STATUS_OK)token=-1;
 report(@"等待注销后首次空闲桌面");
 later(180,^{if(self->phase==0)[self finish:@"等待桌面超时"];});
 [self wake:nil];
}
@end
__attribute__((constructor)) static void setup(void){
 if(![NSBundle.mainBundle.bundleIdentifier isEqual:@"com.apple.springboard"])return;
 dispatch_async(dispatch_get_main_queue(),^{
  CFPreferencesAppSynchronize(domain);
  if(!enabled()){report(@"注销后桌面唤醒已关闭");return;}
  session=[JC135Desktop new];[session arm];
 });
}
