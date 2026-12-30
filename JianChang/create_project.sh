#!/bin/bash
# 一键重建「键畅 / JianChang」完整 Theos roothide 工程
# 用法: bash create_project.sh [目标目录]   默认写到脚本所在目录
set -e
DEST="${1:-$(cd "$(dirname "$0")" && pwd)}"
mkdir -p "$DEST/prefs/Resources" "$DEST/stubs/Preferences"

cat > "$DEST/Makefile" <<'JC_EOF'
# JianChang / 键畅 — Theos roothide Makefile
# 目标：iPhone 13 Pro Max / iOS 15.3.1 / Dopamine 2.4.9.25 / RootHide / ElleKit
# 双架构 arm64 + arm64e（roothide），最低目标 iOS 15.0，不依赖任何第三方引擎

THEOS_PACKAGE_SCHEME = roothide
TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = JianChang
JianChang_FILES = Tweak.xm
JianChang_FRAMEWORKS = Foundation UIKit CoreFoundation QuartzCore
JianChang_CFLAGS = -fobjc-arc -Wno-unused-parameter

include $(THEOS_MAKE_PATH)/tweak.mk

# PreferenceLoader 入口 plist 必须随包安装，否则设置页不显示
after-stage::
	install -d $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences
	cp -f prefs/Resources/JianChangEntry.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/JianChang.plist

# 主 tweak + prefs 子工程
SUBPROJECTS += prefs
include $(THEOS_MAKE_PATH)/aggregate.mk
JC_EOF

cat > "$DEST/control" <<'JC_EOF'
Package: com.local.jianchang
Name: JianChang
Version: 1.0.15
Architecture: iphoneos-arm64e
Description: 键畅 · 解锁后一次性预热，支持可选静默模式。
Maintainer: King
Author: King
Section: Tweaks
Depends: mobilesubstrate, preferenceloader
JC_EOF

cat > "$DEST/JianChang.plist" <<'JC_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Filter</key>
	<dict>
		<key>Bundles</key>
		<array>
			<string>com.apple.springboard</string>
			<string>com.openminis.app</string>
		</array>
	</dict>
</dict>
</plist>
JC_EOF

cat > "$DEST/Tweak.xm" <<'JC_EOF'
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <notify.h>
#import <QuartzCore/QuartzCore.h>

