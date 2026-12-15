#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
@interface LabDelegate:UIResponder<UIApplicationDelegate>
@property(strong,nonatomic) UIWindow *window;
@property(strong,nonatomic) AVPlayer *player;
@property(strong,nonatomic) UILabel *status;
@end
@implementation LabDelegate
-(BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts{
    self.window=[[UIWindow alloc]initWithFrame:UIScreen.mainScreen.bounds]; UIViewController *vc=[UIViewController new];
    vc.view.backgroundColor=UIColor.systemBackgroundColor; self.window.rootViewController=vc;
    UIStackView *stack=[UIStackView new]; stack.axis=UILayoutConstraintAxisVertical; stack.spacing=22;
    stack.translatesAutoresizingMaskIntoConstraints=NO; [vc.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[[stack.centerXAnchor constraintEqualToAnchor:vc.view.centerXAnchor],[stack.centerYAnchor constraintEqualToAnchor:vc.view.centerYAnchor],[stack.widthAnchor constraintEqualToConstant:260]]];
    self.status=[UILabel new]; self.status.text=@"Standalone local tone fixture"; self.status.numberOfLines=0; [stack addArrangedSubview:self.status];
    for(NSString *title in @[@"Play test tone",@"Pause",@"Read player level"]){
      UIButton *b=[UIButton buttonWithType:UIButtonTypeSystem]; [b setTitle:title forState:UIControlStateNormal];
      [b addTarget:self action:@selector(tap:) forControlEvents:UIControlEventTouchUpInside]; [stack addArrangedSubview:b];
    }
    [self.window makeKeyAndVisible]; return YES;
}
-(void)tap:(UIButton *)b{
    NSString *title=[b titleForState:UIControlStateNormal];
    if([title isEqualToString:@"Play test tone"]){
      NSError *err=nil; AVAudioSession *session=AVAudioSession.sharedInstance;
      if(![session setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault options:AVAudioSessionCategoryOptionMixWithOthers error:&err]||![session setActive:YES error:&err]){self.status.text=err.localizedDescription;return;}
      if(!self.player) self.player=[AVPlayer playerWithURL:[NSBundle.mainBundle URLForResource:@"tone" withExtension:@"wav"]];
      if(CMTimeCompare(self.player.currentTime,self.player.currentItem.duration)>=0)[self.player seekToTime:kCMTimeZero];
      [self.player play];
    } else if([title isEqualToString:@"Pause"]){[self.player pause];}
    self.status.text=[NSString stringWithFormat:@"Player level %.2f · system %.2f",self.player.volume,AVAudioSession.sharedInstance.outputVolume];
}
@end
int main(int argc,char **argv){@autoreleasepool{return UIApplicationMain(argc,argv,nil,NSStringFromClass(LabDelegate.class));}}
