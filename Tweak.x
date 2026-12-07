#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>
#import <os/log.h>
#include <unistd.h>
#include <fcntl.h>
#include <stdio.h>

#define EP_OFF_FILE   "/var/mobile/Library/Caches/ep_off"
#define EP_GUARD_FILE "/var/mobile/Library/Caches/ep_loading"
#define EPLog(fmt, ...) os_log(OS_LOG_DEFAULT, "[EdgePanel] " fmt, ##__VA_ARGS__)
#define EP_SUITE  @"com.ilya.edgepanel"
#define EP_NOTIFY "com.ilya.edgepanel/prefschanged"

typedef NS_ENUM(NSInteger, EPSide) { EPSideLeft = 0, EPSideRight = 1, EPSideBoth = 2 };

@interface SBApplication : NSObject
@property (nonatomic, readonly) NSString *displayName;
@property (nonatomic, readonly) NSString *bundleIdentifier;
@end
@interface SBApplicationController : NSObject
+ (instancetype)sharedInstance;
- (SBApplication *)applicationWithBundleIdentifier:(NSString *)bundleIdentifier;
- (NSArray *)allApplications;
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

static NSMutableDictionary *gNames;

static NSString *EPName(NSString *bid) {
    NSString *n = gNames[bid];
    if (n.length) return n;
    id a = [[objc_getClass("SBApplicationController") sharedInstance] applicationWithBundleIdentifier:bid];
    n = [a respondsToSelector:@selector(displayName)] ? [a displayName] : nil;
    return n.length ? n : bid;
}

static UIImage *EPIcon(NSString *bid, CGFloat sz) {
    UIImage *i = nil;
    if ([UIImage respondsToSelector:@selector(_applicationIconImageForBundleIdentifier:format:scale:)])
        i = [UIImage _applicationIconImageForBundleIdentifier:bid format:2 scale:UIScreen.mainScreen.scale];
    if (!i) return nil;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(sz, sz)] imageWithActions:^(UIGraphicsImageRendererContext *c) { [i drawInRect:CGRectMake(0, 0, sz, sz)]; }];
}

static NSArray *EPInstalled(void) {
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    id ctl = [objc_getClass("SBApplicationController") sharedInstance];
    if ([ctl respondsToSelector:@selector(allApplications)]) {
        for (id a in [ctl allApplications]) {
            NSString *b = [a respondsToSelector:@selector(bundleIdentifier)] ? [a bundleIdentifier] : nil;
            NSString *n = [a respondsToSelector:@selector(displayName)] ? [a displayName] : nil;
            if (b.length) m[b] = n.length ? n : b;
        }
    }
    if (!m.count) {
        id ws = [objc_getClass("LSApplicationWorkspace") defaultWorkspace];
        SEL sel = NSSelectorFromString(@"allInstalledApplications");
        if ([ws respondsToSelector:sel]) {
            NSArray *all = ((NSArray *(*)(id, SEL))objc_msgSend)(ws, sel);
            for (id p in all) {
                @try {
                    NSString *b = [p valueForKey:@"applicationIdentifier"], *n = [p valueForKey:@"localizedName"];
                    if (b.length && n.length) m[b] = n;
                } @catch (...) {}
            }
        }
    }
    gNames = m;
    return [m.allKeys sortedArrayUsingComparator:^NSComparisonResult(id a, id b) { return [m[a] caseInsensitiveCompare:m[b]]; }];
}

static UIWindowScene *EPFindScene(void) {
    UIApplication *app = UIApplication.sharedApplication;
    UIWindowScene *s = nil;
    if ([app respondsToSelector:@selector(windowSceneManager)]) {
        id mgr = [(SpringBoard *)app windowSceneManager];
        if ([mgr respondsToSelector:@selector(activeDisplayWindowScene)]) s = (UIWindowScene *)[mgr activeDisplayWindowScene];
    }
    if (!s) for (UIScene *c in app.connectedScenes) if ([c isKindOfClass:UIWindowScene.class]) { s = (UIWindowScene *)c; break; }
    return s;
}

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

@interface EPSheet : UIVisualEffectView
@property (nonatomic, strong) UILabel *titleL;
@property (nonatomic, strong) UIButton *doneB, *addB, *editB;
@property (nonatomic, strong) UISegmentedControl *seg;
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, assign) BOOL picking;
@end