// No keyboard process injection, input-mode override or hidden key window.
@interface NSObject (JCReadOnlyQueries)
+ (instancetype)sharedInstance;
- (BOOL)isUILocked;
- (BOOL)isLockScreenVisible;
- (BOOL)isShowingHomescreen;
- (id)_accessibilityFrontMostApplication;
@end
static CFStringRef const domain=CFSTR("com.local.jianchang");
static BOOL flag(CFStringRef key,BOOL def){
 Boolean valid=false; Boolean val=CFPreferencesGetAppBooleanValue(key,domain,&valid);
 return valid?val:def;
}
static BOOL enabled(void){
 CFPreferencesAppSynchronize(domain);
 return flag(CFSTR("JCEnabled"),YES) && flag(CFSTR("JCWarmOnce"),NO);
}
static void statusLine(NSString *line){
 NSDateFormatter *fmt=[NSDateFormatter new];fmt.dateFormat=@"MM-dd HH:mm:ss";
 NSString *msg=[NSString stringWithFormat:@"%@  %@",[fmt stringFromDate:[NSDate date]],line];
 CFPreferencesSetAppValue(CFSTR("JCWarmResult"),(__bridge CFStringRef)msg,domain);
 CFPreferencesAppSynchronize(domain);
 if(flag(CFSTR("JCLog"),NO))NSLog(@"[JianChang 1.0.15] %@",msg);
}
static double nowJC(void){return NSProcessInfo.processInfo.systemUptime;}
static void afterJC(double t,dispatch_block_t work){dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(t*NSEC_PER_SEC)),dispatch_get_main_queue(),work);}
typedef NS_ENUM(int,JCScreen){JCUnknown,JCLocked,JCCover,JCBusy,JCHome};
static BOOL minis;
static BOOL relayEnabled(void){
 return enabled() && flag(CFSTR("JCQuiet"),NO) && flag(CFSTR("JCRelay"),NO);
}
static bool freshJC(double issued,double now){return issued>0 && now>=issued && now-issued<4.0;}
static BOOL stampJC(double value){
 CFPreferencesSetAppValue(CFSTR("JCOffer"),value>0?(__bridge CFNumberRef)@(value):NULL,domain);
 return CFPreferencesAppSynchronize(domain);
}
static const char *const jcReadyName="com.local.jianchang.offer115";
static double jcPickupMS;
static BOOL offerJC(void){
 @try{
  id a=[UIApplication.sharedApplication _accessibilityFrontMostApplication];
  if(![a respondsToSelector:@selector(bundleIdentifier)] || ![[a bundleIdentifier] isEqualToString:@"com.openminis.app"] || !stampJC(nowJC()))return NO;
  notify_post(jcReadyName); // hint only: receiver still validates the stored offer
  return YES;
 }@catch(NSException *e){return NO;}
}
static JCScreen screenJC(void){
 @try{
  if(minis){
   UIApplication *a=UIApplication.sharedApplication;
   return a.applicationState==UIApplicationStateActive && a.protectedDataAvailable && !UIAccessibilityIsVoiceOverRunning()?JCHome:JCBusy;
  }
  Class c=NSClassFromString(@"SBLockScreenManager");
  id lock=[c respondsToSelector:@selector(sharedInstance)]?[c sharedInstance]:nil;
  UIApplication *app=UIApplication.sharedApplication;
  if(![lock respondsToSelector:@selector(isUILocked)] || ![lock respondsToSelector:@selector(isLockScreenVisible)])return JCUnknown;
  if([lock isUILocked])return JCLocked;
  if([lock isLockScreenVisible])return JCCover;
  if(![app respondsToSelector:@selector(isShowingHomescreen)] || ![app respondsToSelector:@selector(_accessibilityFrontMostApplication)])return JCUnknown;
  if([app _accessibilityFrontMostApplication])return JCBusy;
  if(![app isShowingHomescreen] || app.applicationState!=UIApplicationStateActive)return JCCover;
  return JCHome;
 }@catch(NSException *ex){return JCUnknown;}
}
#import <objc/runtime.h>
// iOS 15 UIKeyboard. Never ask an inactive window to take focus.
@interface NSObject (JCSystemKeyboard)
+ (void)initImplementationNow __attribute__((objc_method_family(none)));
+ (bool)hasInputOrAssistantViewsOnScreen;
@end
static bool jcEarlyGate(bool opt,bool quiet,double delay,bool tried,bool visible,bool keyReady){
 return opt && quiet && delay==0 && !tried && visible && !keyReady;
}
static bool jcMatches(Class cls,SEL sel,char expected){
 Method m=class_getClassMethod(cls,sel);
 if(!m || method_getNumberOfArguments(m)!=2)return false;
 char kind[8]={};method_getReturnType(m,kind,sizeof(kind));
 return kind[0]==expected && !kind[1] && [cls respondsToSelector:sel];
}
static NSString *jcPrepare(BOOL (^stillWaiting)(void)){
 @try{
  if(![NSThread isMainThread] || UIAccessibilityIsVoiceOverRunning() || !UIApplication.sharedApplication.protectedDataAvailable || !enabled() || !flag(CFSTR("JCInitOnce"),NO) || screenJC()!=JCHome)return @"系统状态不允许";
  Class c=NSClassFromString(@"UIKeyboard");
  if(!c || !jcMatches(c,@selector(initImplementationNow),'v') || !jcMatches(c,@selector(hasInputOrAssistantViewsOnScreen),'B'))return @"接口不可用或签名不符";
  if([c hasInputOrAssistantViewsOnScreen])return @"已有输入视图，跳过";
  if(screenJC()!=JCHome || !UIApplication.sharedApplication.protectedDataAvailable || !stillWaiting())return @"桌面状态已变化";
  double began=nowJC();
  [c initImplementationNow];
  return [NSString stringWithFormat:@"初始化接口返回 %.1f ms（扩展未确认）",(nowJC()-began)*1000.0];
 }@catch(NSException *e){return @"接口异常，跳过";}
}
// Only sampled from the existing window pool. No view text, no full image paths.
@interface JCWindowNote : NSObject
@property(nonatomic,copy) NSString *home,*keys,*last,*cv,*sg;
@property(nonatomic,copy) NSString *events,*lastGate,*gates,*sceneSeen;
@property(nonatomic) NSUInteger nEvents,nGates;
@property(nonatomic) double lastSample;
@property(nonatomic) BOOL sawKey;
@property(nonatomic) BOOL pendingHome;
@property(nonatomic) NSUInteger count;
@property(nonatomic) double origin,cvLast;
@end
@implementation JCWindowNote
// Diagnostic only. Never request focus from a notification.
-(void)focusEvent:(NSNotification *)n{
 @try{
  UIWindow *w=n.object;
  if(![NSThread isMainThread] || ![w isKindOfClass:UIWindow.class] || w.screen!=UIScreen.mainScreen || ![NSStringFromClass(w.class) isEqualToString:@"SBHomeScreenWindow"])return;
  if(++_nEvents<=4)self.events=[(self.events?:@"") stringByAppendingFormat:@" %@%.0f",[n.name isEqual:UIWindowDidBecomeKeyNotification]?@"获":@"失",(nowJC()-self.origin)*1000];
 }@catch(NSException *ignored){}
}
-(void)trackDesktop:(UIWindow *)w timeMS:(double)ms key:(BOOL)active{
 @try{
  self.lastSample=ms;
  UIWindowScene *scene=w.windowScene;
  BOOL local=scene && scene.keyWindow==w;
  if(local && !self.sceneSeen)self.sceneSeen=[NSString stringWithFormat:@"%.0f ms",ms];
  if(active)self.sawKey=YES;
  NSString *reason=@"通过";
  if(w.hidden || w.alpha<0.9 || CGRectIsEmpty(w.bounds))reason=@"不可见";
  else if(!w.userInteractionEnabled)reason=@"禁交互";
  else if(!active)reason=@"非主";
  else if(scene && scene.activationState!=UISceneActivationStateForegroundActive)reason=@"非前台";
  else if(w.rootViewController.presentedViewController)reason=@"有弹层";
  else if(CGRectGetWidth(w.bounds)<UIScreen.mainScreen.bounds.size.width*0.85 || CGRectGetHeight(w.bounds)<UIScreen.mainScreen.bounds.size.height*0.85)reason=@"尺寸不足";
  NSString *state=[NSString stringWithFormat:@"%@/%@/%@",active?@"主":@"非主",!scene?@"无场景":(local?@"场景主":@"场景非主"),reason];
  if(![state isEqual:self.lastGate]){
   self.lastGate=state;
   if(++_nGates<=3)self.gates=[(self.gates?:@"") stringByAppendingFormat:@"\n%.0f %@",ms,state];
  }
 }@catch(NSException *ignored){}
}
-(void)sample:(NSArray<UIWindow *> *)pool{
 @try{
  self.pendingHome=NO;
  double ms=(nowJC()-self.origin)*1000.0;
  NSString *key=nil;
  for(UIWindow *w in pool){
   if(w.screen!=UIScreen.mainScreen)continue;
   NSString *n=NSStringFromClass(w.class);
   BOOL active=w.isKeyWindow;
   if([n isEqualToString:@"SBHomeScreenWindow"])[self trackDesktop:w timeMS:ms key:active];
   if(active){
    if(!key)key=n;
    if(!self.sg && [n isEqualToString:@"SGPanelWindow"]){
     const char *path=class_getImageName(w.class);
     self.sg=path?([NSString stringWithUTF8String:path].lastPathComponent?:@"未知"):@"未知";
    }
    if([n isEqualToString:@"CVPanelWindow"]){
     key=n;self.cvLast=ms;
     if(!self.cv){
      const char *path=class_getImageName(w.class);
      NSString *file=path?[NSString stringWithUTF8String:path].lastPathComponent:nil;
      self.cv=[NSString stringWithFormat:@"%@ %.0f",file?:@"来源未知",ms];
     }
    }
   }
   if(!active && [n isEqualToString:@"SBHomeScreenWindow"] && !w.hidden && w.alpha>=0.9 && !CGRectIsEmpty(w.bounds))self.pendingHome=YES;
   if(self.home || w.hidden || w.alpha<0.9 || CGRectIsEmpty(w.bounds))continue;
   NSString *kind=n.lowercaseString;
   if([kind containsString:@"homescreen"] || [kind containsString:@"iconwindow"] || [NSStringFromClass(w.rootViewController.class).lowercaseString containsString:@"homescreen"]){
    self.home=[NSString stringWithFormat:@"%.0f ms %@（%@）",ms,n,active?@"主":@"非主"];
   }
  }
  key=key?:@"无";
  if(![self.last isEqualToString:key] && self.count<4){
   self.keys=[(self.keys?:@"") stringByAppendingFormat:@"\n%.0f ms %@",ms,key];self.last=key;self.count++;
  }
 }@catch(NSException *ignored){}
}
-(NSString *)report{
 NSString *extra=self.cv?[NSString stringWithFormat:@"\nCV 来源 %@ 至 %.0f ms（采样）",self.cv,self.cvLast]:@"";
 if(self.sg)extra=[extra stringByAppendingFormat:@"\nSG 来源 %@",self.sg];
 if(self.gates || self.events){
  NSString *tail=self.nGates>3?[@"\n末次 " stringByAppendingString:self.lastGate]:@"";
  return [NSString stringWithFormat:@"\n桌面通知(ms)：%@%@\n桌面采样(ms)：%@%@\n主采样：%@，场景主首次：%@\n末次桌面样本 %.0f ms\n主窗口摘录%@%@",self.events?:@"未收到",self.nEvents>4?@"…":@"",self.gates?:@"无",tail,self.sawKey?@"有":@"无",self.sceneSeen?:@"未见",self.lastSample,self.keys?:@"无",extra];
 }
 return [NSString stringWithFormat:@"\n可见桌面候选：%@\n主窗口采样%@%@",self.home?:@"未识别",self.keys?:@"无",extra];
}
@end
// UIKit still supports SpringBoard windows not associated with a scene on iOS 15.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static UIWindow *homeWindow(NSString **detail,JCWindowNote *note){
 UIApplication *app=UIApplication.sharedApplication;
 NSMutableOrderedSet<UIWindow *> *pool=[NSMutableOrderedSet orderedSet];
 NSUInteger active=0,visible=0,keys=0;
 for(UIScene *sc in app.connectedScenes){
  if(![sc isKindOfClass:UIWindowScene.class] || sc.activationState!=UISceneActivationStateForegroundActive)continue;
  UIWindowScene *ws=(UIWindowScene *)sc;
  if(ws.screen==UIScreen.mainScreen){active++;[pool addObjectsFromArray:ws.windows];}
 }
 if(app.keyWindow)[pool addObject:app.keyWindow];
 [pool addObjectsFromArray:app.windows];
 [note sample:pool.array];
 NSString *reason=@"没有可见主窗口";
 UIWindow *chosen=nil;
 for(UIWindow *w in pool){
  if(w.screen!=UIScreen.mainScreen || w.hidden || w.alpha<0.9 || !w.userInteractionEnabled || CGRectIsEmpty(w.bounds))continue;
  visible++;
  if(!w.isKeyWindow)continue;
  keys++;
  NSString *name=NSStringFromClass(w.class);
  NSString *kind=name.lowercaseString;
  reason=[NSString stringWithFormat:@"%@ 层级%.0f",name,(double)w.windowLevel];
  if(w.windowScene && w.windowScene.activationState!=UISceneActivationStateForegroundActive){reason=[reason stringByAppendingString:@" 非前台"];continue;}
  if(w.rootViewController.presentedViewController){reason=[reason stringByAppendingString:@" 有弹层"];continue;}
  BOOL home=[kind containsString:@"homescreen"] || [kind containsString:@"iconwindow"] || [NSStringFromClass(w.rootViewController.class).lowercaseString containsString:@"homescreen"];
  if([kind containsString:@"alert"] || [kind containsString:@"lockscreen"] || [kind containsString:@"cover"] || [kind containsString:@"keyboard"] || [kind containsString:@"texteffects"] || [kind containsString:@"overlay"] || [kind containsString:@"statusbar"])continue;
  if([name isEqualToString:@"SGPanelWindow"] || [name isEqualToString:@"CVPanelWindow"])continue;
  if(!home && (w.windowLevel!=UIWindowLevelNormal || !w.rootViewController))continue;
  if(CGRectGetWidth(w.bounds)<UIScreen.mainScreen.bounds.size.width*0.85 || CGRectGetHeight(w.bounds)<UIScreen.mainScreen.bounds.size.height*0.85)continue;
  if(!chosen || home)chosen=w;
 }
 if(detail)*detail=[NSString stringWithFormat:@"前台场景%lu，窗口%lu，可见%lu，主窗口%lu。%@",(unsigned long)active,(unsigned long)pool.count,(unsigned long)visible,(unsigned long)keys,reason];
 return chosen;
}
#pragma clang diagnostic pop
static BOOL hasEditor(UIView *v){
 if(v.isFirstResponder && [v conformsToProtocol:@protocol(UIKeyInput)])return YES;
 for(UIView *child in v.subviews)if(hasEditor(child))return YES;
 return NO;
}
// Only animate the presentation of the dedicated keyboard window. Never write
// its alpha, hidden state or interaction flags. All visibility work is bounded.
@interface NSObject (JCKeyboardSurface)
+ (id)remoteKeyboardWindowForScreen:(UIScreen *)screen create:(BOOL)create;
@end
static NSString *const JCQuietKey=@"com.local.jianchang.quiet107";
static UIWindow *keyboardSurface(BOOL create){
 Class c=NSClassFromString(@"UIRemoteKeyboardWindow");
 if(![c respondsToSelector:@selector(remoteKeyboardWindowForScreen:create:)])return nil;
 UIWindow *win=[c remoteKeyboardWindowForScreen:UIScreen.mainScreen create:create];
 if(![win isKindOfClass:c] || ![win isKindOfClass:UIWindow.class] || win.screen!=UIScreen.mainScreen || win.isKeyWindow)return nil;
 return win;
}
@interface JCQuietSurface : NSObject {
 __weak UIWindow *target;
 BOOL released;
}
-(BOOL)prepare;
-(BOOL)intact;
-(void)close;
-(void)watchDismissal:(BOOL)desktopExit;
@end
@implementation JCQuietSurface
-(BOOL)prepare{
 UIWindow *k=keyboardSurface(YES);
 if(!k || [k.layer animationForKey:JCQuietKey])return NO;
 target=k;
 CABasicAnimation *a=[CABasicAnimation animationWithKeyPath:@"opacity"];
 a.fromValue=@0; a.toValue=@0; a.duration=3.2; a.removedOnCompletion=YES;
 [k.layer addAnimation:a forKey:JCQuietKey];
 afterJC(3.2,^{[self close];});
 return [k.layer animationForKey:JCQuietKey]!=nil;
}
-(BOOL)intact{
 UIWindow *k=target;
 return !released && k && keyboardSurface(NO)==k && [k.layer animationForKey:JCQuietKey]!=nil;
}
-(void)close{
 if(released)return;
 released=YES;[NSNotificationCenter.defaultCenter removeObserver:self];
 [target.layer removeAnimationForKey:JCQuietKey];target=nil;
}
-(void)endNotice:(NSNotification *)n{[self close];}
-(void)watchDismissal:(BOOL)desktopExit{
 if(released)return;
 for(NSString *name in @[UIKeyboardDidHideNotification,UIKeyboardWillShowNotification,UITextFieldTextDidBeginEditingNotification,UITextViewTextDidBeginEditingNotification,UIApplicationProtectedDataWillBecomeUnavailable])
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(endNotice:) name:name object:nil];
 // Losing desktop activation is the transition we must cover, not a dismissal.
 if(!desktopExit)[NSNotificationCenter.defaultCenter addObserver:self selector:@selector(endNotice:) name:UIApplicationWillResignActiveNotification object:nil];
 afterJC(0.46,^{[self close];});
}
@end
typedef NS_ENUM(int,JCPhase){JCWaiting,JCDelay,JCRequested,JCClosed};
@interface JCOnce : NSObject<UITextFieldDelegate,UIGestureRecognizerDelegate>{
 UITapGestureRecognizer *yieldTap; BOOL yieldNow;
 JCPhase phase; int lockToken; double firstHome,firstWindow,start,shown,changed,delay,checking;
 BOOL earlyOpt,earlyTried; NSString *earlyReport;
 JCWindowNote *notes; NSUInteger ticket; BOOL quiet; JCQuietSurface *surface;
 NSUInteger changes; UITextField *field; __weak UIWindow *host;
}
-(void)startWatching;
-(void)relay;
-(void)tick;
-(void)schedule:(double)seconds;
-(void)finish:(NSString *)result;
@end
static bool jcDesktopTail(bool inApp,bool yielding,bool quiet,bool requested,bool owned,bool evidence,bool unlocked){
 return !inApp && !yielding && quiet && requested && owned && evidence && unlocked;
}
static JCOnce *session;
@implementation JCOnce
-(void)finish:(NSString *)result{
 if(phase==JCClosed)return;
 phase=JCClosed;
 if(yieldTap){UITapGestureRecognizer *tap=yieldTap;tap.delegate=nil;yieldTap=nil;afterJC(0,^{[tap.view removeGestureRecognizer:tap];});}
 if(lockToken>=0){notify_cancel(lockToken);lockToken=-1;}
 [NSNotificationCenter.defaultCenter removeObserver:self];
 UITextField *owned=field;field=nil;
 JCQuietSurface *guard=surface;surface=nil;
 BOOL focused=owned.isFirstResponder;
 BOOL tail=!yieldNow && guard && focused && host.isKeyWindow && screenJC()==JCHome;
 // Cover only this process's existing warmup surface. Never create another one here.
 BOOL desktopExit=NO;
 if(!minis && guard && owned && start>0 && !yieldNow){
  JCScreen state=screenJC();
  BOOL safe=UIApplication.sharedApplication.protectedDataAvailable && (state==JCHome || state==JCBusy || state==JCCover);
  desktopExit=jcDesktopTail(minis,yieldNow,quiet,start>0,owned!=nil,focused || shown>0 || changes>0,safe);
 }
 if(desktopExit || tail)[guard watchDismissal:desktopExit];else [guard close];
 if(owned.isFirstResponder)[owned resignFirstResponder];
 [owned removeFromSuperview];owned.delegate=nil;host=nil;
 if(minis){
  session=nil;
  statusLine([NSString stringWithFormat:@"Minis 接力 · 激活后 %.0f ms 接手\n%@\n%@，接手后 %.0f ms 退出",jcPickupMS,result,start?@"已发请求":@"未请求",(nowJC()-firstHome)*1000]);return;
 }
 if(firstWindow>0)result=[result stringByAppendingFormat:@"\n检测到桌面至首次找到可用窗口：%.0f ms",(firstWindow-firstHome)*1000.0];
 if(start>0){
  result=[result stringByAppendingFormat:@"\n检测到桌面至请求：%.0f ms",(start-firstHome)*1000.0];
  if(!shown)result=[result stringByAppendingFormat:@"\n请求后 %.0f ms 退出，未收到显示通知",(nowJC()-start)*1000.0];
 }else if(firstHome>0){
  result=[result stringByAppendingFormat:@"\n检测到桌面后 %.0f ms 退出，未发起请求",(nowJC()-firstHome)*1000.0];
 }
 if(earlyOpt)result=[NSString stringWithFormat:@"前置初始化：%@\n桌面：%@",earlyReport?:@"未触发",result];
 if(notes)result=[result stringByAppendingString:[notes report]];
 statusLine(quiet?[@"静默 · " stringByAppendingString:result]:result);session=nil;
}
-(void)editorStarted:(NSNotification *)n{
 if(minis && n.object!=field){yieldNow=YES;[self finish:@"用户输入优先"];return;}
 if(phase==JCRequested && n.object!=field){yieldNow=YES;[self finish:@"已退出：其他输入框接管"];}
}
-(void)interrupted:(NSNotification *)n{
 if(phase==JCDelay && [n.name isEqual:UIWindowDidResignKeyNotification])[notes focusEvent:n];
 if(phase==JCWaiting || phase==JCClosed)return;
 if([n.name isEqual:UIWindowDidResignKeyNotification] && n.object!=host)return;
 if(minis || [n.name isEqual:UIApplicationProtectedDataWillBecomeUnavailable])yieldNow=YES;
 [self finish:@"已中止：桌面或焦点改变"];
}
-(void)keyboard:(NSNotification *)n{
 if(phase==JCClosed || phase==JCWaiting)return;
 if(phase==JCDelay){[self finish:@"已跳过：已有键盘活动"];return;}
 if([n.name isEqual:UIKeyboardWillHideNotification]){[self finish:@"键盘提前收起"];return;}
 if(!field.isFirstResponder)return;
 NSNumber *local=n.userInfo[UIKeyboardIsLocalUserInfoKey];
 if(local && !local.boolValue)return;
 NSValue *end=n.userInfo[UIKeyboardFrameEndUserInfoKey];
 if(!end || CGRectGetHeight(CGRectIntersection(end.CGRectValue,UIScreen.mainScreen.bounds))<90)return;
 changed=nowJC();changes++;
 if([n.name isEqual:UIKeyboardDidShowNotification] && !shown)shown=changed;
}
-(BOOL)textField:(UITextField *)tf shouldChangeCharactersInRange:(NSRange)range replacementString:(NSString *)value{
 return NO;
}
-(BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch{
 if(g==yieldTap){yieldNow=YES;[self finish:@"触摸优先"];}
 return NO;
}
-(void)relay{
 lockToken=-1;phase=JCDelay;quiet=YES;firstHome=nowJC();
 @try{
  UIWindow *w=nil;
  for(UIScene *s in UIApplication.sharedApplication.connectedScenes){
   if(![s isKindOfClass:UIWindowScene.class] || s.activationState!=UISceneActivationStateForegroundActive)continue;
   UIWindowScene *ws=(UIWindowScene *)s;
   if(ws.screen!=UIScreen.mainScreen)continue;
   if(w){[self finish:@"多个前台场景"];return;}
   w=ws.keyWindow;
   for(UIWindow *v in ws.windows)if(!v.hidden && hasEditor(v)){[self finish:@"已有输入"];return;}
  }
  Class k=NSClassFromString(@"UIKeyboard");
  if(!w.isKeyWindow || w.hidden || w.alpha<0.9 || !w.userInteractionEnabled || w.windowLevel!=UIWindowLevelNormal || !w.rootViewController || w.rootViewController.presentedViewController || ![w isMemberOfClass:UIWindow.class] || !k || !jcMatches(k,@selector(hasInputOrAssistantViewsOnScreen),'B') || [k hasInputOrAssistantViewsOnScreen]){[self finish:@"主窗口不合适或键盘已在使用"];return;}
  host=w;
  NSNotificationCenter *nc=NSNotificationCenter.defaultCenter;
  for(NSString *n in @[UITextFieldTextDidBeginEditingNotification,UITextViewTextDidBeginEditingNotification])[nc addObserver:self selector:@selector(editorStarted:) name:n object:nil];
  for(NSString *n in @[UIKeyboardWillShowNotification,UIKeyboardDidShowNotification,UIKeyboardWillChangeFrameNotification,UIKeyboardDidChangeFrameNotification,UIKeyboardWillHideNotification])[nc addObserver:self selector:@selector(keyboard:) name:n object:nil];
  for(NSString *n in @[UIApplicationWillResignActiveNotification,UIApplicationProtectedDataWillBecomeUnavailable,UIWindowDidResignKeyNotification,UISceneWillDeactivateNotification])[nc addObserver:self selector:@selector(interrupted:) name:n object:nil];
  yieldTap=[UITapGestureRecognizer new];yieldTap.delegate=self;yieldTap.cancelsTouchesInView=NO;yieldTap.delaysTouchesEnded=NO;[w addGestureRecognizer:yieldTap];
  afterJC(0.08,^{
   @try{
    if(self->phase!=JCDelay)return;
    if(nowJC()-self->firstHome>0.32 || !relayEnabled() || w.windowScene.keyWindow!=w || w.rootViewController.presentedViewController || [k hasInputOrAssistantViewsOnScreen]){[self finish:@"状态变化，放弃"];return;}
    [self request:w];
    if(self->phase==JCRequested)[self schedule:0.04];
   }@catch(NSException *e){[self finish:@"请求异常，已退出"];}
  });
 }@catch(NSException *e){[self finish:@"场景不可用"];}
}
-(void)request:(UIWindow *)w{
 if(phase!=JCDelay)return;
 if(!enabled()){[self finish:@"开关已关闭"];return;}
 if(hasEditor(w) || screenJC()!=JCHome || !w.isKeyWindow){[self finish:@"已跳过：已有输入或不在桌面"];return;}
 if(quiet){
  if(UIAccessibilityIsVoiceOverRunning()){[self finish:@"旁白正在使用，未请求键盘"];return;}
  surface=[JCQuietSurface new];
  if(![surface prepare]){[self finish:@"未取得键盘专用窗口，已跳过"];return;}
  if(phase!=JCDelay || !w.isKeyWindow || screenJC()!=JCHome || hasEditor(w) || ![surface intact]){[self finish:@"桌面或键盘窗口变化，已跳过"];return;}
 }
 host=w;phase=JCRequested;
 CGFloat width=MIN(240.0,CGRectGetWidth(w.bounds)-24.0);
 field=[[UITextField alloc] initWithFrame:CGRectMake((CGRectGetWidth(w.bounds)-width)/2,w.safeAreaInsets.top+30,width,38)];
 field.textAlignment=NSTextAlignmentCenter;field.borderStyle=UITextBorderStyleRoundedRect;
 field.placeholder=@"键畅 · 正在预热，请勿输入";field.delegate=self;
 field.tintColor=UIColor.clearColor;field.autocorrectionType=UITextAutocorrectionTypeNo;
 field.autocapitalizationType=UITextAutocapitalizationTypeNone;field.keyboardType=UIKeyboardTypeDefault;
 if(quiet){
  field.frame=CGRectMake(-4,-4,1,1);field.placeholder=nil;
  field.borderStyle=UITextBorderStyleNone;field.backgroundColor=UIColor.clearColor;
  field.textColor=UIColor.clearColor;field.isAccessibilityElement=NO;
  field.accessibilityElementsHidden=YES;
 }
 [w addSubview:field];
 if(phase!=JCRequested)return;
 if(!w.isKeyWindow || screenJC()!=JCHome || (minis && (hasEditor(w) || w.rootViewController.presentedViewController))){[self finish:@"请求前窗口已切换"];return;}
 start=nowJC();
 if(![field becomeFirstResponder]){[self finish:@"系统未允许临时输入框聚焦"];return;}
 afterJC(2.5,^{if(session && session->phase==JCRequested)[session finish:@"达到 2.5 秒上限，已退出"];});
}
// UIKit may send several wake notifications during one window transition.
// Always recheck after the notification unwinds. Only the newest ticket can run.
-(void)schedule:(double)seconds{
 NSUInteger job=++ticket;
 afterJC(seconds,^{
  if(session==self && self->ticket==job && self->phase!=JCClosed)[self tick];
 });
}
-(void)wake:(NSNotification *)n{
 if(phase==JCDelay && [n.name isEqual:UIWindowDidBecomeKeyNotification])[notes focusEvent:n];
 if(phase!=JCWaiting && phase!=JCDelay)return;
 if(phase==JCWaiting && !checking)checking=nowJC();
 [self schedule:0];
}
-(void)tick{
 if(phase==JCClosed)return;
 @try{
  double t=nowJC();JCScreen s=screenJC();
  if(!minis && phase==JCDelay && delay==0 && quiet && !start && s==JCBusy && t-firstHome<=5 && relayEnabled()){
   [self finish:@"桌面未请求，等待 Minis 接力回报"];
   if(screenJC()!=JCBusy || !offerJC())statusLine(@"桌面未请求，未交接：非 Minis 或无法确认前台");
   return;
  }
  if(minis && (s!=JCHome || !host.isKeyWindow || !field.isFirstResponder)){yieldNow=YES;[self finish:@"焦点已改变"];return;}
  if(minis && t-start>=1.15){[self finish:@"接力到达时限"];return;}
  if(phase==JCWaiting){
   if(s==JCBusy){[self finish:@"已跳过：已打开 App"];return;}
   if(s==JCHome){firstHome=t;phase=JCDelay;}
   else if(t-checking>=4.0){
    checking=0;
    if(s==JCUnknown)[self finish:@"无法确认锁屏或桌面状态，已跳过"];
    else if(s==JCCover)statusLine(@"等待桌面就绪，未请求键盘");
    return;
   }
  }else if(s!=JCHome){
   NSString *why=s==JCBusy?@"已检测到前台 App":s==JCLocked?@"已锁屏":s==JCCover?@"遮盖或桌面非活跃":@"状态未知";
   [self finish:[@"已取消：" stringByAppendingString:why]];return;
  }
  if(phase==JCDelay && t-firstHome>=delay){
   // Bound only window discovery, never delay a ready window.
   const double limit=delay==0?5.0:delay+1.5;
   NSString *detail=nil;
   if(!notes && delay==0){notes=[JCWindowNote new];notes.origin=firstHome;}
   UIWindow *w=homeWindow(&detail,notes);
   if(jcEarlyGate(earlyOpt,quiet,delay,earlyTried,notes.pendingHome,w!=nil) && phase==JCDelay){
    earlyTried=YES;
    double began=nowJC();earlyReport=@"初始化中断";
    NSString *state=jcPrepare(^BOOL{return self->phase==JCDelay && nowJC()-self->firstHome<limit;});
    if(phase!=JCDelay)return;
    earlyReport=[NSString stringWithFormat:@"%.0f ms %@，共 %.1f ms",(began-firstHome)*1000,state,(nowJC()-began)*1000];
   }
   if(!w){
    double left=limit-(nowJC()-firstHome);
    if(left>0){[self schedule:delay==0?MIN(0.04,left):0.15];return;}
    [self finish:[@"未请求键盘：" stringByAppendingString:detail]];return;
   }
   firstWindow=nowJC();
   if(delay==0 && firstWindow-firstHome>limit){[self finish:@"找到窗口时已超过 5 秒，未请求键盘"];return;}
   [self request:w];
  }else if(phase==JCRequested){
   if(!host.isKeyWindow || !field.isFirstResponder){[self finish:@"已中止：焦点已改变"];return;}
   if(quiet && ![surface intact]){[self finish:@"隐藏状态改变，已提前退出"];return;}
   if(t-start>=2.5){[self finish:@"超时，未确认键盘稳定显示"];return;}
   if(shown>0 && t-changed>=0.30 && t-start>=0.80){
    if(quiet){[self finish:[NSString stringWithFormat:@"收到键盘显示通知（%.0f ms），请实测首开速度",(shown-start)*1000.0]];return;}
    [self finish:[NSString stringWithFormat:@"键盘已显示（%.0f ms），输入法未确认",(shown-start)*1000.0]];return;
   }
  }
  if(phase!=JCClosed){
   double next=0.08;
   if(phase==JCWaiting)next=(delay==0 && s==JCCover)?0.04:0.2;
   if(phase==JCDelay)next=MIN(next,MAX(0.001,firstHome+delay-nowJC()));
   [self schedule:next];
  }
 }@catch(NSException *error){[self finish:@"系统窗口不可用，已退出"];}
}
-(void)startWatching{
 lockToken=-1;quiet=flag(CFSTR("JCQuiet"),NO);
 id val=CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("JCWait"),domain));
 NSString *mode=[val isKindOfClass:NSString.class]?val:[val description];
 delay=(!mode || [mode isEqual:@"0"])?0:([mode isEqual:@"0.5"]?0.5:([mode isEqual:@"2"]?2:1));
 earlyOpt=flag(CFSTR("JCInitOnce"),NO);
 statusLine(@"等待首次解锁并返回桌面");
 NSNotificationCenter *nc=NSNotificationCenter.defaultCenter;
 if(quiet)for(NSString *name in @[UITextFieldTextDidBeginEditingNotification,UITextViewTextDidBeginEditingNotification])
  [nc addObserver:self selector:@selector(editorStarted:) name:name object:nil];
 for(NSString *name in @[UIKeyboardWillShowNotification,UIKeyboardDidShowNotification,UIKeyboardWillChangeFrameNotification,UIKeyboardDidChangeFrameNotification,UIKeyboardWillHideNotification])
  [nc addObserver:self selector:@selector(keyboard:) name:name object:nil];
 for(NSString *name in @[UIApplicationWillResignActiveNotification,UIApplicationProtectedDataWillBecomeUnavailable,UIWindowDidResignKeyNotification])
  [nc addObserver:self selector:@selector(interrupted:) name:name object:nil];
 for(NSString *name in @[UIApplicationDidBecomeActiveNotification,UIApplicationProtectedDataDidBecomeAvailable,UISceneDidActivateNotification,UIWindowDidBecomeKeyNotification])
  [nc addObserver:self selector:@selector(wake:) name:name object:nil];
 int token=-1;
 if(notify_register_dispatch("com.apple.springboard.lockstate",&token,dispatch_get_main_queue(),^(int unused){
  JCOnce *current=session;
  if(!current)return;
  if(current->phase==JCWaiting){current->checking=nowJC();[current wake:nil];}
  else if(screenJC()!=JCHome){current->yieldNow=YES;[current finish:@"已取消：锁屏状态改变"];}
 })==NOTIFY_STATUS_OK)lockToken=token;
 [self wake:nil];
 afterJC(300,^{if(session && session->phase==JCWaiting)[session finish:@"5 分钟内未等到可用桌面，已跳过"];});
}
@end
static void installJC(void){
 static dispatch_once_t once;
 dispatch_once(&once,^{
  stampJC(0);
  if(!enabled())return;
  session=[JCOnce new];[session startWatching];
 });
}
static bool jcPickupAllowed(bool done,bool busy,bool enabledNow,bool active,double age){
 return !done && !busy && enabledNow && active && age>=0 && age<0.32;
}
// Only the first activation. All callbacks are serialized on the main queue.
@interface JCOfferWait : NSObject<UIGestureRecognizerDelegate>{
 int token; BOOL done; double began; UITapGestureRecognizer *probe; __weak UIWindow *window;
}
-(void)begin;
@end
@implementation JCOfferWait
-(void)stop{
 if(done)return;
 done=YES;
 if(token>=0){notify_cancel(token);token=-1;}
 [NSNotificationCenter.defaultCenter removeObserver:self];
 UITapGestureRecognizer *g=probe;probe=nil;
 if(g)afterJC(0,^{[g.view removeGestureRecognizer:g];g.delegate=nil;});
}
-(void)cancelOffer:(NSNotification *)n{
 if([n.name isEqual:UIWindowDidResignKeyNotification] && n.object!=window)return;
 [self stop];
}
-(BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch{
 [self stop];return NO;
}
-(void)pickup{
 if(done)return;
 @try{
  if(!jcPickupAllowed(done,session!=nil,relayEnabled(),screenJC()==JCHome,nowJC()-began)){[self stop];return;}
  if(probe && (!window.isKeyWindow || window.windowScene.keyWindow!=window || window.rootViewController.presentedViewController || hasEditor(window))){[self stop];return;}
  id issued=CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("JCOffer"),domain));
  if(![issued isKindOfClass:NSNumber.class] || !freshJC([issued doubleValue],nowJC()))return;
  if(done || session || nowJC()-began>=0.32){[self stop];return;}
  [self stop];
  if(!stampJC(0) || screenJC()!=JCHome || session || nowJC()-began>=0.32)return;
  jcPickupMS=(nowJC()-began)*1000.0;
  session=[JCOnce new];[session relay];
 }@catch(NSException *e){[self stop];[session finish:@"接力条件不可用"];}
}
-(void)begin{
 token=-1;began=nowJC();
 @try{
  int t=-1;
  if(notify_register_dispatch(jcReadyName,&t,dispatch_get_main_queue(),^(int unused){[self pickup];})==NOTIFY_STATUS_OK)token=t;
  [self pickup];if(done)return;
  // A late offer is optional; do not wait without a safe way to yield to a tap.
  for(UIScene *sc in UIApplication.sharedApplication.connectedScenes){
   if(![sc isKindOfClass:UIWindowScene.class] || sc.activationState!=UISceneActivationStateForegroundActive)continue;
   UIWindowScene *ws=(UIWindowScene *)sc;
   if(ws.screen!=UIScreen.mainScreen)continue;
   if(window || !ws.keyWindow){[self stop];return;}
   window=ws.keyWindow;
  }
  UIWindow *w=window;
  if(!w.isKeyWindow || ![w isMemberOfClass:UIWindow.class] || w.windowLevel!=UIWindowLevelNormal || !w.rootViewController || w.rootViewController.presentedViewController || hasEditor(w)){[self stop];return;}
  for(NSString *name in @[UIApplicationWillResignActiveNotification,UIApplicationProtectedDataWillBecomeUnavailable,UISceneWillDeactivateNotification,UIWindowDidResignKeyNotification,UITextFieldTextDidBeginEditingNotification,UITextViewTextDidBeginEditingNotification,UIKeyboardWillShowNotification,UIKeyboardWillChangeFrameNotification])
   [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(cancelOffer:) name:name object:nil];
  probe=[UITapGestureRecognizer new];probe.cancelsTouchesInView=NO;probe.delaysTouchesBegan=NO;probe.delaysTouchesEnded=NO;probe.delegate=self;[w addGestureRecognizer:probe];
  afterJC(0.18,^{[self pickup];}); // one fallback, no repeating timer
  afterJC(0.32,^{[self stop];});
 }@catch(NSException *e){[self stop];}
}
@end
static void activateRelay(void){
 static dispatch_once_t first;
 dispatch_once(&first,^{[[JCOfferWait new] begin];});
}
%ctor {
 @autoreleasepool {
  if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.openminis.app"]){
   minis=YES;
   dispatch_async(dispatch_get_main_queue(),^{
    if(!relayEnabled())return;
    if(UIApplication.sharedApplication.applicationState==UIApplicationStateActive){activateRelay();return;}
    __block id obs=nil;
    obs=[NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n){
     [NSNotificationCenter.defaultCenter removeObserver:obs];obs=nil;activateRelay();
    }];
   });return;
  }
  if(![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.springboard"])return;
  dispatch_async(dispatch_get_main_queue(),^{
   if(UIApplication.sharedApplication.applicationState==UIApplicationStateActive){installJC();return;}
   __block id observer=nil;
   observer=[NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n){
    [NSNotificationCenter.defaultCenter removeObserver:observer];observer=nil;installJC();
   }];
   afterJC(2,^{if(observer){[NSNotificationCenter.defaultCenter removeObserver:observer];observer=nil;installJC();}});
  });
 }
}
JC_EOF

