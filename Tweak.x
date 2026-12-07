// Edge Panel for iPhone (SpringBoard tweak), rootless / Dopamine, iOS 18.2.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <notify.h>
#import <os/log.h>
#include <unistd.h>
#include <fcntl.h>
#include <stdio.h>

// ---- safety ----
// /var/mobile/Library/Caches/ep_off  -> твик не загружается.
// ep_loading хранит число подряд неудачных запусков (SpringBoard не прожил 20 сек).
#define EP_OFF_FILE   "/var/mobile/Library/Caches/ep_off"
#define EP_GUARD_FILE "/var/mobile/Library/Caches/ep_loading"
#define EPLog(fmt, ...) os_log(OS_LOG_DEFAULT, "[EdgePanel] " fmt, ##__VA_ARGS__)

#define EP_SUITE  @"com.ilya.edgepanel"
#define EP_NOTIFY "com.ilya.edgepanel/prefschanged"

typedef NS_ENUM(NSInteger, EPSide) { EPSideLeft = 0, EPSideRight = 1, EPSideBoth = 2 };

// ---- private interfaces ----
@interface SBApplication : NSObject
@property (nonatomic, readonly) NSString *displayName;
@end

@interface SBApplicationController : NSObject
+ (instancetype)sharedInstance;
- (SBApplication *)applicationWithBundleIdentifier:(NSString *)bundleIdentifier;
@end

@interface SBWindowScene : UIWindowScene
@end

@interface SBWindowSceneManager : NSObject
@property (nonatomic, readonly) SBWindowScene *activeDisplayWindowScene;
@end

@interface SpringBoard : UIApplication
@property (nonatomic, readonly) SBWindowSceneManager *windowSceneManager;
- (BOOL)launchApplicationWithIdentifier:(NSString *)identifier suspended:(BOOL)suspended;
@end

@interface UIImage (EPPrivate)
+ (UIImage *)_applicationIconImageForBundleIdentifier:(NSString *)bundleIdentifier format:(int)format scale:(CGFloat)scale;
@end

@interface LSApplicationWorkspace : NSObject
+ (instancetype)defaultWorkspace;
- (BOOL)openApplicationWithBundleID:(NSString *)bundleID;
@end

static UIWindowScene *EPFindScene(void) {
    UIApplication *app = UIApplication.sharedApplication;
    UIWindowScene *s = nil;
    if ([app respondsToSelector:@selector(windowSceneManager)]) {
        id mgr = [(SpringBoard *)app windowSceneManager];
        if ([mgr respondsToSelector:@selector(activeDisplayWindowScene)]) {
            s = (UIWindowScene *)[mgr activeDisplayWindowScene];
        }
    }
    if (!s) {
        for (UIScene *c in app.connectedScenes) {
            if ([c isKindOfClass:UIWindowScene.class]) { s = (UIWindowScene *)c; break; }
        }
    }
    return s;
}

// ---- window that only catches touches on our own views ----
@interface EPWindow : UIWindow
@end

@implementation EPWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self || hit == self.rootViewController.view) return nil;
    return hit;
}
@end

@interface EPRootViewController : UIViewController
@end

// ---- controller ----
@interface EPController : NSObject
@property (nonatomic, strong) EPWindow *window;
@property (nonatomic, strong) UIView *dimView;
@property (nonatomic, strong) UIVisualEffectView *panel;
@property (nonatomic, strong) NSMutableArray<UIView *> *zones;
@property (nonatomic, assign) NSInteger openSide; // -1 = closed
@property (nonatomic, assign) EPSide side;
@property (nonatomic, assign) CGFloat zoneHeight, zoneWidth, verticalPos, panelWidth, iconSize;
@property (nonatomic, assign) BOOL haptics;
@property (nonatomic, copy) NSArray<NSString *> *apps;
@property (nonatomic, assign) int notifyToken, lockToken;
@property (nonatomic, assign) NSInteger attempts;
+ (instancetype)shared;
- (void)start;
- (void)layout;
@end

@implementation EPRootViewController
- (void)loadView {
    UIView *v = [UIView new];
    v.backgroundColor = UIColor.clearColor;
    self.view = v;
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [[EPController shared] layout];
}
@end

@implementation EPController

+ (instancetype)shared {
    static EPController *c; static dispatch_once_t t;
    dispatch_once(&t, ^{ c = [EPController new]; c.openSide = -1; c.zones = [NSMutableArray array]; });
    return c;
}