@implementation EPSheet
- (instancetype)init {
    self = [super initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThickMaterial]];
    if (!self) return nil;
    self.layer.cornerRadius = 20;
    self.clipsToBounds = YES;
    _titleL = [UILabel new];
    _titleL.font = [UIFont boldSystemFontOfSize:17];
    _titleL.textAlignment = NSTextAlignmentCenter;
    _doneB = [UIButton buttonWithType:UIButtonTypeSystem];
    _addB = [UIButton buttonWithType:UIButtonTypeSystem];
    [_addB setTitle:@"+" forState:UIControlStateNormal];
    _addB.titleLabel.font = [UIFont systemFontOfSize:30];
    _editB = [UIButton buttonWithType:UIButtonTypeSystem];
    [_editB setTitle:@"Изм." forState:UIControlStateNormal];
    _seg = [[UISegmentedControl alloc] initWithItems:@[@"Слева", @"Справа", @"Обе"]];
    _slider = [UISlider new];
    _slider.minimumValue = 0.1;
    _slider.maximumValue = 0.9;
    _slider.minimumValueImage = [UIImage systemImageNamed:@"arrow.up"];
    _slider.maximumValueImage = [UIImage systemImageNamed:@"arrow.down"];
    _table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    _table.backgroundColor = UIColor.clearColor;
    for (UIView *v in @[_titleL, _doneB, _addB, _editB, _seg, _slider, _table]) [self.contentView addSubview:v];
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height, t = 52;
    _titleL.frame = CGRectMake(80, 8, w - 160, 40);
    _doneB.frame = CGRectMake(8, 8, 76, 40);
    _addB.frame = CGRectMake(w - 48, 8, 40, 40);
    _editB.frame = CGRectMake(w - 104, 8, 56, 40);
    if (!_picking) {
        _seg.frame = CGRectMake(12, t, w - 24, 32);
        _slider.frame = CGRectMake(16, t + 40, w - 32, 30);
        t += 78;
    }
    _table.frame = CGRectMake(0, t, w, h - t);
}
@end

@interface EPController : NSObject <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) EPWindow *window;
@property (nonatomic, strong) UIView *dimView;
@property (nonatomic, strong) UIVisualEffectView *panel;
@property (nonatomic, strong) EPSheet *sheet;
@property (nonatomic, strong) NSMutableArray<UIView *> *zones;
@property (nonatomic, assign) NSInteger openSide;
@property (nonatomic, assign) EPSide side;
@property (nonatomic, assign) CGFloat zoneHeight, zoneWidth, verticalPos, panelWidth, iconSize;
@property (nonatomic, assign) BOOL haptics, picking, moving;
@property (nonatomic, copy) NSArray<NSString *> *apps, *installed;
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

- (void)save {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:EP_SUITE];
    [d setObject:[self.apps componentsJoinedByString:@","] forKey:@"apps"];
    [d setInteger:self.side forKey:@"side"];
    [d setDouble:self.verticalPos forKey:@"verticalPos"];
}

- (void)start {
    if (self.window) return;
    [self loadPrefs];
    UIWindowScene *scene = EPFindScene();
    if (!scene) {
        if (++self.attempts < 40) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self start]; });
        return;
    }
    self.window = [[EPWindow alloc] initWithWindowScene:scene];
    self.window.windowLevel = 20000;
    self.window.backgroundColor = UIColor.clearColor;
    self.window.rootViewController = [EPRootViewController new];
    __weak EPController *w = self;
    int tok;
    notify_register_dispatch(EP_NOTIFY, &tok, dispatch_get_main_queue(), ^(int t) { [w reload]; });
    self.notifyToken = tok;
    notify_register_dispatch("com.apple.springboard.lockstate", &tok, dispatch_get_main_queue(), ^(int t) { [w lockChanged]; });
    self.lockToken = tok;
    self.window.hidden = NO;
    [self rebuild];
    EPLog("started");
}

- (void)lockChanged {
    uint64_t state = 0;
    notify_get_state(self.lockToken, &state);
    self.window.hidden = (state != 0);
    if (state != 0) { [self closeAnimated:NO]; self.sheet.hidden = YES; }
}

- (void)reload {
    [self loadPrefs];
    [self closeAnimated:NO];
    [self rebuild];
}

