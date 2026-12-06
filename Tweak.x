#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <os/log.h>

%ctor {
    os_log(OS_LOG_DEFAULT, "[EPTest] loaded");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        AudioServicesPlaySystemSound(1007);
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
    });
}