- (void)loadPrefs {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:EP_SUITE];
    id v;
    v = [d objectForKey:@"side"];        self.side        = v ? (EPSide)[v integerValue] : EPSideRight;
    v = [d objectForKey:@"zoneHeight"];  self.zoneHeight  = v ? [v doubleValue] : 220;
    v = [d objectForKey:@"zoneWidth"];   self.zoneWidth   = v ? [v doubleValue] : 24;
    v = [d objectForKey:@"verticalPos"]; self.verticalPos = v ? [v doubleValue] : 0.45;
    v = [d objectForKey:@"panelWidth"];  self.panelWidth  = v ? [v doubleValue] : 64;
    v = [d objectForKey:@"iconSize"];    self.iconSize    = v ? [v doubleValue] : 44;
    v = [d objectForKey:@"haptics"];     self.haptics     = v ? [v boolValue] : YES;
    NSString *s = [d stringForKey:@"apps"] ?: @"com.apple.mobilesafari,com.apple.camera,com.apple.mobilenotes,com.apple.calculator,com.apple.MobileSMS";
    NSCharacterSet *seps = [NSCharacterSet characterSetWithCharactersInString:@", \n;"];
    NSMutableArray *list = [NSMutableArray array];
    for (NSString *p in [s componentsSeparatedByCharactersInSet:seps]) if (p.length) [list addObject:p];
    self.apps = list;
}

- (void)start {
    if (self.window) return;
    [self loadPrefs];
    UIWindowScene *scene = EPFindScene();
    if (!scene) {
        self.attempts++;
        if (self.attempts % 5 == 1) EPLog("start: no scene yet (attempt %ld)", (long)self.attempts);
        if (self.attempts < 40) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self start]; });
        } else {
            EPLog("start: gave up, no scene");
        }
        return;
    }
    EPLog("start: scene %{public}@ (attempt %ld)", NSStringFromClass(scene.class), (long)self.attempts);
    self.window = [[EPWindow alloc] initWithWindowScene:scene];
    self.window.windowLevel = 20000;
    self.window.backgroundColor = UIColor.clearColor;
    self.window.rootViewController = [EPRootViewController new];

    __weak EPController *weakSelf = self;
    int tok;
    notify_register_dispatch(EP_NOTIFY, &tok, dispatch_get_main_queue(), ^(int t) { [weakSelf reload]; });
    self.notifyToken = tok;
    notify_register_dispatch("com.apple.springboard.lockstate", &tok, dispatch_get_main_queue(), ^(int t) { [weakSelf lockChanged]; });
    self.lockToken = tok;

    self.window.hidden = NO;
    [self rebuild];
    EPLog("start: done, window visible");
}

// скрываем окно только по событию блокировки; начальное состояние не читаем
- (void)lockChanged {
    uint64_t state = 0;
    notify_get_state(self.lockToken, &state);
    EPLog("lockstate = %llu", state);
    self.window.hidden = (state != 0);
    if (state != 0) [self closeAnimated:NO];
}

- (void)reload {
    [self loadPrefs];
    [self closeAnimated:NO];
    [self rebuild];
}