- (void)rebuild {
    UIView *root = self.window.rootViewController.view;
    for (UIView *v in [root.subviews copy]) if (v != self.sheet) [v removeFromSuperview];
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
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(zoneTap:)];
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(zoneMove:)];
        lp.minimumPressDuration = 0.45;
        [tap requireGestureRecognizerToFail:lp];
        [z addGestureRecognizer:pan];
        [z addGestureRecognizer:tap];
        [z addGestureRecognizer:lp];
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
    [self.panel addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(panelPan:)]];
    [root addSubview:self.panel];
    for (NSUInteger i = 0; i < self.apps.count; i++) {
        NSString *bid = self.apps[i];
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.tag = i;
        b.layer.cornerRadius = self.iconSize * 0.225;
        b.clipsToBounds = YES;
        UIImage *icon = EPIcon(bid, self.iconSize);
        if (icon) {
            [b setImage:icon forState:UIControlStateNormal];
            b.imageView.contentMode = UIViewContentModeScaleAspectFit;
            b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentFill;
            b.contentVerticalAlignment = UIControlContentVerticalAlignmentFill;
        } else {
            [b setTitle:[[EPName(bid) substringToIndex:1] uppercaseString] forState:UIControlStateNormal];
            b.backgroundColor = [UIColor systemGray3Color];
            b.titleLabel.font = [UIFont boldSystemFontOfSize:self.iconSize * 0.45];
        }
        [b addTarget:self action:@selector(appTapped:) forControlEvents:UIControlEventTouchUpInside];
        [self.panel.contentView addSubview:b];
    }
    UIButton *g = [UIButton buttonWithType:UIButtonTypeSystem];
    g.tag = self.apps.count;
    [g setImage:[UIImage systemImageNamed:@"gearshape.fill"] forState:UIControlStateNormal];
    g.tintColor = UIColor.secondaryLabelColor;
    [g addTarget:self action:@selector(openSheet) forControlEvents:UIControlEventTouchUpInside];
    [self.panel.contentView addSubview:g];
    if (self.sheet) [root bringSubviewToFront:self.sheet];
    [self layout];
}

- (CGRect)panelFrameForSide:(EPSide)side {
    CGRect bounds = self.window.rootViewController.view.bounds;
    CGFloat step = self.iconSize + 12;
    CGFloat h = MIN((self.apps.count + 1) * step + 12, bounds.size.height - 120);
    CGFloat y = MAX(60, MIN(bounds.size.height * self.verticalPos - h / 2, bounds.size.height - h - 40));
    CGFloat x = side == EPSideLeft ? 8 : bounds.size.width - self.panelWidth - 8;
    return CGRectMake(x, y, self.panelWidth, h);
}

- (void)layout {
    UIView *root = self.window.rootViewController.view;
    if (!root || !self.panel) return;
    CGRect b = root.bounds;
    self.dimView.frame = b;
    if (self.sheet) self.sheet.frame = CGRectMake(14, 70, b.size.width - 28, b.size.height - 140);
    for (UIView *z in self.zones) {
        CGFloat h = MIN(self.zoneHeight, b.size.height - 80);
        CGFloat y = MAX(40, MIN(b.size.height * self.verticalPos - h / 2, b.size.height - h - 40));
        z.frame = CGRectMake(z.tag == EPSideLeft ? 0 : b.size.width - self.zoneWidth, y, self.zoneWidth, h);
        UIView *hd = [z viewWithTag:999];
        CGFloat hh = MIN(70, h);
        hd.frame = CGRectMake(z.tag == EPSideLeft ? 2 : self.zoneWidth - 6, (h - hh) / 2, 4, hh);
    }
    EPSide s = self.openSide >= 0 ? (EPSide)self.openSide : (self.side == EPSideBoth ? EPSideRight : self.side);
    self.panel.transform = CGAffineTransformIdentity;
    self.panel.frame = [self panelFrameForSide:s];
    CGFloat step = self.iconSize + 12;
    for (UIView *v in self.panel.contentView.subviews)
        v.frame = CGRectMake((self.panelWidth - self.iconSize) / 2, 12 + v.tag * step, self.iconSize, self.iconSize);
    if (self.openSide < 0) self.panel.transform = [self closedTransformForSide:s];
}

- (CGAffineTransform)closedTransformForSide:(EPSide)side {
    CGFloat d = self.panelWidth + 20;
    return CGAffineTransformMakeTranslation(side == EPSideLeft ? -d : d, 0);
}

