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
Version: 1.0.38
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
			<string>com.apple.mobilenotes</string>
		</array>
	</dict>
</dict>
</plist>
JC_EOF

cat > "$DEST/Tweak.xm" <<'JC_EOF'
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <notify.h>
#include <string.h>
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
 return flag(CFSTR("JCEnabled"),YES);
}
static BOOL warmEnabled(void){return enabled() && flag(CFSTR("JCWarmOnce"),NO);}
static void statusLine(NSString *line){
 NSDateFormatter *fmt=[NSDateFormatter new];fmt.dateFormat=@"MM-dd HH:mm:ss";
 NSString *msg=[NSString stringWithFormat:@"%@  %@",[fmt stringFromDate:[NSDate date]],line];
 CFPreferencesSetAppValue(CFSTR("JCWarmResult"),(__bridge CFStringRef)msg,domain);
 CFPreferencesAppSynchronize(domain);
 if(flag(CFSTR("JCLog"),NO))NSLog(@"[JianChang 1.0.38] %@",msg);
}
static double nowJC(void){return NSProcessInfo.processInfo.systemUptime;}
static void afterJC(double t,dispatch_block_t work){dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(t*NSEC_PER_SEC)),dispatch_get_main_queue(),work);}
typedef NS_ENUM(int,JCScreen){JCUnknown,JCLocked,JCCover,JCBusy,JCHome};
// 0: SpringBoard, 1: Minis, 2: Notes. No shared offer slot.
static int receiverJC;
static int targetJC(NSString *bid){
 if([bid isEqualToString:@"com.openminis.app"])return 1;
 if([bid isEqualToString:@"com.apple.mobilenotes"])return 2;
 return 0;
}
static NSString *appJC(int t){return t==2?@"备忘录":@"Minis";}
static CFStringRef keyJC(int t){return t==2?CFSTR("JCNotesOffer"):CFSTR("JCOffer");}
static const char *readyJC(int t){return t==2?"com.local.jianchang.notes118":"com.local.jianchang.offer115";}
static const char *notesAuthNameJC="com.local.jianchang.notes.auth131";
static const char *notesOfferNameJC="com.local.jianchang.notes.offer131";
// SpringBoard owns the two registrations for the whole short offer window.
static int authOwnerJC=-1,stampOwnerJC=-1;
static uint64_t issuedNotesJC,acceptedNotesJC;
static uint64_t notesMSJC(void){return (uint64_t)(nowJC()*1000.0);}
static void revokeNotesJC(void){
 issuedNotesJC=0;
 if(authOwnerJC>=0){notify_set_state(authOwnerJC,0);notify_cancel(authOwnerJC);authOwnerJC=-1;}
 if(stampOwnerJC>=0){notify_set_state(stampOwnerJC,0);notify_cancel(stampOwnerJC);stampOwnerJC=-1;}
}
static BOOL issueNotesJC(void){
 revokeNotesJC();
 int a=-1,b=-1;
 if(notify_register_check(notesAuthNameJC,&a)!=NOTIFY_STATUS_OK)return NO;
 authOwnerJC=a;
 if(notify_register_check(notesOfferNameJC,&b)!=NOTIFY_STATUS_OK){revokeNotesJC();return NO;}
 stampOwnerJC=b;
 uint64_t ms=notesMSJC();issuedNotesJC=ms;
 if(!ms || notify_set_state(b,ms)!=NOTIFY_STATUS_OK || notify_set_state(a,ms+2500)!=NOTIFY_STATUS_OK || notify_post(notesAuthNameJC)!=NOTIFY_STATUS_OK){revokeNotesJC();return NO;}
 afterJC(2.5,^{if(issuedNotesJC==ms)revokeNotesJC();});
 return YES;
}
static uint64_t notesReadJC(const char *name){
 int t=-1;uint64_t word=0;
 if(notify_register_check(name,&t)!=NOTIFY_STATUS_OK)return 0;
 BOOL ok=notify_get_state(t,&word)==NOTIFY_STATUS_OK;notify_cancel(t);return ok?word:0;
}
static BOOL notesTimeJC(uint64_t expiry,uint64_t now,uint64_t issued){
 return expiry>now && expiry-now<=2500 && (!issued || expiry-2500==issued);
}
static BOOL notesAuthValidJC(void){
 uint64_t expiry=notesReadJC(notesAuthNameJC);
 return notesTimeJC(expiry,notesMSJC(),acceptedNotesJC);
}
static BOOL consumeNotesOfferJC(double *stamp){
 if(acceptedNotesJC)return NO;
 uint64_t ms=notesReadJC(notesOfferNameJC),expiry=notesReadJC(notesAuthNameJC);
 if(!ms || !notesTimeJC(expiry,notesMSJC(),ms))return NO;
 if(stamp)*stamp=(double)ms/1000.0;return YES;
}
static BOOL clearNotesOfferJC(void){
 int t=-1;uint64_t ms=0;
 if(notify_register_check(notesOfferNameJC,&t)!=NOTIFY_STATUS_OK)return NO;
 BOOL ok=notify_get_state(t,&ms)==NOTIFY_STATUS_OK && ms && notesTimeJC(notesReadJC(notesAuthNameJC),notesMSJC(),ms) && notify_set_state(t,0)==NOTIFY_STATUS_OK;
 notify_cancel(t);if(ok)acceptedNotesJC=ms;return ok;
}
static bool canRelayJC(int t,bool m,bool n){return t==1?m:(t==2 && n);}
static BOOL optJC(int t){return canRelayJC(t,flag(CFSTR("JCRelay"),NO),flag(CFSTR("JCNotesRelay"),NO));}
// Local preferences only. 0 absent, 1 off, 2 on, 3 malformed.
static unsigned jcBoolState(CFStringRef key){
 Boolean valid=false;Boolean val=CFPreferencesGetAppBooleanValue(key,domain,&valid);
 if(valid)return val?2:1;
 id raw=CFBridgingRelease(CFPreferencesCopyAppValue(key,domain));
 return raw?3:0;
}
static unsigned jcSample(void){
 CFPreferencesAppSynchronize(domain);
 id raw=CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("JCWait"),domain));
 unsigned mode=!raw?0:[[raw description] isEqualToString:@"0"]?2:1;
 return jcBoolState(CFSTR("JCEnabled")) | (jcBoolState(CFSTR("JCQuiet"))<<2) |
        (jcBoolState(CFSTR("JCNotesRelay"))<<4) | (mode<<6);
}
// Defaults: global on and immediate; quiet and Notes require explicit opt-in.
static int jcDecision(unsigned bits){
 unsigned en=bits&3,q=(bits>>2)&3,n=(bits>>4)&3,w=(bits>>6)&3;
 if((en && en!=2) || (w && w!=2) || (q && q!=2) || (n && n!=2))return -1;
 return (q==2 && n==2)?1:0;
}
static NSString *jcDescribe(unsigned v){
 NSArray *state=@[@"缺",@"关",@"开",@"异常"];
 NSArray *mode=@[@"默认立即",@"非立即",@"立即",@"异常"];
 return [NSString stringWithFormat:@"总%@ 静默%@ 接力%@ %@",(v&3)?state[v&3]:@"默认开",state[(v>>2)&3],state[(v>>4)&3],mode[(v>>6)&3]];
}
static BOOL relayEnabled(void){
 if(receiverJC==2)return notesAuthValidJC() && jcDecision(jcSample())>=0 && (jcBoolState(CFSTR("JCWarmOnce"))&1)==0;
 if(!enabled() || !flag(CFSTR("JCQuiet"),NO))return NO;
 id mode=CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("JCWait"),domain));
 if(mode && ![[mode description] isEqualToString:@"0"])return NO;
 return receiverJC?optJC(receiverJC):(optJC(1)||optJC(2));
}
static NSString *relayConfigJC(BOOL gate){
 return [NSString stringWithFormat:@"桌面%@：%@",gate?@"通过":@"未通过",jcDescribe(jcSample())];
}
// Diagnostic only. A cumulative status tolerates coalesced Darwin notifications.
// The word is never used for authorization, input or relay decisions.
static const char *rxName="com.local.jianchang.rx130";
static NSString *rxDesktop;
static unsigned rxLoadBits,rxActiveBits;
static int rxWatch=-1,rxClient=-1;
static unsigned rxEpoch,rxReports;
static double rxActive;
static int rxRead,rxCount;
// Each report carries both snapshots so notification coalescing is harmless.
static uint64_t rxEncode(unsigned epoch,unsigned code,unsigned mark,unsigned count,unsigned load,unsigned active,unsigned did,unsigned elapsed){
 return ((uint64_t)epoch<<40)|((uint64_t)load<<32)|((uint64_t)active<<24)|
        ((uint64_t)did<<23)|((elapsed>2047?2047:elapsed)<<12)|((count>7?7:count)<<9)|(mark<<6)|code;
}
static void rxSave(NSString *v){
 CFPreferencesSetAppValue(CFSTR("JCNotesTrace120"),(__bridge CFStringRef)v,domain);
 CFPreferencesAppSynchronize(domain);
}
// Diagnostic only. Scope slots to this desktop report; no keyboard data.
static int classSlots132[8],classCount132;
static NSString *slotName132(unsigned index){
 return [NSString stringWithFormat:@"com.local.jianchang.window132.%u.%u",rxEpoch,index];
}
static void openClass132(void){
 for(unsigned i=0;i<8;i++){
  int t=-1;
  if(notify_register_check(slotName132(i).UTF8String,&t)!=NOTIFY_STATUS_OK)break;
  classSlots132[classCount132++]=t;notify_set_state(t,0);
 }
}
static void sendClass132(NSString *name){
 if(receiverJC!=2 || rxClient<0 || !name.length)return;
 NSData *data=[name dataUsingEncoding:NSUTF8StringEncoding];
 NSUInteger n=MIN((NSUInteger)63,data.length);
 uint8_t bytes[64]={0};bytes[0]=(uint8_t)n;
 [data getBytes:bytes length:n];
 if(data.length>63){bytes[61]='.';bytes[62]='.';bytes[63]='.';}
 for(int i=(int)n/8;i>=0;i--){
  int t=-1;uint64_t word=0;memcpy(&word,bytes+i*8,8);
  if(notify_register_check(slotName132((unsigned)i).UTF8String,&t)!=NOTIFY_STATUS_OK)return;
  BOOL ok=notify_set_state(t,word)==NOTIFY_STATUS_OK;notify_cancel(t);if(!ok)return;
 }
}
static NSString *readClass132(void){
 uint8_t bytes[64]={0};
 for(int i=0;i<classCount132;i++){
  uint64_t word=0;if(notify_get_state(classSlots132[i],&word)!=NOTIFY_STATUS_OK)return nil;
  memcpy(bytes+i*8,&word,8);
  if(!bytes[0] || bytes[0]>63)return nil;
  if(i==bytes[0]/8){
   for(unsigned j=1;j<=bytes[0];j++)if(bytes[j]<32 || bytes[j]==127)return nil;
   return [[NSString alloc] initWithBytes:bytes+1 length:bytes[0] encoding:NSUTF8StringEncoding];
  }
 }
 return nil;
}
// A single diagnostic snapshot, written only after yielding/cleanup.
// Ephemeral, detached field. All access stays on the main queue.
static UITextField *candidate134;
static uint64_t tag134;
static unsigned state134;
static bool sameOffer134(uint64_t tag,uint64_t accepted){
 return tag!=0 && tag==accepted;
}
static void prepare134(void){
 if(receiverJC!=2 || state134 || acceptedNotesJC || rxActive || ![NSThread isMainThread])return;
 UIApplication *app=UIApplication.sharedApplication;
 if(app.applicationState!=UIApplicationStateInactive || !app.protectedDataAvailable || UIAccessibilityIsVoiceOverRunning())return;
 @try{
  uint64_t tag=notesReadJC(notesOfferNameJC);
  if(!tag || !notesTimeJC(notesReadJC(notesAuthNameJC),notesMSJC(),tag) || !relayEnabled())return;
  state134=1;
  UITextField *f=[[UITextField alloc] initWithFrame:CGRectMake(-4,-4,1,1)];
  f.textAlignment=NSTextAlignmentCenter;f.tintColor=UIColor.clearColor;
  f.autocorrectionType=UITextAutocorrectionTypeNo;f.autocapitalizationType=UITextAutocapitalizationTypeNone;
  f.keyboardType=UIKeyboardTypeDefault;f.borderStyle=UITextBorderStyleNone;
  f.backgroundColor=UIColor.clearColor;f.textColor=UIColor.clearColor;
  f.isAccessibilityElement=NO;f.accessibilityElementsHidden=YES;
  if(!f || f.superview || f.window || app.applicationState!=UIApplicationStateInactive || !notesAuthValidJC())return;
  tag134=tag;candidate134=f;
  afterJC(2.5,^{if(tag134==tag){candidate134=nil;tag134=0;}});
 }@catch(NSException *e){candidate134=nil;tag134=0;}
}
static UITextField *take134(void){
 UITextField *f=candidate134;candidate134=nil;
 uint64_t tag=tag134;tag134=0;
 if(!f || !sameOffer134(tag,acceptedNotesJC) || f.superview || f.window || f.isFirstResponder)return nil;
 state134=2;return f;
}
static int timelineToken133=-1;
static const char *timelineName133="com.local.jianchang.timing134";
static uint64_t tick133(double origin,double t){
 if(origin<=0 || t<origin)return 0;
 double ms=(t-origin)*1000.0;
 return ms>=4094?4095:1+(uint64_t)(ms+0.5);
}
static uint64_t pack133(unsigned epoch,double origin,double request,double focus,double show){
 return ((uint64_t)epoch<<40)|tick133(origin,request)|(tick133(origin,focus)<<12)|(tick133(origin,show)<<24);
}
static void sendTiming133(double request,double focus,double show){
 if(rxClient<0 || !rxActive)return;
 int t=-1;if(notify_register_check(timelineName133,&t)!=NOTIFY_STATUS_OK)return;
 notify_set_state(t,pack133(rxEpoch,rxActive,request,focus,show)|((uint64_t)(state134&3)<<36));notify_cancel(t);
}
static NSString *ms133(uint64_t value){
 unsigned n=(unsigned)(value&4095);
 if(!n)return @"未记录";
 return n==4095?@"≥4094 ms":[NSString stringWithFormat:@"%u ms",n-1];
}
static NSString *times133(void){
 uint64_t v=0;
 if(timelineToken133<0 || notify_get_state(timelineToken133,&v)!=NOTIFY_STATUS_OK || (v>>40)!=rxEpoch)return @"时间线未回传";
 unsigned prep=(unsigned)((v>>36)&3);
 NSString *mode=prep==2?@"复用预备框":prep==1?@"预备框未用":@"未提前准备";
 return [NSString stringWithFormat:@"%@ · 激活后请求 %@\n获焦 %@ · 显示通知 %@",mode,ms133(v),ms133(v>>12),ms133(v>>24)];
}
// Notes-only, one shot. Events are ordered; times are relative to finish entry.
static int slots135[4]={-1,-1,-1,-1};
static NSString *channel135(unsigned i){return [NSString stringWithFormat:@"com.local.jianchang.handoff135.%u.%u",rxEpoch,i];}
static void close135(void){
 for(unsigned i=0;i<4;i++){int &t=slots135[i];if(t>=0)notify_cancel(t);t=-1;}
}
static void open135(void){
 for(unsigned i=0;i<4;i++){
  int t=-1;if(notify_register_check(channel135(i).UTF8String,&t)!=NOTIFY_STATUS_OK){close135();return;}
  slots135[i]=t;notify_set_state(t,0);
 }
}
static bool post135(unsigned i,uint64_t bits){
 int t=-1;if(notify_register_check(channel135(i).UTF8String,&t)!=NOTIFY_STATUS_OK)return false;
 bool ok=notify_set_state(t,((uint64_t)rxEpoch<<40)|bits)==NOTIFY_STATUS_OK;notify_cancel(t);return ok;
}
static unsigned event135(unsigned kind,double dt){
 return kind>=1 && kind<=7 && dt>=0 && dt<=0.9 ? (kind<<10)|(unsigned)(dt*1000+0.5) : 0;
}
static NSString *read135(void){
 uint64_t v[4]={0};
 for(unsigned i=0;i<4;i++){
  if(slots135[i]<0 || notify_get_state(slots135[i],&v[i])!=NOTIFY_STATUS_OK || (v[i]>>40)!=rxEpoch)return @"交接记录未回传";
 }
 NSArray *why=@[@"其他",@"触摸",@"其他框编辑",@"焦点变化",@"窗口或前台变化",@"键盘将收",@"到达时限",@"显示后退出"];
 NSArray *labels=@[@"",@"请求让焦",@"结束预热编辑",@"其他框编辑",@"将收",@"已收",@"将显",@"已显"];
 unsigned count=(v[0]>>4)&15;
 if(count>9)return @"交接记录无效";
 NSMutableArray *lines=[NSMutableArray array];
 for(unsigned j=0;j<count;j++){
  unsigned e=(v[1+j/3]>>(13*(j%3)))&8191;
  if(!(e>>10) || (e&1023)>900)return @"交接记录无效";
  [lines addObject:[NSString stringWithFormat:@"%@ +%u",labels[e>>10],e&1023]];
 }
 unsigned elapsed137=(unsigned)((v[0]>>24)&255);
 unsigned span136=(unsigned)((v[0]>>12)&4095);
 NSString *coverText136=span136?[NSString stringWithFormat:@" · 遮挡 %@",ms133(span136)]:@"";
 unsigned gate=(unsigned)((v[0]>>32)&255),reason=gate&31,kind=gate>>5;
 if(reason){
  NSArray *reasons=@[@"未触发",@"非备忘录",@"尚未请求",@"非静默",@"聚焦未获接受",@"已收显示通知",@"预热框无焦点",@"已在交接",@"主窗口失焦",@"触摸跨窗口",@"预热框窗口变化",@"无触摸视图",@"遮挡已失效",@"应用未激活",@"数据不可用",@"旁白开启",@"弹窗在前",@"场景未激活",@"文本区不可编辑",@"命中普通控件",@"命中导航栏",@"命中工具栏",@"命中标签栏",@"任务已切换",@"请求阶段已变",@"复查已失焦",@"复查已显示",@"判断异常",@"已进入交接"];
  NSArray *hits=@[@"未检查",@"可编辑文本区",@"不可编辑文本区",@"输入框",@"普通控件",@"导航栏",@"工具或标签栏",@"其他视图"];
  NSString *detail=reason<reasons.count?reasons[reason]:@"未知条件";
  coverText136=[coverText136 stringByAppendingFormat:@"\n早触判断：%@",detail];
  if(kind && (reason<18 || reason>22))coverText136=[coverText136 stringByAppendingFormat:@" · %@",hits[kind]];
 }
 if(elapsed137){
  NSString *mode=(v[0]&7)==2 && !(v[0]&8)?@"编辑接管":(v[0]&7)==1?@"回退清理":@"其他退出";
  coverText136=[coverText136 stringByAppendingFormat:@"\n早触 %@ · %u%@ ms",mode,elapsed137-1,elapsed137==255?@"+":@""];
 }
 return [NSString stringWithFormat:@"退出：%@ · %@焦点%@\n退出后事件（ms）%@%@\n%@%@",why[v[0]&7],(v[0]&8)?@"仍有":@"无",coverText136,(v[0]&256)?@" · 提前截止":@"",(v[0]&512)?@" · 截断":@"",count?[lines componentsJoinedByString:@" → "]:@"未观察到事件",(v[0]&1024)?@"（让焦返回否）":@""];
}
@interface JCTrace135 : NSObject {
 @public uint64_t meta; double origin;
 @private __weak UITextField *warm; unsigned used; uint64_t data[3]; BOOL done;
}
-(void)begin:(UITextField *)f;
-(void)mark:(unsigned)kind;
-(void)end:(BOOL)early;
@end
@implementation JCTrace135
-(void)mark:(unsigned)kind{
 if(done)return;
 unsigned e=event135(kind,nowJC()-origin);if(!e)return;
 if(used>=9){meta|=512;return;}
 data[used/3]|=(uint64_t)e<<(13*(used%3));used++;
}
-(void)end:(BOOL)early{
 if(done)return;done=YES;
 [NSNotificationCenter.defaultCenter removeObserver:self];
 for(unsigned i=0;i<3;i++)if(!post135(i+1,data[i]))return;
 post135(0,meta|(used<<4)|(early?256:0));
}
-(void)notice:(NSNotification *)n{
 if(![NSThread isMainThread] || done)return;
 NSString *k=n.name;
 if([k isEqual:UIApplicationWillResignActiveNotification] || [k isEqual:UIApplicationProtectedDataWillBecomeUnavailable] || [k isEqual:UISceneWillDeactivateNotification]){[self end:YES];return;}
 if([k isEqual:UITextFieldTextDidEndEditingNotification]){if(n.object && n.object==warm)[self mark:2];return;}
 if([k isEqual:UITextFieldTextDidBeginEditingNotification] || [k isEqual:UITextViewTextDidBeginEditingNotification]){if(n.object && n.object!=warm)[self mark:3];return;}
 NSNumber *local=n.userInfo[UIKeyboardIsLocalUserInfoKey];if(local && !local.boolValue)return;
 if([k isEqual:UIKeyboardWillHideNotification])[self mark:4];
 else if([k isEqual:UIKeyboardDidHideNotification])[self mark:5];
 else if([k isEqual:UIKeyboardWillShowNotification])[self mark:6];
 else if([k isEqual:UIKeyboardDidShowNotification])[self mark:7];
}
-(void)begin:(UITextField *)f{
 warm=f;
 for(NSString *k in @[UITextFieldTextDidBeginEditingNotification,UITextViewTextDidBeginEditingNotification,UITextFieldTextDidEndEditingNotification,UIKeyboardWillHideNotification,UIKeyboardDidHideNotification,UIKeyboardWillShowNotification,UIKeyboardDidShowNotification,UIApplicationWillResignActiveNotification,UIApplicationProtectedDataWillBecomeUnavailable,UISceneWillDeactivateNotification])
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(notice:) name:k object:nil];
 afterJC(0.9,^{[self end:NO];});
}
@end
static JCTrace135 *observe135(NSString *why,UITextField *f,BOOL focused,double start,unsigned gate){
 if(receiverJC!=2 || rxClient<0 || !rxActive || ![NSThread isMainThread])return nil;
 @try{
  JCTrace135 *a=[JCTrace135 new];
  a->origin=start;
  a->meta=((uint64_t)(gate&255)<<32)|([why isEqual:@"触摸优先"]?1:[why isEqual:@"用户输入优先"]?2:[why isEqual:@"焦点已改变"]?3:[why isEqual:@"已中止：桌面或焦点改变"]?4:[why isEqual:@"键盘提前收起"]?5:[why isEqual:@"接力到达时限"]?6:[why hasPrefix:@"收到键盘显示通知"]?7:0)|(focused?8:0);
  UIApplication *app=UIApplication.sharedApplication;
  if(!app.protectedDataAvailable || app.applicationState!=UIApplicationStateActive || (a->meta&7)==4){[a end:YES];return nil;}
  [a begin:f];return a;
 }@catch(NSException *e){return nil;}
}
static void rxClose(void){close135();if(timelineToken133>=0){notify_cancel(timelineToken133);timelineToken133=-1;}while(classCount132>0)notify_cancel(classSlots132[--classCount132]);if(rxWatch>=0){notify_cancel(rxWatch);rxWatch=-1;}}
static BOOL notesAuthorizedPendingJC;
static void rxStart(void);
static void rxSend(unsigned code);
static void rxEnd(unsigned code);
static void startNotesOfferJC(void);
static int notesAuthWatchJC=-1;
static void watchNotesAuthJC(void){
 if(notesAuthWatchJC>=0)return;
 if(notify_register_dispatch(notesAuthNameJC,&notesAuthWatchJC,dispatch_get_main_queue(),^(int t){
  if(t!=notesAuthWatchJC || !notesAuthValidJC() || acceptedNotesJC)return;
  notesAuthorizedPendingJC=YES;rxStart();rxSend(1);
  if(UIApplication.sharedApplication.applicationState==UIApplicationStateActive)startNotesOfferJC();else prepare134();
 })!=NOTIFY_STATUS_OK)notesAuthWatchJC=-1;
}
static void rxListen(void){
 rxDesktop=relayConfigJC(YES);
 rxEpoch=1+(unsigned)(((uint64_t)(nowJC()*1000))%0xfffffe);
 int t=-1;
 if(notify_register_dispatch(rxName,&t,dispatch_get_main_queue(),^(int token){
  uint64_t word=0;
  if(token!=rxWatch || notify_get_state(token,&word)!=NOTIFY_STATUS_OK || (word>>40)!=rxEpoch)return;
  unsigned code=word&63,mark=(word>>6)&7,count=(word>>9)&7,load=(word>>32)&255,act=(word>>24)&255,did=(word>>23)&1,e=(word>>12)&2047;
  NSArray *why=@[@"接收端尚未回报（不代表设置关闭）",@"等待桌面授权",@"桌面未授权",@"已激活，检查标记",@"超时：未能接手",@"用户触摸，已让出",@"开始编辑或键盘活动",@"窗口失焦或离开前台",@"多个场景或无主窗口",@"未取得活动主窗口",@"主窗口类型或显示条件不合适",@"窗口层级或控制器不合适",@"已有编辑框聚焦",@"等待期间窗口或输入状态变化",@"接力条件不满足",@"标记清除失败",@"清除后设置或前台变化",@"已接手，详见预热结果",@"接收时异常",@"监听注册失败，仍尝试补查",@"等待标记",@"接力开关未读到或关闭",@"已有接力任务",@"前台或解锁条件不符",@"读取后已超时",@"消费标记后超时",@"缺必要开关，等待激活复查",@"激活复查仍缺必要开关，未请求",@"激活时关闭、非立即或值异常",@"已接手，未发起聚焦",@"已请求，未收到显示完成通知",@"已请求，收到显示完成通知",@"接手后用户操作或焦点变化，已让出",@"系统拒绝聚焦"];
  NSArray *reads=@[@"尚未读取",@"未读到",@"类型不符",@"过期或时间无效",@"有效"];
  if(!code || code>=why.count || mark>=reads.count || rxReports>=10)return;
  rxReports++;
  NSString *tm=did?[NSString stringWithFormat:@"激活后 %u%@ ms 回报",e,e==2047?@"+":@""]:@"未记录激活";
  NSString *line=[NSString stringWithFormat:@"备忘录：%@\n%@\n加载：%@\n激活：%@\n%@\n标记：%@（读取 %u 次%@）",why[code],rxDesktop,jcDescribe(load),did?jcDescribe(act):@"未采样",tm,reads[mark],count,count==7?@"或更多":@""];
  if(code>=29 && code<=33)line=[NSString stringWithFormat:@"备忘录：%@\n%@\n%@ · 标记%@（%u 次）",why[code],times133(),tm,reads[mark],count];
  unsigned revision=rxReports;
  BOOL handoff135=code>=29 && code<=33;
  afterJC(handoff135?1.30:0.42,^{
   if(rxWatch!=token || revision!=rxReports)return;
   NSString *cls=readClass132();
   NSString *text=handoff135?[line stringByAppendingFormat:@"\n%@",read135()]:line;
   rxSave(cls?[text stringByAppendingFormat:@"\n激活窗口：%@",cls]:text);
  });
 })!=NOTIFY_STATUS_OK){rxSave(@"备忘录：诊断监听注册失败");return;}
 rxWatch=t;openClass132();open135();
 int clockToken=-1;if(notify_register_check(timelineName133,&clockToken)==NOTIFY_STATUS_OK){timelineToken133=clockToken;notify_set_state(clockToken,0);}
 if(notify_set_state(t,(uint64_t)rxEpoch<<40)!=NOTIFY_STATUS_OK){rxClose();rxSave(@"备忘录：诊断通道初始化失败");return;}
 rxSave(@"备忘录：未收到加载回报（无法判断是否加载）");
 afterJC(305,^{rxClose();});
}
static void rxSend(unsigned code){
 if(receiverJC!=2 || rxClient<0)return;
 double dt=rxActive?nowJC()-rxActive:0;
 uint64_t word=rxEncode(rxEpoch,code,rxRead,rxCount,rxLoadBits,rxActiveBits,rxActive?1:0,(unsigned)MIN(2047.0,MAX(0.0,dt*1000)));
 if(notify_set_state(rxClient,word)==NOTIFY_STATUS_OK)notify_post(rxName);
}
static void rxEnd(unsigned code){
 if(rxClient<0)return;
 rxSend(code);notify_cancel(rxClient);rxClient=-1;
}
static void rxStart(void){
 if(receiverJC!=2 || rxClient>=0)return;
 int t=-1;uint64_t word=0;
 if(notify_register_check(rxName,&t)!=NOTIFY_STATUS_OK)return;
 if(notify_get_state(t,&word)!=NOTIFY_STATUS_OK || !(word>>40) || (word&63)){notify_cancel(t);return;}
 rxClient=t;rxEpoch=(unsigned)(word>>40);
 afterJC(305,^{if(rxClient>=0){notify_cancel(rxClient);rxClient=-1;}});
}
static bool freshJC(double issued,double now){return issued>0 && now>=issued && now-issued<4.0;}
static BOOL stampJC(int t,double value){
 if(t!=1 && t!=2)return NO;
 CFPreferencesSetAppValue(keyJC(t),value>0?(__bridge CFNumberRef)@(value):NULL,domain);
 return CFPreferencesAppSynchronize(domain);
}
static double jcPickupMS;
static int frontJC(void){
 @try{
  id a=[UIApplication.sharedApplication _accessibilityFrontMostApplication];
  return [a respondsToSelector:@selector(bundleIdentifier)]?targetJC([a bundleIdentifier]):0;
 }@catch(NSException *e){return 0;}
}
static JCScreen screenJC(void);
static NSString *offerJC(int t){
 @try{
  if(!relayEnabled() || !optJC(t))return @"接力设置已改变";
  if(screenJC()!=JCBusy || frontJC()!=t)return @"前台已切换";
  if(t==2)return (warmEnabled() && issueNotesJC())?nil:@"未开启单次预热或短时标记写入失败";
  if(!stampJC(t,nowJC())){stampJC(t,0);return @"接力标记写入失败";}
  notify_post(readyJC(t));
  return nil;
 }@catch(NSException *e){return @"交接异常";}
}
static JCScreen screenJC(void){
 @try{
  if(receiverJC){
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
// Notes only: never select a different window to work around a failed guard.
static bool jcClassPolicy132(int target,bool exact,bool kind,bool content,bool auxiliary){
 if(target!=2)return exact;
 return kind && content && !auxiliary;
}
static BOOL jcRelayWindow132(UIWindow *w){
 BOOL exact=[w isMemberOfClass:UIWindow.class];
 if(receiverJC!=2)return exact;
 if(![w isKindOfClass:UIWindow.class])return NO;
 UIWindowScene *scene=w.windowScene;
 if(!scene || scene.activationState!=UISceneActivationStateForegroundActive || scene.screen!=UIScreen.mainScreen || scene.keyWindow!=w || !w.isKeyWindow)return NO;
 if(w.hidden || w.alpha<0.9 || !w.userInteractionEnabled || w.windowLevel!=UIWindowLevelNormal)return NO;
 UIViewController *root=w.rootViewController;
 if(!root || root.presentedViewController || root.viewIfLoaded.window!=w)return NO;
 CGRect area=[w convertRect:w.bounds toCoordinateSpace:scene.coordinateSpace];
 CGRect bounds=scene.coordinateSpace.bounds;
 BOOL content=!CGRectIsEmpty(bounds) && CGRectContainsRect(CGRectInset(area,-1,-1),bounds);
 BOOL aux=NO;
 for(Class c=object_getClass(w);c && c!=UIWindow.class;c=class_getSuperclass(c)){
  NSString *name=NSStringFromClass(c).lowercaseString;
  if([name containsString:@"panel"] || [name containsString:@"overlay"] || [name containsString:@"keyboard"] || [name containsString:@"texteffects"] || [name containsString:@"alert"] || [name containsString:@"floating"] || [name containsString:@"remote"]){aux=YES;break;}
  const char *file=class_getImageName(c);
  NSString *path=file?[NSString stringWithUTF8String:file]:nil;
  NSString *appDir=[NSBundle.mainBundle.bundlePath stringByAppendingString:@"/"];
  if(![path hasPrefix:appDir] && ![path hasPrefix:@"/System/Library/"]){aux=YES;break;}
 }
 return jcClassPolicy132(receiverJC,exact,YES,content,aux);
}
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
static bool jcTouchCover136(int receiver,bool touch,bool yielding,bool silent,bool requested,bool focused,bool visibleSignal){
 return receiver==2 && touch && yielding && silent && requested && focused && visibleSignal;
}
@interface JCQuietSurface : NSObject {
 __weak JCTrace135 *report136;
 double began136;
 __weak UIWindow *target;
 BOOL released;
}
-(BOOL)prepare;
-(BOOL)intact;
-(void)watchTouch136:(JCTrace135 *)trace;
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
 if(began136>0){
  JCTrace135 *r=report136;
  if(r)r->meta|=(unsigned)tick133(began136,nowJC())<<12;
 }
 [target.layer removeAnimationForKey:JCQuietKey];target=nil;
}
-(void)endNotice:(NSNotification *)n{[self close];}
// The existing opacity animation only; never delay resign or create another window.
-(void)watchTouch136:(JCTrace135 *)trace{
 if(released)return;
 began136=nowJC();report136=trace;
 NSNotificationCenter *nc=NSNotificationCenter.defaultCenter;
 for(NSString *name in @[UIKeyboardDidHideNotification,UIKeyboardWillShowNotification,UITextFieldTextDidBeginEditingNotification,UITextViewTextDidBeginEditingNotification,UIApplicationProtectedDataWillBecomeUnavailable,UIApplicationWillResignActiveNotification,UISceneWillDeactivateNotification,UIWindowDidResignKeyNotification])
  [nc addObserver:self selector:@selector(endNotice:) name:name object:nil];
 afterJC(0.22,^{[self close];});
}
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
static int jcObservedStage(int focus,double will,double frame,double did){
 if(did>0)return 5;
 if(will>0)return 4;
 if(frame>0)return 3;
 if(focus>0)return 2;
 return focus<0?1:0;
}
static NSString *jcOffset(double start,double point){
 return point>=start && start>0?[NSString stringWithFormat:@"%.0f ms",(point-start)*1000.0]:@"未记录";
}
static bool jcEarly137(int target,bool requested,bool silent,bool accepted,bool shown,bool focused,bool pending){
 return target==2 && requested && silent && accepted && !shown && focused && !pending;
}
@interface JCOnce : NSObject<UITextFieldDelegate,UIGestureRecognizerDelegate>{
 double touch137; unsigned gate138;
 UITapGestureRecognizer *yieldTap; BOOL yieldNow;
 NSString *handoffDetail; NSString *pendingApp;
 NSString *waitTrace,*lastWaitState;
 int focusReply; double focusTime,willTime,frameTime,confirmed133;
 JCPhase phase; int lockToken; double firstHome,firstWindow,start,shown,changed,delay,checking;
 NSString *handoffFailure;
 double notesRetryUntil;
 BOOL notesOfferAttempted;
 BOOL earlyOpt,earlyTried,handoffSent; NSString *earlyReport;
 JCWindowNote *notes; NSUInteger ticket; BOOL quiet; JCQuietSurface *surface;
 NSUInteger changes; UITextField *field; __weak UIWindow *host;
}
-(void)startWatching;
-(void)relay;
-(void)tick;
-(void)schedule:(double)seconds;
-(void)finish:(NSString *)result;
-(void)tryNotesHandoff;
@end
static bool jcDesktopTail(bool inApp,bool yielding,bool quiet,bool requested,bool owned,bool evidence,bool unlocked){
 return !inApp && !yielding && quiet && requested && owned && evidence && unlocked;
}
static JCOnce *session;
@implementation JCOnce
-(void)tryNotesHandoff{
 if(receiverJC || (phase!=JCWaiting && phase!=JCDelay))return;
 if(screenJC()!=JCBusy || frontJC()!=2)return;
 pendingApp=appJC(2);
 if(!warmEnabled() || !relayEnabled() || !optJC(2)){revokeNotesJC();handoffFailure=@"备忘录接力门控未通过";return;}
 if(notesOfferAttempted)return;
 handoffFailure=offerJC(2);
 handoffSent=handoffFailure==nil;
 if(!handoffSent)revokeNotesJC();
 notesOfferAttempted=handoffSent;
}
-(void)retryNotesHandoff{
 if(receiverJC || (phase!=JCWaiting && phase!=JCDelay) || handoffSent)return;
 if(screenJC()!=JCBusy || frontJC()!=2)return;
 [self tryNotesHandoff];
 if(handoffSent)return;
 if(nowJC()<notesRetryUntil){[self schedule:0.10];return;}
 [self finish:@"备忘录接力窗口结束，未确认接收端" ];
}
-(void)finish:(NSString *)result{
 if(phase==JCClosed)return;
 if(!receiverJC && (phase==JCWaiting || phase==JCDelay) && !pendingApp && frontJC()==2) [self tryNotesHandoff];
 double stopTime=nowJC();
 phase=JCClosed;
 if(rxWatch>=0)afterJC(5,^{rxClose();});
 if(yieldTap){UITapGestureRecognizer *tap=yieldTap;tap.delegate=nil;yieldTap=nil;afterJC(0,^{[tap.view removeGestureRecognizer:tap];});}
 if(lockToken>=0){notify_cancel(lockToken);lockToken=-1;}
 [NSNotificationCenter.defaultCenter removeObserver:self];
 UITextField *owned=field;field=nil;
 JCQuietSurface *guard=surface;surface=nil;
 BOOL focused=owned.isFirstResponder;
 JCTrace135 *diag135=receiverJC==2?observe135(result,owned,focused,stopTime,gate138):nil;
 if(touch137 && diag135){
  unsigned elapsed137=(unsigned)MIN(255ULL,tick133(touch137,stopTime));
  diag135->meta|=elapsed137<<24;
 }
 BOOL tail=!yieldNow && guard && focused && host.isKeyWindow && screenJC()==JCHome;
 // Cover only this process's existing warmup surface. Never create another one here.
 BOOL desktopExit=NO;
 if(!receiverJC && guard && owned && start>0 && !yieldNow){
  JCScreen state=screenJC();
  BOOL safe=UIApplication.sharedApplication.protectedDataAvailable && (state==JCHome || state==JCBusy || state==JCCover);
  desktopExit=jcDesktopTail(receiverJC,yieldNow,quiet,start>0,owned!=nil,focused || shown>0 || changes>0,safe);
 }
 BOOL cover136=NO;
 if(receiverJC==2 && guard && jcTouchCover136(receiverJC,[result isEqual:@"触摸优先"],yieldNow,quiet,start>0,focused,shown>0)){
  @try{
   UIApplication *app=UIApplication.sharedApplication;
   if(host.isKeyWindow && owned.window==host && app.applicationState==UIApplicationStateActive && app.protectedDataAvailable && [guard intact]){
    [guard watchTouch136:diag135];cover136=YES;
   }
  }@catch(NSException *e){[guard close];}
 }
 if(!cover136){if(desktopExit || tail)[guard watchDismissal:desktopExit];else [guard close];}
 if(owned.isFirstResponder){
  [diag135 mark:1];
  BOOL released135=[owned resignFirstResponder];
  if(cover136 && !released135)[guard close];
  if(diag135 && !released135)diag135->meta|=1024;
 }
 [owned removeFromSuperview];owned.delegate=nil;host=nil;
 NSString *header=nil;
 if(start>0){
  NSString *route=receiverJC?[NSString stringWithFormat:@"桌面未请求 · %@已接手",appJC(receiverJC)]:@"桌面发起请求 · 未接力";
  NSString *stage=nil;
  switch(jcObservedStage(focusReply,willTime,frameTime,shown)){
   case 5:stage=@"收到显示完成通知";break;
   case 4:stage=@"收到即将显示通知，未见完成";break;
   case 3:stage=@"仅收到键盘位置或尺寸变化";break;
   case 2:stage=@"已聚焦，未见有效键盘通知";break;
   case 1:stage=@"系统拒绝聚焦";break;
   default:stage=@"退出时未记录聚焦结果";break;
  }
  NSString *reply=focusReply>0?@"接受":focusReply<0?@"拒绝":@"未返回或异常";
  header=[NSString stringWithFormat:@"%@\n%@\n请求后 %.0f ms 结束\n输入法就绪状态未知",route,stage,(stopTime-start)*1000.0];
  result=[NSString stringWithFormat:@"请求时间线（从请求起算）\n聚焦：%@ · %@\n即将显示：%@\n首次位置或尺寸变化：%@\n显示完成：%@\n结束：%@\n%@",reply,jcOffset(start,focusTime),jcOffset(start,willTime),jcOffset(start,frameTime),jcOffset(start,shown),jcOffset(start,stopTime),result];
 }
 if(pendingApp){
  header=handoffSent?[NSString stringWithFormat:@"桌面未请求\n已向%@发送接力通知，等待接收端接手",pendingApp]:[NSString stringWithFormat:@"桌面未请求\n%@接力未发出：%@",pendingApp,handoffFailure?:@"等待阶段结束"];
 }else if(receiverJC){
  header=[NSString stringWithFormat:@"桌面未请求 · %@已接手\n未请求：%@",appJC(receiverJC),result];
 }else{
  header=[NSString stringWithFormat:@"桌面未请求 · 未交接\n%@",result];
 }
 if(receiverJC){
  if(receiverJC==2){
   sendTiming133(start,confirmed133,shown);
   rxEnd(shown>0?31:yieldNow?32:!start?29:focusReply<0?33:30);
  }
  session=nil;
  statusLine([NSString stringWithFormat:@"%@\n—— 详情 ——\n%@接力 · 激活后 %.0f ms 接手\n%@\n%@，接手后 %.0f ms 退出",header,appJC(receiverJC),jcPickupMS,result,start?@"已尝试聚焦":@"未请求",(stopTime-firstHome)*1000]);return;
 }
 if(firstWindow>0)result=[result stringByAppendingFormat:@"\n检测到桌面至首次找到可用窗口：%.0f ms",(firstWindow-firstHome)*1000.0];
 if(start>0){
  result=[result stringByAppendingFormat:@"\n检测到桌面至请求：%.0f ms",(start-firstHome)*1000.0];
 }else if(firstHome>0){
  result=[result stringByAppendingFormat:@"\n检测到桌面后 %.0f ms 退出，未发起请求",(stopTime-firstHome)*1000.0];
 }
 if(waitTrace.length)result=[result stringByAppendingFormat:@"\n桌面等待轨迹：%@",waitTrace];
 if(earlyOpt)result=[NSString stringWithFormat:@"前置初始化：%@\n桌面：%@",earlyReport?:@"未触发",result];
 if(notes)result=[result stringByAppendingString:[notes report]];
 handoffDetail=quiet?[@"静默 · " stringByAppendingString:result]:result;
 statusLine([NSString stringWithFormat:@"%@\n—— 详情 ——\n%@",header,handoffDetail]);session=nil;
}
-(void)editorStarted:(NSNotification *)n{
 if(receiverJC==2 && start>0 && field && n.object==field && !confirmed133 && field.isFirstResponder)confirmed133=nowJC();
 if(receiverJC && n.object!=field){yieldNow=YES;[self finish:@"用户输入优先"];return;}
 if(phase==JCRequested && n.object!=field){yieldNow=YES;[self finish:@"已退出：其他输入框接管"];}
}
-(void)interrupted:(NSNotification *)n{
 if(phase==JCDelay && [n.name isEqual:UIWindowDidResignKeyNotification])[notes focusEvent:n];
 if(phase==JCWaiting || phase==JCClosed)return;
 if([n.name isEqual:UIWindowDidResignKeyNotification] && n.object!=host)return;
 if(receiverJC || [n.name isEqual:UIApplicationProtectedDataWillBecomeUnavailable])yieldNow=YES;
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
 if(!willTime && [n.name isEqual:UIKeyboardWillShowNotification])willTime=changed;
 if(!frameTime && ([n.name isEqual:UIKeyboardWillChangeFrameNotification] || [n.name isEqual:UIKeyboardDidChangeFrameNotification]))frameTime=changed;
 if([n.name isEqual:UIKeyboardDidShowNotification] && !shown)shown=changed;
}
-(BOOL)textField:(UITextField *)tf shouldChangeCharactersInRange:(NSRange)range replacementString:(NSString *)value{
 return NO;
}
// Allow UIKit to transfer focus normally. Never ask the editor to become first responder.
-(BOOL)reject138:(unsigned)reason hit:(unsigned)kind{
 if(!gate138)gate138=(kind<<5)|reason;
 return NO;
}
-(BOOL)tryEarly137:(UITouch *)touch{
 unsigned kind=0;
 @try{
  BOOL requested=phase==JCRequested && start>0,focused=field.isFirstResponder;
  if(!jcEarly137(receiverJC,requested,quiet,focusReply>0,shown>0,focused,touch137>0))return [self reject138:(receiverJC!=2?1:!requested?2:!quiet?3:focusReply<=0?4:shown>0?5:!focused?6:7) hit:0];
  UIApplication *app=UIApplication.sharedApplication;
  if(!host.isKeyWindow)return [self reject138:8 hit:0];
  if(touch.window!=host)return [self reject138:9 hit:0];
  if(field.window!=host)return [self reject138:10 hit:0];
  if(!touch.view)return [self reject138:11 hit:0];
  if(![surface intact])return [self reject138:12 hit:0];
  if(app.applicationState!=UIApplicationStateActive)return [self reject138:13 hit:0];
  if(!app.protectedDataAvailable)return [self reject138:14 hit:0];
  if(UIAccessibilityIsVoiceOverRunning())return [self reject138:15 hit:0];
  if(host.rootViewController.presentedViewController)return [self reject138:16 hit:0];
  if(host.windowScene.activationState!=UISceneActivationStateForegroundActive)return [self reject138:17 hit:0];
  kind=7;
  for(UIView *v=touch.view;v && v!=host;v=v.superview){
   if([v isKindOfClass:UITextView.class]){if(![(UITextView *)v isEditable])return [self reject138:18 hit:2];kind=1;break;}
   if([v isKindOfClass:UITextField.class]){kind=3;break;}
   if([v isKindOfClass:UIControl.class])return [self reject138:19 hit:4];
   if([v isKindOfClass:UINavigationBar.class])return [self reject138:20 hit:5];
   if([v isKindOfClass:UIToolbar.class])return [self reject138:21 hit:6];
   if([v isKindOfClass:UITabBar.class])return [self reject138:22 hit:6];
  }
  if(session!=self)return [self reject138:23 hit:kind];
  if(phase!=JCRequested)return [self reject138:24 hit:kind];
  if(!field.isFirstResponder)return [self reject138:25 hit:kind];
  if(shown>0)return [self reject138:26 hit:kind];
  touch137=nowJC();
  afterJC(0.18,^{
   if(session!=self || self->phase!=JCRequested || !self->touch137)return;
   [self finish:self->field.isFirstResponder?@"触摸优先":@"焦点已改变"];
  });
  if(!gate138)gate138=(kind<<5)|28;
  return YES;
 }@catch(NSException *e){return [self reject138:27 hit:kind];}
}
-(void)textFieldDidEndEditing:(UITextField *)tf{
 if(receiverJC!=2 || !touch137 || phase!=JCRequested || tf!=field)return;
 // Let didBeginEditing run before removing the old field from its view hierarchy.
 dispatch_async(dispatch_get_main_queue(),^{
  if(session==self && self->phase==JCRequested && self->field==tf && !tf.isFirstResponder)[self finish:@"焦点已改变"];
 });
}
-(BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch{
 if(g==yieldTap){
  yieldNow=YES;
  if(receiverJC==2 && [self tryEarly137:touch])return NO;
  [self finish:@"触摸优先"];
 }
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
   if(w || !ws.keyWindow){[self finish:@"多个前台场景或主窗口不可用"];return;}
   w=ws.keyWindow;
   for(UIWindow *v in ws.windows)if(!v.hidden && hasEditor(v)){[self finish:@"已有输入"];return;}
  }
  Class k=NSClassFromString(@"UIKeyboard");
  if(!w.isKeyWindow || w.hidden || w.alpha<0.9 || !w.userInteractionEnabled || w.windowLevel!=UIWindowLevelNormal || !w.rootViewController || w.rootViewController.presentedViewController || !jcRelayWindow132(w) || !k || !jcMatches(k,@selector(hasInputOrAssistantViewsOnScreen),'B') || [k hasInputOrAssistantViewsOnScreen]){[self finish:@"主窗口不合适或键盘已在使用"];return;}
  host=w;
  NSNotificationCenter *nc=NSNotificationCenter.defaultCenter;
  for(NSString *n in @[UITextFieldTextDidBeginEditingNotification,UITextViewTextDidBeginEditingNotification])[nc addObserver:self selector:@selector(editorStarted:) name:n object:nil];
  for(NSString *n in @[UIKeyboardWillShowNotification,UIKeyboardDidShowNotification,UIKeyboardWillChangeFrameNotification,UIKeyboardDidChangeFrameNotification,UIKeyboardWillHideNotification])[nc addObserver:self selector:@selector(keyboard:) name:n object:nil];
  for(NSString *n in @[UIApplicationWillResignActiveNotification,UIApplicationProtectedDataWillBecomeUnavailable,UIWindowDidResignKeyNotification,UISceneWillDeactivateNotification])[nc addObserver:self selector:@selector(interrupted:) name:n object:nil];
  yieldTap=[UITapGestureRecognizer new];yieldTap.delaysTouchesBegan=NO;yieldTap.delegate=self;yieldTap.cancelsTouchesInView=NO;yieldTap.delaysTouchesEnded=NO;[w addGestureRecognizer:yieldTap];
  dispatch_block_t attempt=^{
   @try{
    if(self->phase!=JCDelay)return;
    if(nowJC()-self->firstHome>0.32 || !relayEnabled() || w.windowScene.keyWindow!=w || w.rootViewController.presentedViewController || [k hasInputOrAssistantViewsOnScreen]){[self finish:@"状态变化，放弃"];return;}
    if(self->phase!=JCDelay)return;
    [self request:w];
    if(self->phase==JCRequested)[self schedule:0.04];
   }@catch(NSException *e){[self finish:@"请求异常，已退出"];}
  };
  if(receiverJC==2)dispatch_async(dispatch_get_main_queue(),attempt);
  else afterJC(0.08,attempt);
 }@catch(NSException *e){[self finish:@"场景不可用"];}
}
-(void)request:(UIWindow *)w{
 if(phase!=JCDelay)return;
 if(phase!=JCDelay || (receiverJC==2?!relayEnabled():!warmEnabled())){[self finish:@"开关关闭或非桌面预热阶段"];return;}
 if(hasEditor(w) || screenJC()!=JCHome || !w.isKeyWindow){[self finish:@"已跳过：已有输入或不在桌面"];return;}
 if(quiet){
  if(UIAccessibilityIsVoiceOverRunning()){[self finish:@"旁白正在使用，未请求键盘"];return;}
  surface=[JCQuietSurface new];
  if(![surface prepare]){[self finish:@"未取得键盘专用窗口，已跳过"];return;}
  if(phase!=JCDelay || !w.isKeyWindow || screenJC()!=JCHome || hasEditor(w) || ![surface intact]){[self finish:@"桌面或键盘窗口变化，已跳过"];return;}
 }
 host=w;phase=JCRequested;
 if(receiverJC==2 && quiet)field=take134();
 if(field){field.delegate=self;}
 else{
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
 }
 [w addSubview:field];
 if(phase!=JCRequested)return;
 if(!w.isKeyWindow || screenJC()!=JCHome || (receiverJC && (hasEditor(w) || w.rootViewController.presentedViewController))){[self finish:@"请求前窗口已切换"];return;}
 if(phase!=JCRequested || !field)return;
 if(receiverJC==2 && (!relayEnabled() || !jcRelayWindow132(w))){[self finish:@"请求前接力或窗口已失效"];return;}
 start=nowJC();
 BOOL accepted=[field becomeFirstResponder];
 focusTime=nowJC();focusReply=accepted?1:-1;
 if(receiverJC==2 && accepted && !confirmed133 && field.isFirstResponder)confirmed133=focusTime;
 if(!accepted){[self finish:@"系统未允许临时输入框聚焦"];return;}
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
  if(!receiverJC && phase==JCWaiting){
   int target=frontJC();NSString *front=target?appJC(target):@"无支持目标";
   NSString *window=NSStringFromClass(UIApplication.sharedApplication.keyWindow.class)?:@"无主窗口";
   NSString *state=[NSString stringWithFormat:@"%@/%@/%@",s==JCCover?@"CoverSheet":s==JCHome?@"桌面":s==JCBusy?@"前台App":s==JCLocked?@"锁定":@"未知",front,window];
   if(![state isEqualToString:lastWaitState]){
    lastWaitState=state;
    NSString *entry=[NSString stringWithFormat:@"%.0fms %@",(t-checking)*1000,state];
    waitTrace=waitTrace.length?[waitTrace stringByAppendingFormat:@"；%@",entry]:entry;
   }
  }
  if(!receiverJC && phase==JCDelay && delay==0 && quiet && !start && s==JCBusy){
   int target=frontJC();NSString *front=target?appJC(target):@"无支持目标";
   NSString *window=NSStringFromClass(UIApplication.sharedApplication.keyWindow.class)?:@"无主窗口";
   NSString *state=[NSString stringWithFormat:@"忙态/%@/%@",front,window];
   if(![state isEqualToString:lastWaitState]){lastWaitState=state;NSString *entry=[NSString stringWithFormat:@"%.0fms %@",(t-firstHome)*1000,state];waitTrace=waitTrace.length?[waitTrace stringByAppendingFormat:@"；%@",entry]:entry;}
  }
  if(!receiverJC && phase==JCDelay && delay==0 && quiet && !start && s==JCBusy){
   int target=frontJC();
   if(target==2){
    pendingApp=appJC(2);
    if(!relayEnabled() || !optJC(2)){
     handoffFailure=relayConfigJC(relayEnabled());
     [self finish:@"检测到备忘录，但接力门控未通过"];return;
    }
    if(!notesRetryUntil)notesRetryUntil=nowJC()+0.80;
    [self tryNotesHandoff];
    if(handoffSent){[self finish:@"检测到备忘录，桌面未请求"];return;}
    if(nowJC()<notesRetryUntil){[self schedule:0.10];return;}
    [self finish:[NSString stringWithFormat:@"检测到备忘录，接力未发出：%@",handoffFailure?:@"未知原因"]];return;
   }
   if(!target){[self finish:@"未识别到支持接力的前台应用"];return;}
   NSString *app=appJC(target);
   if(!relayEnabled() || !optJC(target)){[self finish:[app stringByAppendingString:@"接力门控未通过"]];return;}
   pendingApp=app;
   NSString *reason=offerJC(target);
   handoffFailure=reason;handoffSent=reason==nil;
   [self finish:[NSString stringWithFormat:@"检测到%@，桌面未请求",app]];
   if(reason)statusLine([NSString stringWithFormat:@"桌面未请求 · %@未交接\n%@\n—— 详情 ——\n%@\n未交接：%@",app,reason,handoffDetail,reason]);
   return;
  }
  if(receiverJC && (s!=JCHome || !host.isKeyWindow || !field.isFirstResponder)){yieldNow=YES;[self finish:@"焦点已改变"];return;}
  if(receiverJC && t-start>=1.15){[self finish:@"接力到达时限"];return;}
  if(phase==JCWaiting){
   if(s==JCBusy){
    int target=frontJC();
    if(target==2){[self tryNotesHandoff];[self finish:@"等待阶段识别到备忘录"];return;}
    [self finish:@"已跳过：已打开 App"];return;
   }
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
  stampJC(1,0);stampJC(2,0);
  if(!enabled()){rxSave(nil);return;}
  rxListen();
  session=[JCOnce new];[session startWatching];
 });
}
static bool jcPickupAllowed(bool done,bool busy,bool enabledNow,bool active,double age){
 return !done && !busy && enabledNow && active && age>=0 && age<1.00;
}
static bool jcNotesOfferShouldWait(bool notes,bool gate,bool sent,bool alreadyAttempted,double elapsed){
 return notes && gate && !sent && !alreadyAttempted && elapsed>=0 && elapsed<0.80;
}
static double jcPickupWindow(int receiver){return receiver==2?1.00:0.32;}