// ---- UI ----
- (void)rebuild {
    UIView *root = self.window.rootViewController.view;
    for (UIView *v in [root.subviews copy]) [v removeFromSuperview];
    [self.zones removeAllObjects];

    self.dimView = [[UIView alloc] initWithFrame:root.bounds];
    self.dimView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.dimView.backgroundColor = [UIColor colorWithWhite:0 alpha:0.18];
    self.dimView.alpha = 0;
    self.dimView.hidden = YES;
    [self.dimView addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dimTapped)]];
    [root addSubview:self.dimView];

    NSArray *sides = self.side == EPSideBoth ? @[@(EPSideLeft), @(EPSideRight)] : @[@(self.side)];
    for (NSNumber *n in sides) {
        UIView *z = [UIView new];
        z.tag = n.integerValue;
        z.backgroundColor = [UIColor colorWithWhite:0 alpha:0.01];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(zonePan:)];
        [z addGestureRecognizer:pan];
        [z addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(zoneTap:)]];
        // тонкая "ручка" на краю, чтобы было видно, где жест
        UIView *handle = [UIView new];
        handle.tag = 999;
        handle.userInteractionEnabled = NO;
        handle.backgroundColor = [UIColor colorWithWhite:1 alpha:0.45];
        handle.layer.cornerRadius = 2;
        [z addSubview:handle];
        [root addSubview:z];
        [self.zones addObject:z];
    }

    self.panel = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
    self.panel.clipsToBounds = YES;
    self.panel.layer.cornerRadius = 22;
    self.panel.hidden = YES;
    UIPanGestureRecognizer *outPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(panelPan:)];
    [self.panel addGestureRecognizer:outPan];
    [root addSubview:self.panel];

    for (NSUInteger i = 0; i < self.apps.count; i++) {
        NSString *bid = self.apps[i];
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.tag = i;
        b.layer.cornerRadius = self.iconSize * 0.225;
        b.clipsToBounds = YES;
        UIImage *icon = nil;
        if ([UIImage respondsToSelector:@selector(_applicationIconImageForBundleIdentifier:format:scale:)]) {
            icon = [UIImage _applicationIconImageForBundleIdentifier:bid format:2 scale:UIScreen.mainScreen.scale];
        }
        if (icon) {
            [b setImage:icon forState:UIControlStateNormal];
            b.imageView.contentMode = UIViewContentModeScaleAspectFit;
            b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentFill;
            b.contentVerticalAlignment = UIControlContentVerticalAlignmentFill;
        } else {
            SBApplication *app = [[objc_getClass("SBApplicationController") sharedInstance] applicationWithBundleIdentifier:bid];
            NSString *name = app.displayName.length ? app.displayName : bid;
            [b setTitle:[[name substringToIndex:1] uppercaseString] forState:UIControlStateNormal];
            b.backgroundColor = [UIColor systemGray3Color];
            b.titleLabel.font = [UIFont boldSystemFontOfSize:self.iconSize * 0.45];
        }
        b.accessibilityLabel = bid;
        [b addTarget:self action:@selector(appTapped:) forControlEvents:UIControlEventTouchUpInside];
        [self.panel.contentView addSubview:b];
    }
    [self layout];
}

- (CGRect)panelFrameForSide:(EPSide)side {
    CGRect bounds = self.window.rootViewController.view.bounds;
    CGFloat step = self.iconSize + 12;
    CGFloat h = MAX(self.apps.count, 1) * step + 12;
    CGFloat maxH = bounds.size.height - 120;
    h = MIN(h, maxH);
    CGFloat cy = bounds.size.height * self.verticalPos;
    CGFloat y = MAX(60, MIN(cy - h / 2, bounds.size.height - h - 40));
    CGFloat x = side == EPSideLeft ? 8 : bounds.size.width - self.panelWidth - 8;
    return CGRectMake(x, y, self.panelWidth, h);
}

- (void)layout {
    UIView *root = self.window.rootViewController.view;
    if (!root || !self.panel) return;
    CGRect b = root.bounds;
    self.dimView.frame = b;
    for (UIView *z in self.zones) {
        CGFloat h = MIN(self.zoneHeight, b.size.height - 80);
        CGFloat y = MAX(40, MIN(b.size.height * self.verticalPos - h / 2, b.size.height - h - 40));
        CGFloat x = z.tag == EPSideLeft ? 0 : b.size.width - self.zoneWidth;
        z.frame = CGRectMake(x, y, self.zoneWidth, h);
        UIView *handle = [z viewWithTag:999];
        CGFloat hh = MIN(70, h);
        CGFloat hx = z.tag == EPSideLeft ? 2 : self.zoneWidth - 6;
        handle.frame = CGRectMake(hx, (h - hh) / 2, 4, hh);
    }
    EPSide s = self.openSide >= 0 ? (EPSide)self.openSide : (self.side == EPSideBoth ? EPSideRight : self.side);
    self.panel.transform = CGAffineTransformIdentity;
    self.panel.frame = [self panelFrameForSide:s];
    CGFloat step = self.iconSize + 12;
    for (UIView *v in self.panel.contentView.subviews) {
        v.frame = CGRectMake((self.panelWidth - self.iconSize) / 2, 12 + v.tag * step, self.iconSize, self.iconSize);
    }
    if (self.openSide < 0) self.panel.transform = [self closedTransformForSide:s];
}

- (CGAffineTransform)closedTransformForSide:(EPSide)side {
    CGFloat d = self.panelWidth + 20;
    return CGAffineTransformMakeTranslation(side == EPSideLeft ? -d : d, 0);
}

