#import <UIKit/UIKit.h>

static UIWindow *gW;

static void ep_try(int n) {
    UIWindowScene *ws = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:UIWindowScene.class]) { ws = (UIWindowScene *)s; break; }
    }
    if (!ws) {
        if (n < 30) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ ep_try(n + 1); });
        return;
    }
    CGFloat w = ws.coordinateSpace.bounds.size.width;
    gW = [[UIWindow alloc] initWithWindowScene:ws];
    gW.frame = CGRectMake(0, 100, w, 120);
    gW.windowLevel = UIWindowLevelAlert + 1;
    gW.backgroundColor = UIColor.redColor;
    UILabel *l = [[UILabel alloc] initWithFrame:gW.bounds];
    l.text = @"EPTEST LOADED";
    l.textAlignment = NSTextAlignmentCenter;
    l.textColor = UIColor.whiteColor;
    l.font = [UIFont boldSystemFontOfSize:28];
    [gW addSubview:l];
    gW.hidden = NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ gW.hidden = YES; });
}

%ctor {
    dispatch_async(dispatch_get_main_queue(), ^{ ep_try(0); });
}