// Only the first activation. All callbacks are serialized on the main queue.
@interface JCOfferWait : NSObject<UIGestureRecognizerDelegate>{
 int token; BOOL done,active; double began; UITapGestureRecognizer *probe; __weak UIWindow *window;
 BOOL notesStampLoaded; double notesStamp;
}
-(BOOL)activate;
@end
static JCOfferWait *offerWait;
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
 rxEnd(([n.name isEqual:UITextFieldTextDidBeginEditingNotification] || [n.name isEqual:UITextViewTextDidBeginEditingNotification] || [n.name isEqual:UIKeyboardWillShowNotification] || [n.name isEqual:UIKeyboardWillChangeFrameNotification])?6:7);
}
-(BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch{
 [self stop];rxEnd(5);return NO;
}
-(void)pickup{
 if(done)return;
 @try{
  BOOL busy=session!=nil,enabledNow=receiverJC==2?notesAuthValidJC():relayEnabled(),active=screenJC()==JCHome;
  double pickupAge=nowJC()-began;
  BOOL pickupAllowed=receiverJC==2?(!done && !busy && enabledNow && active && pickupAge>=0 && pickupAge<jcPickupWindow(receiverJC)):jcPickupAllowed(done,busy,enabledNow,active,pickupAge);
  if(!pickupAllowed){[self stop];rxEnd(busy?22:!enabledNow?21:!active?23:4);return;}
  if(probe && (!window.isKeyWindow || window.windowScene.keyWindow!=window || window.rootViewController.presentedViewController || hasEditor(window))){[self stop];rxEnd(13);return;}
  id issued=nil;
  if(receiverJC==2){if(!notesStampLoaded)notesStampLoaded=consumeNotesOfferJC(&notesStamp);if(notesStampLoaded)issued=@(notesStamp);}
  else issued=CFBridgingRelease(CFPreferencesCopyAppValue(keyJC(receiverJC),domain));
  BOOL valid=[issued isKindOfClass:NSNumber.class] && freshJC([issued doubleValue],nowJC());
  if(receiverJC==2){rxCount++;rxRead=!issued?1:valid?4:3;}
  if(!valid){if(rxCount==1)rxSend(token<0?19:20);return;}
  if(done || session || nowJC()-began>=jcPickupWindow(receiverJC)){[self stop];rxEnd(session?22:24);return;}
  [self stop];
  if(receiverJC==2){if(!clearNotesOfferJC()){rxEnd(15);return;}}
  else if(!stampJC(receiverJC,0)){rxEnd(15);return;}
  if((receiverJC==2?!notesAuthValidJC():!relayEnabled()) || screenJC()!=JCHome || session){rxEnd(16);return;}
  if(nowJC()-began>=jcPickupWindow(receiverJC)){rxEnd(25);return;}
  jcPickupMS=(nowJC()-began)*1000.0;
  rxSend(17);session=[JCOnce new];[session relay];
 }@catch(NSException *e){[self stop];rxEnd(18);[session finish:@"接力条件不可用"];}
}
-(void)offerNotice:(int)unused{
 if(done)return;
 if(!active)return;
 [self pickup];
}
-(BOOL)activate{
 if(done || active)return NO;
 active=YES;began=nowJC();
 if(receiverJC==2){rxActive=began;rxActiveBits=jcSample();rxSend(3);}
 @try{
  // Do not inspect windows or start timers before the first activation.
  // Install touch and window guards before consuming any offer.

  for(UIScene *sc in UIApplication.sharedApplication.connectedScenes){
   if(![sc isKindOfClass:UIWindowScene.class] || sc.activationState!=UISceneActivationStateForegroundActive)continue;
   UIWindowScene *ws=(UIWindowScene *)sc;
   if(ws.screen!=UIScreen.mainScreen)continue;
   if(window || !ws.keyWindow){[self stop];rxEnd(8);return NO;}
   window=ws.keyWindow;
  }
  UIWindow *w=window;
  if(receiverJC==2 && w)sendClass132(NSStringFromClass(object_getClass(w)));
  if(!w.isKeyWindow){[self stop];rxEnd(9);return NO;}
  if(!jcRelayWindow132(w)){[self stop];rxEnd(10);return NO;}
  if(w.windowLevel!=UIWindowLevelNormal || !w.rootViewController || w.rootViewController.presentedViewController){[self stop];rxEnd(11);return NO;}
  if(hasEditor(w)){[self stop];rxEnd(12);return NO;}
  for(NSString *name in @[UIApplicationWillResignActiveNotification,UIApplicationProtectedDataWillBecomeUnavailable,UISceneWillDeactivateNotification,UIWindowDidResignKeyNotification,UITextFieldTextDidBeginEditingNotification,UITextViewTextDidBeginEditingNotification,UIKeyboardWillShowNotification,UIKeyboardWillChangeFrameNotification])
   [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(cancelOffer:) name:name object:nil];
  probe=[UITapGestureRecognizer new];probe.cancelsTouchesInView=NO;probe.delaysTouchesBegan=NO;probe.delaysTouchesEnded=NO;probe.delegate=self;[w addGestureRecognizer:probe];
  [self pickup];if(done)return NO;
  afterJC(0.18,^{[self pickup];}); // one fallback, no repeating timer
  afterJC(jcPickupWindow(receiverJC),^{if(!self->done){[self stop];rxEnd(4);}});
  return YES;
 }@catch(NSException *e){[self stop];rxEnd(18);return NO;}
}
-(void)begin{
 token=-1;
 @try{
  int t=-1;
  if(notify_register_dispatch(readyJC(receiverJC),&t,dispatch_get_main_queue(),^(int unused){[self offerNotice:unused];})==NOTIFY_STATUS_OK)token=t;
 }@catch(NSException *e){[self stop];rxEnd(18);}
}
@end
static void startNotesOfferJC(void){
 if(receiverJC!=2 || offerWait || !notesAuthorizedPendingJC || !notesAuthValidJC())return;
 offerWait=[JCOfferWait new];
 notesAuthorizedPendingJC=NO;
 [offerWait begin];[offerWait activate];
}
%ctor {
 @autoreleasepool {
  receiverJC=targetJC(NSBundle.mainBundle.bundleIdentifier);
  if(receiverJC){
   dispatch_async(dispatch_get_main_queue(),^{
    if(receiverJC==2){
     rxLoadBits=jcSample();watchNotesAuthJC();rxStart();rxSend(1);
     if(notesAuthValidJC()){notesAuthorizedPendingJC=YES;prepare134();}
     __block id activeObs=nil;
     activeObs=[NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n){
      [NSNotificationCenter.defaultCenter removeObserver:activeObs];activeObs=nil;
      if(notesAuthorizedPendingJC && notesAuthValidJC())startNotesOfferJC();
     }];
     if(UIApplication.sharedApplication.applicationState==UIApplicationStateActive && notesAuthValidJC()){notesAuthorizedPendingJC=YES;[NSNotificationCenter.defaultCenter removeObserver:activeObs];activeObs=nil;startNotesOfferJC();}
     return;
    }
    CFPreferencesAppSynchronize(domain);
    if(!relayEnabled())return;
    offerWait=[JCOfferWait new];[offerWait begin];
    __block id activeObs=nil;
    activeObs=[NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n){
     [NSNotificationCenter.defaultCenter removeObserver:activeObs];activeObs=nil;
     if(offerWait) [offerWait activate];
    }];
    if(UIApplication.sharedApplication.applicationState==UIApplicationStateActive){[NSNotificationCenter.defaultCenter removeObserver:activeObs];activeObs=nil;[offerWait activate];}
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
    NSArray *parts=[msg componentsSeparatedByString:@"\n—— 详情 ——\n"];
    NSString *detail=parts.count==2?parts.lastObject:nil;
    NSString *summary=detail?parts.firstObject:msg;
    id trace=CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("JCNotesTrace120"),domain));
    if([trace isKindOfClass:NSString.class] && [trace length] && [msg containsString:@"备忘录"]) summary=[summary stringByAppendingFormat:@"\n\n%@",trace];
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"上次预热" message:summary preferredStyle:UIAlertControllerStyleAlert];
    if(detail.length){
        __weak JianChangListController *owner=self;
        [alert addAction:[UIAlertAction actionWithTitle:@"查看详情" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action){
            void (^show)(void)=^{
                JianChangListController *vc=owner;
                if(!vc.viewIfLoaded.window || vc.presentedViewController)return;
                UIAlertController *info=[UIAlertController alertControllerWithTitle:@"预热详情" message:detail preferredStyle:UIAlertControllerStyleAlert];
                [info addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                [vc presentViewController:info animated:YES completion:nil];
            };
            UIViewController *current=owner.presentedViewController;
            if([current isKindOfClass:UIAlertController.class])[current dismissViewControllerAnimated:YES completion:show];
            else show();
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)requestDesktopWakeOnce:(id)sender {
    CFStringRef domain=CFSTR("com.local.jianchang");
    CFPreferencesAppSynchronize(domain);
    Boolean valid=false;
    BOOL enabled=CFPreferencesGetAppBooleanValue(CFSTR("JCDesktop135"),domain,&valid);
    if(valid&&!enabled){
        UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"桌面预热已关闭" message:@"请先打开“桌面预热”，再登记下次注销后的唤醒请求。" preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    CFPreferencesSetAppValue(CFSTR("JCForceOnce136"),kCFBooleanTrue,domain);
    CFPreferencesAppSynchronize(domain);
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"一次性桌面唤醒" message:@"已登记：下次注销后，首次进入空闲桌面时唤醒并收起键盘一次。" preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)resetDefaults:(id)sender {
    CFStringRef domain=CFSTR("com.local.jianchang");
    for(NSString *key in @[@"JCEnabled",@"JCWarmOnce",@"JCBackground143",@"JCGlobal156",@"JCWait",@"JCLog",@"JCWarmResult",@"JCQuiet",@"JCEarly",@"JCInitOnce",@"JCRelay",@"JCOffer",@"JCNotesRelay",@"JCNotesOffer",@"JCNotesTrace120",@"JCIdleArm",@"JCMergeLayout"])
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
	<string>1.0.38</string>
	<key>CFBundleVersion</key>
	<string>1.0.38</string>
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
			<string>修改后请注销。接力仅限静默预热和立即档。解锁后先打开已选应用，桌面未请求时才尝试一次。触摸或已有输入则放弃。实验可能出现键盘闪动。</string>
			<key>label</key>
			<string>键畅 1.0.38 · 备忘录早触诊断</string>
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
			<string>PSSwitchCell</string>
			<key>default</key>
			<false/>
			<key>defaults</key>
			<string>com.local.jianchang</string>
			<key>key</key>
			<string>JCNotesRelay</string>
			<key>label</key>
			<string>备忘录接力（实验）</string>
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