// ---- gestures / actions ----
- (void)zonePan:(UIPanGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateChanged) return;
    EPSide side = (EPSide)g.view.tag;
    CGPoint t = [g translationInView:g.view];
    CGFloat inward = side == EPSideLeft ? t.x : -t.x;
    if (inward > 16 && self.openSide < 0) {
        g.enabled = NO; g.enabled = YES;
        EPLog("open by pan");
        [self openSide:side];
    }
}

- (void)zoneTap:(UITapGestureRecognizer *)g {
    if (self.openSide < 0) {
        EPLog("open by tap");
        [self openSide:(EPSide)g.view.tag];
    }
}

- (void)panelPan:(UIPanGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateChanged || self.openSide < 0) return;
    CGPoint t = [g translationInView:g.view];
    CGFloat outward = self.openSide == EPSideLeft ? -t.x : t.x;
    if (outward > 30) {
        g.enabled = NO; g.enabled = YES;
        [self closeAnimated:YES];
    }
}

- (void)dimTapped { [self closeAnimated:YES]; }

- (void)appTapped:(UIButton *)b {
    if ((NSUInteger)b.tag >= self.apps.count) return;
    NSString *bid = self.apps[b.tag];
    EPLog("launch %{public}@", bid);
    [self closeAnimated:YES];
    SpringBoard *sb = (SpringBoard *)UIApplication.sharedApplication;
    if ([sb respondsToSelector:@selector(launchApplicationWithIdentifier:suspended:)]) {
        [sb launchApplicationWithIdentifier:bid suspended:NO];
    } else {
        EPLog("launchApplicationWithIdentifier:suspended: missing, fallback to LSApplicationWorkspace");
        [[objc_getClass("LSApplicationWorkspace") defaultWorkspace] openApplicationWithBundleID:bid];
    }
}

- (void)openSide:(EPSide)side {
    if (self.haptics) {
        UIImpactFeedbackGenerator *g = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [g impactOccurred];
    }
    self.openSide = side;
    self.panel.transform = CGAffineTransformIdentity;
    self.panel.frame = [self panelFrameForSide:side];
    self.panel.transform = [self closedTransformForSide:side];
    self.panel.hidden = NO;
    self.dimView.hidden = NO;
    [UIView animateWithDuration:0.32 delay:0 usingSpringWithDamping:0.85 initialSpringVelocity:0.6 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.panel.transform = CGAffineTransformIdentity;
        self.dimView.alpha = 1;
    } completion:nil];
}

- (void)closeAnimated:(BOOL)animated {
    if (self.openSide < 0) return;
    EPSide side = (EPSide)self.openSide;
    self.openSide = -1;
    void (^anim)(void) = ^{
        self.panel.transform = [self closedTransformForSide:side];
        self.dimView.alpha = 0;
    };
    void (^done)(BOOL) = ^(BOOL f) {
        if (self.openSide < 0) { self.panel.hidden = YES; self.dimView.hidden = YES; }
    };
    if (animated) [UIView animateWithDuration:0.22 animations:anim completion:done];
    else { anim(); done(YES); }
}

@end

// ---- hook: запуск после старта SpringBoard ----
%hook SpringBoard
- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    EPLog("SpringBoard didFinishLaunching, scheduling start");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [[EPController shared] start];
    });
}
%end

%ctor {
    EPLog("ctor entered");
    if (access(EP_OFF_FILE, F_OK) == 0) { EPLog("disabled by kill-switch file ep_off"); return; }

    // счётчик подряд неудачных запусков
    int fails = 0;
    FILE *f = fopen(EP_GUARD_FILE, "r");
    if (f) { if (fscanf(f, "%d", &fails) != 1) fails = 1; fclose(f); }
    if (fails >= 3) {
        unlink(EP_GUARD_FILE);
        close(open(EP_OFF_FILE, O_CREAT | O_WRONLY, 0644));
        EPLog("3 failed launches in a row, auto-disabled");
        return;
    }
    f = fopen(EP_GUARD_FILE, "w");
    if (f) { fprintf(f, "%d", fails + 1); fclose(f); }
    EPLog("ctor: init hooks (previous fails %d)", fails);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        unlink(EP_GUARD_FILE);
        EPLog("guard cleared, SpringBoard alive");
    });
    %init;
    // запасной запуск, если хук applicationDidFinishLaunching: не сработает
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [[EPController shared] start];
    });
}
