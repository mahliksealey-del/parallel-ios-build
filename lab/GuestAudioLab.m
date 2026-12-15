#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <math.h>

// Standalone, guest-scoped audio qualification experiment. No data or network access.
// Do not load globally. Starts at unity, requires explicit opt-in to gain changes.
static NSRecursiveLock *gate;
static NSMapTable<AVPlayer *,NSNumber *> *players;
static void (*setOrig)(AVPlayer *,SEL,float);
static void (*playOrig)(AVPlayer *,SEL);
static void (*fastOrig)(AVPlayer *,SEL,float);
static NSUInteger hits;
static BOOL armed, routeLost;
static float trim=1;
static float cap(float v){return isfinite(v)?fmaxf(0,fminf(1,v)):0;}
static float applied(float v){return routeLost?0:armed?cap(v)*trim:v;}
static void remember(AVPlayer *p){
    if(![players objectForKey:p] || (!armed && !routeLost)) [players setObject:@(p.volume) forKey:p];
}
static void volumeHook(AVPlayer *p, SEL s, float v){
    [gate lock]; hits++; [players setObject:@(v) forKey:p];
    setOrig(p,s,applied(v)); [gate unlock];
}
static void playHook(AVPlayer *p, SEL s){
    [gate lock]; hits++; remember(p);
    if(armed||routeLost) setOrig(p,@selector(setVolume:),applied([players objectForKey:p].floatValue));
    if(!routeLost) playOrig(p,s); [gate unlock];
}
static void fastHook(AVPlayer *p,SEL s,float rate){
    [gate lock]; hits++; remember(p);
    if(armed||routeLost) setOrig(p,@selector(setVolume:),applied([players objectForKey:p].floatValue));
    if(!routeLost) fastOrig(p,s,rate); [gate unlock];
}
static void updateAll(void){
    for(AVPlayer *p in players.keyEnumerator.allObjects)
        setOrig(p,@selector(setVolume:),applied([players objectForKey:p].floatValue));
}
static UIWindow *window(void){
    for(UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if(s.activationState==UISceneActivationStateForegroundActive && [s isKindOfClass:UIWindowScene.class])
            for(UIWindow *w in ((UIWindowScene *)s).windows) if(w.isKeyWindow) return w;
    for(UIWindow *w in UIApplication.sharedApplication.windows) if(w.isKeyWindow) return w;
    return nil;
}
@interface AudioLabPanel:NSObject
-(void)attach;
-(void)show;
@end
@implementation AudioLabPanel
-(void)attach{
    UIWindow *w=window(); if(!w || [w viewWithTag:951473]) return;
    UIButton *b=[UIButton buttonWithType:UIButtonTypeSystem]; b.tag=951473;
    b.translatesAutoresizingMaskIntoConstraints=NO; b.backgroundColor=UIColor.secondarySystemBackgroundColor;
    b.layer.cornerRadius=9; [b setTitle:@"Gain Lab" forState:UIControlStateNormal];
    [b addTarget:self action:@selector(show) forControlEvents:UIControlEventTouchUpInside];
    [w addSubview:b];
    [NSLayoutConstraint activateConstraints:@[
        [b.leadingAnchor constraintEqualToAnchor:w.safeAreaLayoutGuide.leadingAnchor constant:8],
        [b.topAnchor constraintEqualToAnchor:w.safeAreaLayoutGuide.topAnchor constant:8],
        [b.widthAnchor constraintEqualToConstant:86],[b.heightAnchor constraintEqualToConstant:40]]];
}
-(void)show{
    UIViewController *vc=window().rootViewController; while(vc.presentedViewController) vc=vc.presentedViewController;
    if(!vc) return;
    Class tt=NSClassFromString(@"TTVideoEngine");
    [gate lock];
    NSString *status=[NSString stringWithFormat:@"Guest %@ v%@\nAVPlayer calls %lu / players %lu\nTTVideoEngine class %@; volume selector %@\nMode: %@\nCounts only; no account or media data collected.",
      NSBundle.mainBundle.bundleIdentifier, [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"]?:@"?",
      (unsigned long)hits,(unsigned long)players.count,tt?@"present":@"absent",
      (tt&&[tt instancesRespondToSelector:@selector(setVolume:)])?@"present":@"absent",
      routeLost?@"route disarmed":armed?@"attenuation":@"passive"];
    BOOL detected=players.count>0; [gate unlock];
    UIAlertController *a=[UIAlertController alertControllerWithTitle:@"Guest audio qualification" message:status preferredStyle:UIAlertControllerStyleAlert];
    for(NSNumber *v in @[@0,@0.25,@0.5,@0.75,@1]){
      UIAlertAction *action=[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"%d%% AVPlayer level",(int)lroundf(v.floatValue*100)] style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *x){
        [gate lock]; trim=cap(v.floatValue); armed=YES; routeLost=NO; updateAll(); [gate unlock];
      }];
      action.enabled=detected; [a addAction:action];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"Restore native level" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *x){
        [gate lock]; armed=NO; routeLost=NO; trim=1; updateAll(); [gate unlock];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Close" style:UIAlertActionStyleCancel handler:nil]];
    [vc presentViewController:a animated:YES completion:nil];
}
@end
static AudioLabPanel *panel;
__attribute__((constructor)) static void installLab(void){
    NSString *identifier=NSBundle.mainBundle.bundleIdentifier;
    if(![@[@"com.example.guestgain.lab",@"com.zhiliaoapp.musically",@"com.ss.iphone.ugc.Ame"] containsObject:identifier?:@""]) return;
    gate=[NSRecursiveLock new]; players=[NSMapTable weakToStrongObjectsMapTable];
    Method m=class_getInstanceMethod(AVPlayer.class,@selector(setVolume:));
    Method p=class_getInstanceMethod(AVPlayer.class,@selector(play));
    Method f=class_getInstanceMethod(AVPlayer.class,@selector(playImmediatelyAtRate:));
    if(!m||!p||!f) return;
    setOrig=(void *)method_getImplementation(m); playOrig=(void *)method_getImplementation(p); fastOrig=(void *)method_getImplementation(f);
    method_setImplementation(m,(IMP)volumeHook); method_setImplementation(p,(IMP)playHook); method_setImplementation(f,(IMP)fastHook);
    dispatch_async(dispatch_get_main_queue(),^{
        panel=[AudioLabPanel new]; [panel attach];
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *n){[panel attach];}];
        [NSNotificationCenter.defaultCenter addObserverForName:UISceneDidActivateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *n){[panel attach];}];
        [NSNotificationCenter.defaultCenter addObserverForName:AVAudioSessionRouteChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n){
            if([n.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue]!=AVAudioSessionRouteChangeReasonOldDeviceUnavailable) return;
            [gate lock]; if(armed){routeLost=YES;updateAll();for(AVPlayer *p in players.keyEnumerator.allObjects)[p pause];} [gate unlock];
        }];
    });
}