cat > "$DEST/postinst" <<'JC_EOF'
#!/bin/sh
set +e
# 安装阶段不重启桌面：避免安装即 respring 引发循环；由用户自行 respring
chmod 755 /var/jb/Library/MobileSubstrate/DynamicLibraries/JianChang.dylib || true
exit 0
JC_EOF

cat > "$DEST/prerm" <<'JC_EOF'
#!/bin/sh
set +e
# 卸载不自动 respring，避免循环；保留用户偏好文件以便回滚后恢复
exit 0
JC_EOF

cat > "$DEST/prefs/Makefile" <<'JC_EOF'
# JianChangPrefs — PreferenceLoader 原生 PS 设置页
THEOS_PACKAGE_SCHEME = roothide
TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = JianChangPrefs
JianChangPrefs_FILES = JianChangPrefs.xm
JianChangPrefs_FRAMEWORKS = Foundation UIKit
# Preferences 是私有框架，Xcode SDK 不含；用 stubs/ 下的头与 stub dylib 编译链接，
# install_name 指向真机真实路径，运行时由系统 Preferences.framework 提供实现。
JianChangPrefs_CFLAGS = -fobjc-arc -Wno-unused-parameter -I../stubs
JianChangPrefs_LDFLAGS += -F../stubs -framework Preferences
JianChangPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
JC_EOF

