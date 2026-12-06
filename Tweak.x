#import <UIKit/UIKit.h>
#import <os/log.h>
#include <unistd.h>
#include <fcntl.h>

#define EP_GUARD "/var/mobile/Library/Caches/ep_guard"
#define EP_OFF   "/var/mobile/Library/Caches/ep_off"

static UIWindow *gW;

static void ep_try(int n) {
    UIWindowScene *ws = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:UIWindowScene.class]) { ws = (UIWindowScene *)s; break; }
    }
    if (!ws) {
        if (n < 30) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ ep_try(n + 1); });
        } else {
            os_log(OS_LOG_DEFAULT, "[EPTEST] no scene after 30s");
        }
        return;
    }
    CGFloat w = ws.coordinateSpace.bounds.size.width;
    gW = [[UIWindow alloc] initWithWindowScene:ws];
    gW.frame = CGRectMake(0, 100, w, 120);
    gW.windowLevel = 20000;
    gW.backgroundColor = UIColor.redColor;
    UILabel *l = [[UILabel alloc] initWithFrame:gW.bounds];
    l.text = @"EPTEST SPRINGBOARD";
    l.textAlignment = NSTextAlignmentCenter;
    l.textColor = UIColor.whiteColor;
    l.font = [UIFont boldSystemFontOfSize:24];
    [gW addSubview:l];
    gW.hidden = NO;
    os_log(OS_LOG_DEFAULT, "[EPTEST] banner shown");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ gW.hidden = YES; });
}

%ctor {
    NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"(nil)";
    os_log(OS_LOG_DEFAULT, "[EPTEST] ctor in %{public}@ pid %d", bid, getpid());
    if (access(EP_OFF, F_OK) == 0) { os_log(OS_LOG_DEFAULT, "[EPTEST] disabled by off file"); return; }
    if (access(EP_GUARD, F_OK) == 0) {
        unlink(EP_GUARD);
        close(open(EP_OFF, O_CREAT | O_WRONLY, 0644));
        os_log(OS_LOG_DEFAULT, "[EPTEST] previous launch did not finish, auto-disabled");
        return;
    }
    close(open(EP_GUARD, O_CREAT | O_WRONLY, 0644));
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ unlink(EP_GUARD); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ ep_try(0); });
}