- (void)zonePan:(UIPanGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateChanged || self.moving) return;
    EPSide side = (EPSide)g.view.tag;
    CGPoint t = [g translationInView:g.view];
    CGFloat inward = side == EPSideLeft ? t.x : -t.x;
    if (inward > 16 && self.openSide < 0) {
        g.enabled = NO; g.enabled = YES;
        [self openSide:side];
    }
}

- (void)zoneTap:(UITapGestureRecognizer *)g {
    if (self.openSide < 0 && !self.moving) [self openSide:(EPSide)g.view.tag];
}

- (void)zoneMove:(UILongPressGestureRecognizer *)g {
    UIView *root = self.window.rootViewController.view;
    if (g.state == UIGestureRecognizerStateBegan) {
        self.moving = YES;
        if (self.haptics) [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    } else if (g.state == UIGestureRecognizerStateChanged) {
        self.verticalPos = MIN(0.9, MAX(0.1, [g locationInView:root].y / root.bounds.size.height));
        [self layout];
    } else if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled || g.state == UIGestureRecognizerStateFailed) {
        self.moving = NO;
        [self save];
    }
}

- (void)panelPan:(UIPanGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateChanged || self.openSide < 0) return;
    CGFloat tx = [g translationInView:g.view].x;
    if ((self.openSide == EPSideLeft ? -tx : tx) > 30) {
        g.enabled = NO; g.enabled = YES;
        [self closeAnimated:YES];
    }
}

- (void)dimTapped { [self closeAnimated:YES]; }

- (void)appTapped:(UIButton *)b {
    if ((NSUInteger)b.tag >= self.apps.count) return;
    NSString *bid = self.apps[b.tag];
    [self closeAnimated:YES];
    SpringBoard *sb = (SpringBoard *)UIApplication.sharedApplication;
    if ([sb respondsToSelector:@selector(launchApplicationWithIdentifier:suspended:)]) [sb launchApplicationWithIdentifier:bid suspended:NO];
    else [[objc_getClass("LSApplicationWorkspace") defaultWorkspace] openApplicationWithBundleID:bid];
}