cat > "$DEST/prefs/JianChangPrefs.xm" <<'JC_EOF'
#import <Preferences/Preferences.h>
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreFoundation/CFPreferences.h>

@interface JianChangListController : PSListController
- (void)resetDefaults:(id)sender;
@end

@implementation JianChangListController
- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (void)showResult:(id)sender {
    CFStringRef domain=CFSTR("com.local.jianchang");
    CFPreferencesAppSynchronize(domain);
    id result=CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("JCWarmResult"),domain));
    NSString *msg=[result isKindOfClass:[NSString class]]?result:@"暂无记录。请开启注销后拉起一次，再注销并解锁。";
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"上次预热" message:msg preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)resetDefaults:(id)sender {
    CFStringRef domain=CFSTR("com.local.jianchang");
    for(NSString *key in @[@"JCEnabled",@"JCWarmOnce",@"JCWait",@"JCLog",@"JCWarmResult",@"JCQuiet",@"JCEarly",@"JCInitOnce",@"JCRelay",@"JCOffer",@"JCIdleArm",@"JCMergeLayout"])
        CFPreferencesSetAppValue((__bridge CFStringRef)key,NULL,domain);
    CFPreferencesAppSynchronize(domain);
    [self reloadSpecifiers];
}
@end
JC_EOF

cat > "$DEST/prefs/Resources/Info.plist" <<'JC_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>JianChangPrefs</string>
	<key>CFBundleIconFile</key>
	<string>icon.png</string>
	<key>CFBundleIconFiles</key>
	<array>
		<string>icon</string>
	</array>
	<key>CFBundleIcons</key>
	<dict>
		<key>CFBundlePrimaryIcon</key>
		<dict>
			<key>CFBundleIconFiles</key>
			<array>
				<string>icon</string>
			</array>
		</dict>
	</dict>
	<key>CFBundleIdentifier</key>
	<string>com.local.jianchang.prefs</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>键畅</string>
	<key>CFBundlePackageType</key>
	<string>BNDL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0.15</string>
	<key>CFBundleVersion</key>
	<string>1.0.15</string>
	<key>MinimumOSVersion</key>
	<string>15.0</string>
</dict>
</plist>
JC_EOF

cat > "$DEST/prefs/Resources/Root.plist" <<'JC_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>items</key>
	<array>
		<dict>
			<key>cell</key>
			<string>PSGroupCell</string>
			<key>footerText</key>
			<string>修改后请注销。仅限静默预热和立即档。解锁后直接打开 Minis Pro，桌面未请求时才尝试接力。触摸或已有输入则放弃。实验可能出现键盘闪动。</string>
			<key>label</key>
			<string>键畅 1.0.15 · Minis 接力</string>
		</dict>
		<dict>
			<key>cell</key>
			<string>PSSwitchCell</string>
			<key>default</key>
			<true/>
			<key>defaults</key>
			<string>com.local.jianchang</string>
			<key>key</key>
			<string>JCEnabled</string>
			<key>label</key>
			<string>启用键畅</string>
		</dict>
		<dict>
			<key>cell</key>
			<string>PSSwitchCell</string>
			<key>default</key>
			<false/>
			<key>defaults</key>
			<string>com.local.jianchang</string>
			<key>key</key>
			<string>JCWarmOnce</string>
			<key>label</key>
			<string>注销后拉起一次</string>
		</dict>
		<dict>
			<key>cell</key>
			<string>PSSwitchCell</string>
			<key>default</key>
			<false/>
			<key>defaults</key>
			<string>com.local.jianchang</string>
			<key>key</key>
			<string>JCQuiet</string>
			<key>label</key>
			<string>静默预热（实验）</string>
		</dict>
		<dict>
			<key>cell</key>
			<string>PSSwitchCell</string>
			<key>default</key>
			<false/>
			<key>defaults</key>
			<string>com.local.jianchang</string>
			<key>key</key>
			<string>JCInitOnce</string>
			<key>label</key>
			<string>提前初始化键盘（实验）</string>
		</dict>
		<dict>
			<key>cell</key>
			<string>PSSwitchCell</string>
			<key>default</key>
			<false/>
			<key>defaults</key>
			<string>com.local.jianchang</string>
			<key>key</key>
			<string>JCRelay</string>
			<key>label</key>
			<string>Minis Pro 接力（实验）</string>
		</dict>
		<dict>
			<key>cell</key>
			<string>PSSegmentCell</string>
			<key>default</key>
			<string>0</string>
			<key>defaults</key>
			<string>com.local.jianchang</string>
			<key>key</key>
			<string>JCWait</string>
			<key>validTitles</key>
			<array>
				<string>立即</string>
				<string>0.5 秒</string>
				<string>1 秒</string>
				<string>2 秒</string>
			</array>
			<key>validValues</key>
			<array>
				<string>0</string>
				<string>0.5</string>
				<string>1</string>
				<string>2</string>
			</array>
		</dict>
		<dict>
			<key>cell</key>
			<string>PSGroupCell</string>
			<key>footerText</key>
			<string>仅记录最近一次状态。收到显示通知不代表键盘肉眼可见，也不能确认微信输入法已就绪。</string>
			<key>label</key>
			<string>上次预热</string>
		</dict>
		<dict>
			<key>action</key>
			<string>showResult:</string>
			<key>cell</key>
			<string>PSButtonCell</string>
			<key>label</key>
			<string>查看上次结果</string>
		</dict>
		<dict>
			<key>cell</key>
			<string>PSSwitchCell</string>
			<key>default</key>
			<false/>
			<key>defaults</key>
			<string>com.local.jianchang</string>
			<key>key</key>
			<string>JCLog</string>
			<key>label</key>
			<string>额外写入系统日志</string>
		</dict>
		<dict>
			<key>cell</key>
			<string>PSGroupCell</string>
		</dict>
		<dict>
			<key>action</key>
			<string>resetDefaults:</string>
			<key>cell</key>
			<string>PSButtonCell</string>
			<key>label</key>
			<string>恢复默认</string>
		</dict>
	</array>
	<key>title</key>
	<string>键畅</string>