- (void)openSide:(EPSide)side {
    if (self.haptics) [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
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
    void (^anim)(void) = ^{ self.panel.transform = [self closedTransformForSide:side]; self.dimView.alpha = 0; };
    void (^done)(BOOL) = ^(BOOL f) { if (self.openSide < 0) { self.panel.hidden = YES; self.dimView.hidden = YES; } };
    if (animated) [UIView animateWithDuration:0.22 animations:anim completion:done];
    else { anim(); done(YES); }
}

- (void)openSheet {
    [self closeAnimated:NO];
    if (!self.sheet) {
        EPSheet *s = [EPSheet new];
        self.sheet = s;
        s.table.dataSource = self;
        s.table.delegate = self;
        [s.doneB addTarget:self action:@selector(sheetDone) forControlEvents:UIControlEventTouchUpInside];
        [s.addB addTarget:self action:@selector(sheetAdd) forControlEvents:UIControlEventTouchUpInside];
        [s.editB addTarget:self action:@selector(sheetEdit) forControlEvents:UIControlEventTouchUpInside];
        [s.seg addTarget:self action:@selector(segChanged:) forControlEvents:UIControlEventValueChanged];
        [s.slider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
        [s.slider addTarget:self action:@selector(sliderEnded) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [self.window.rootViewController.view addSubview:s];
    }
    self.picking = NO;
    self.sheet.hidden = NO;
    [self.window.rootViewController.view bringSubviewToFront:self.sheet];
    [self refreshSheet];
    [self layout];
}

- (void)refreshSheet {
    EPSheet *s = self.sheet;
    s.picking = self.picking;
    s.titleL.text = self.picking ? @"Добавить приложение" : @"Стопка";
    [s.doneB setTitle:self.picking ? @"Назад" : @"Готово" forState:UIControlStateNormal];
    s.addB.hidden = s.editB.hidden = s.seg.hidden = s.slider.hidden = self.picking;
    s.seg.selectedSegmentIndex = self.side;
    s.slider.value = self.verticalPos;
    if (self.picking && !self.installed) self.installed = EPInstalled();
    [s.table setEditing:NO animated:NO];
    [s.editB setTitle:@"Изм." forState:UIControlStateNormal];
    [s.table reloadData];
    [s setNeedsLayout];
}

- (void)sheetDone {
    if (self.picking) { self.picking = NO; [self refreshSheet]; }
    else { [self.sheet.table setEditing:NO animated:NO]; self.sheet.hidden = YES; }
}

- (void)sheetAdd {
    self.picking = YES;
    [self refreshSheet];
    if ([self.sheet.table numberOfRowsInSection:0] > 0) [self.sheet.table scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0] atScrollPosition:UITableViewScrollPositionTop animated:NO];
}

- (void)sheetEdit {
    UITableView *t = self.sheet.table;
    [t setEditing:!t.editing animated:YES];
    [self.sheet.editB setTitle:t.editing ? @"Ок" : @"Изм." forState:UIControlStateNormal];
}

- (void)segChanged:(UISegmentedControl *)s {
    self.side = (EPSide)s.selectedSegmentIndex;
    [self save];
    [self rebuild];
}

- (void)sliderChanged:(UISlider *)s {
    self.verticalPos = s.value;
    [self layout];
}

- (void)sliderEnded { [self save]; }

- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s {
    return self.picking ? self.installed.count : self.apps.count;
}

- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)i {
    NSString *bid = self.picking ? self.installed[i.row] : self.apps[i.row];
    UITableViewCell *c = [t dequeueReusableCellWithIdentifier:@"c"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"c"];
    c.backgroundColor = UIColor.clearColor;
    c.textLabel.text = EPName(bid);
    c.detailTextLabel.text = bid;
    c.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    c.imageView.image = EPIcon(bid, 36);
    c.imageView.layer.cornerRadius = 8;
    c.imageView.clipsToBounds = YES;
    c.accessoryType = (self.picking && [self.apps containsObject:bid]) ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return c;
}

- (BOOL)tableView:(UITableView *)t canEditRowAtIndexPath:(NSIndexPath *)i { return !self.picking; }
- (BOOL)tableView:(UITableView *)t canMoveRowAtIndexPath:(NSIndexPath *)i { return !self.picking; }
- (UITableViewCellEditingStyle)tableView:(UITableView *)t editingStyleForRowAtIndexPath:(NSIndexPath *)i { return self.picking ? UITableViewCellEditingStyleNone : UITableViewCellEditingStyleDelete; }

- (void)tableView:(UITableView *)t commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)i {
    if (style != UITableViewCellEditingStyleDelete || self.picking) return;
    NSMutableArray *m = [self.apps mutableCopy];
    [m removeObjectAtIndex:i.row];
    self.apps = m;
    [t deleteRowsAtIndexPaths:@[i] withRowAnimation:UITableViewRowAnimationLeft];
    [self save];
    [self rebuild];
}

- (void)tableView:(UITableView *)t moveRowAtIndexPath:(NSIndexPath *)a toIndexPath:(NSIndexPath *)b {
    NSMutableArray *m = [self.apps mutableCopy];
    NSString *x = m[a.row];
    [m removeObjectAtIndex:a.row];
    [m insertObject:x atIndex:b.row];
    self.apps = m;
    [self save];
    [self rebuild];
}

- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)i {
    [t deselectRowAtIndexPath:i animated:YES];
    if (!self.picking) return;
    NSString *bid = self.installed[i.row];
    if (![self.apps containsObject:bid]) {
        self.apps = [self.apps arrayByAddingObject:bid];
        [self save];
        [self rebuild];
    }
    self.picking = NO;
    [self refreshSheet];
}

@end

%hook SpringBoard
- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [[EPController shared] start]; });
}
%end

%ctor {
    if (access(EP_OFF_FILE, F_OK) == 0) return;
    int fails = 0;
    FILE *f = fopen(EP_GUARD_FILE, "r");
    if (f) { if (fscanf(f, "%d", &fails) != 1) fails = 1; fclose(f); }
    if (fails >= 3) {
        unlink(EP_GUARD_FILE);
        close(open(EP_OFF_FILE, O_CREAT | O_WRONLY, 0644));
        return;
    }
    f = fopen(EP_GUARD_FILE, "w");
    if (f) { fprintf(f, "%d", fails + 1); fclose(f); }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ unlink(EP_GUARD_FILE); });
    %init;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [[EPController shared] start]; });
}