</dict>
</plist>
JC_EOF

cat > "$DEST/prefs/Resources/JianChangEntry.plist" <<'JC_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>entry</key>
	<dict>
		<key>bundle</key>
		<string>JianChangPrefs</string>
		<key>cell</key>
		<string>PSLinkCell</string>
		<key>detail</key>
		<string>JianChangListController</string>
		<key>icon</key>
		<string>icon.png</string>
		<key>isController</key>
		<true/>
		<key>label</key>
		<string>键畅</string>
	</dict>
</dict>
</plist>
JC_EOF

cat > "$DEST/stubs/Preferences/Preferences.h" <<'JC_EOF'
// 仅供编译/链接期使用的 Preferences.framework 私有头声明（不打包进 deb）
// 继承链必须与真机一致：PSListController : PSViewController : UIViewController
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@class PSSpecifier;

@interface PSViewController : UIViewController
- (instancetype)initWithSpecifier:(PSSpecifier *)specifier;
- (void)setSpecifier:(PSSpecifier *)specifier;
@end

@interface PSListController : PSViewController {
    NSArray *_specifiers;
}
- (NSArray *)specifiers;
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
- (void)reloadSpecifiers;
@end

@interface PSSpecifier : NSObject
@end
JC_EOF

cat > "$DEST/stubs/PreferencesStub.m" <<'JC_EOF'
// 仅供链接期导出 PSListController / PSSpecifier 等 ObjC 类符号的 stub，不打包进 deb。
// 生成的 dylib install_name 指向真机 /System/Library/PrivateFrameworks/Preferences.framework/Preferences，
// 运行时由系统真实的 Preferences.framework 提供实现。
#import <Preferences/Preferences.h>

@implementation PSViewController
- (instancetype)initWithSpecifier:(PSSpecifier *)specifier { return [super init]; }
- (void)setSpecifier:(PSSpecifier *)specifier { }
@end

@implementation PSListController
@end

@implementation PSSpecifier
@end
JC_EOF

chmod +x "$DEST/postinst" "$DEST/prerm"
echo "JianChang project created at: $DEST"

HERE="$(cd "$(dirname "$0")" && pwd)"
if [ "$HERE" != "$(cd "$DEST" && pwd)" ]; then cp "$HERE"/prefs/Resources/icon*.png "$DEST/prefs/Resources/"; fi
