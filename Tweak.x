// EdgePanel: боковая панель приложений. iOS 18 rootless, Theos.
// Настройки (домен com.ilya.edgepanel) описываются в Root.plist; высота полоски по умолчанию 72.
// Аварийное отключение: файл EP_OFF_FILE (создаётся сам после 3 неудачных стартов).

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>
#import <os/log.h>
#include <unistd.h>
#include <fcntl.h>
#include <stdio.h>

#define EP_OFF_FILE "/var/mobile/Library/Caches/ep_off"
#define EP_GUARD_FILE "/var/mobile/Library/Caches/ep_loading"
#define EPLog(fmt, ...) os_log(OS_LOG_DEFAULT, "[EdgePanel] " fmt, ##__VA_ARGS__)
#define EP_SUITE @"com.ilya.edgepanel"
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

#define EP_LEVEL (UIWindowLevelNormal + 100) // ниже статус-бара и баннеров; если окно не видно, поднять значение
static NSArray<NSDictionary *> *gApps; // кэш списка [{id,name}], без иконок
static NSCache *gIcons;                // кэш иконок "bid@size@стиль", лимит 45 штук
static NSCache *EPIcons(void) { static dispatch_once_t t; dispatch_once(&t, ^{ gIcons = [NSCache new]; gIcons.countLimit = 45; }); return gIcons; }
static NSArray *EPSplit(NSString *s) {
    NSMutableArray *a = [NSMutableArray array];
    for (NSString *p in [s componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@", \n;"]]) if (p.length) [a addObject:p];
    return a;
}
static void EPHaptic(UIImpactFeedbackStyle st) { [[[UIImpactFeedbackGenerator alloc] initWithStyle:st] impactOccurred]; }
static void EPStyle(UIVisualEffectView *v, CGFloat r) { // общий стиль: скругление continuous + обводка 0.5pt white 12%
    v.clipsToBounds = YES; v.layer.cornerRadius = r; v.layer.cornerCurve = kCACornerCurveContinuous;
    v.layer.borderWidth = 0.5; v.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.12].CGColor;
}
static UILabel *EPCaption(NSString *t, CGFloat sz) {
    UILabel *l = [UILabel new]; l.text = t; l.font = [UIFont systemFontOfSize:sz weight:UIFontWeightMedium]; l.textColor = UIColor.secondaryLabelColor; return l;
}
static NSString *EPName(NSString *bid) {
    for (NSDictionary *d in gApps) if ([d[@"id"] isEqualToString:bid]) return d[@"name"];
    id a = [[objc_getClass("SBApplicationController") sharedInstance] applicationWithBundleIdentifier:bid];
    NSString *n = [a respondsToSelector:@selector(displayName)] ? [a displayName] : nil;
    return n.length ? n : bid;
}
static UIUserInterfaceStyle gStyle; // эффективный стиль (тема твика или системный)
static UIImage *EPIcon(NSString *bid, CGFloat sz) {
    UIUserInterfaceStyle st = gStyle ?: UIScreen.mainScreen.traitCollection.userInterfaceStyle;
    NSString *key = [NSString stringWithFormat:@"%@@%d@%d", bid, (int)sz, (int)st];
    UIImage *i = [EPIcons() objectForKey:key];
    if (i) return i;
    if (![UIImage respondsToSelector:@selector(_applicationIconImageForBundleIdentifier:format:scale:)]) return nil;
    __block UIImage *raw = nil;
    UITraitCollection *tc = gStyle ? [UITraitCollection traitCollectionWithUserInterfaceStyle:st] : UIScreen.mainScreen.traitCollection;
    [tc performAsCurrentTraitCollection:^{ raw = [UIImage _applicationIconImageForBundleIdentifier:bid format:2 scale:UIScreen.mainScreen.scale]; }];
    if (!raw) return nil;
    i = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(sz, sz)] imageWithActions:^(UIGraphicsImageRendererContext *c) { [raw drawInRect:CGRectMake(0, 0, sz, sz)]; }];
    [EPIcons() setObject:i forKey:key];
    return i;
}
// Модель иконок SpringBoard (nil, если API недоступно)
static id EPIconModel(void) {
    Class cls = objc_getClass("SBIconController");
    if (![cls respondsToSelector:@selector(sharedInstance)]) return nil;
    id ic = ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedInstance));
    for (NSString *name in @[@"model", @"iconModel"]) {
        SEL sel = NSSelectorFromString(name);
        if ([ic respondsToSelector:sel]) return ((id (*)(id, SEL))objc_msgSend)(ic, sel);
    }
    return nil;
}
// Есть ли видимая иконка; если проверить нечем, считаем что есть
static BOOL EPHasIcon(id model, NSString *bid) {
    SEL get = NSSelectorFromString(@"applicationIconForBundleIdentifier:");
    if (![model respondsToSelector:get]) return YES;
    id icon = ((id (*)(id, SEL, id))objc_msgSend)(model, get, bid);
    if (!icon) return NO;
    SEL vis = NSSelectorFromString(@"isIconVisible:");
    if (![model respondsToSelector:vis]) return YES;
    return ((BOOL (*)(id, SEL, id))objc_msgSend)(model, vis, icon);
}
// Список приложений: сбор в фоне через LaunchServices, проверка иконок SpringBoard в main
static void EPRefreshApps(void (^done)(void)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray *bad = @[@"AAUI", @"AirPlay", @"AirDrop", @"Setup", @"Spotlight", @"PreBoard",
                         @"WebSheet", @"Previews", @"PreviewShell", @"Continuity", @"Diagnosis", @"Feedback", @"FieldTest"];
        NSMutableArray *out = [NSMutableArray array];
        id ws = [objc_getClass("LSApplicationWorkspace") defaultWorkspace];
        SEL sel = NSSelectorFromString(@"allInstalledApplications");
        NSArray *all = [ws respondsToSelector:sel] ? ((NSArray *(*)(id, SEL))objc_msgSend)(ws, sel) : @[];
        for (id p in all) {
            @try {
                NSString *b = [p valueForKey:@"applicationIdentifier"], *n = [p valueForKey:@"localizedName"];
                NSArray *tags = [p respondsToSelector:NSSelectorFromString(@"appTags")] ? [p valueForKey:@"appTags"] : nil;
                if (!b.length || !n.length || [tags containsObject:@"hidden"]) continue;
                BOOL skip = NO;
                for (NSString *k in bad) if ([b rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) { skip = YES; break; }
                if (!skip) [out addObject:@{@"id": b, @"name": n}];
            } @catch (...) {}
        }
        [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]]; }];
        dispatch_async(dispatch_get_main_queue(), ^{
            id ctl = [objc_getClass("SBApplicationController") sharedInstance];
            id model = EPIconModel();
            NSMutableArray *known = [NSMutableArray array], *shown = [NSMutableArray array];
            for (NSDictionary *d in out) {
                if (![ctl applicationWithBundleIdentifier:d[@"id"]]) continue;
                [known addObject:d];
                if (EPHasIcon(model, d[@"id"])) [shown addObject:d];
            }
            gApps = [(shown.count ? shown : known) copy]; // пустой результат = модель ещё не готова
            if (done) done();
        });
    });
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

// Ландшафт по любому из источников: SpringBoard, сцена окна, размер экрана
static BOOL EPTrimLandscape(void) {
    UIApplication *app = UIApplication.sharedApplication;
    SEL s = NSSelectorFromString(@"activeInterfaceOrientation");
    if ([app respondsToSelector:s] && UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)((NSInteger (*)(id, SEL))objc_msgSend)(app, s))) return YES;
    UIWindowScene *ws = EPFindScene();
    if (ws && UIInterfaceOrientationIsLandscape(ws.interfaceOrientation)) return YES;
    CGSize b = UIScreen.mainScreen.bounds.size;
    return b.width > b.height;
}

@interface EPWindow : UIWindow
@end
@implementation EPWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self || hit == self.rootViewController.view) return nil; // пропускаем касания мимо наших вью
    return hit;
}
@end

@interface EPCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *icon, *badge;
@property (nonatomic, strong) UILabel *name;
- (void)setBid:(NSString *)bid name:(NSString *)n side:(CGFloat)s mode:(NSInteger)m; // mode: 0 нет, 1 "–", 2 "+", 3 уже добавлено
@end
@implementation EPCell { CGFloat _s; }
- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f];
    _icon = [UIImageView new]; _icon.clipsToBounds = YES; _icon.layer.cornerCurve = kCACornerCurveContinuous;
    _name = [UILabel new]; _name.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular]; // SF Pro Text Regular 11
    _name.textAlignment = NSTextAlignmentCenter; _name.numberOfLines = 1; _name.lineBreakMode = NSLineBreakByTruncatingTail; _name.textColor = UIColor.labelColor;
    _badge = [UIImageView new]; _badge.layer.cornerRadius = 10; _badge.clipsToBounds = YES; _badge.contentMode = UIViewContentModeCenter; _badge.tintColor = UIColor.whiteColor;
    for (UIView *v in @[_icon, _name, _badge]) [self.contentView addSubview:v];
    return self;
}
- (void)setBid:(NSString *)bid name:(NSString *)n side:(CGFloat)s mode:(NSInteger)m {
    _s = s;
    UIImage *i = EPIcon(bid, s);
    self.icon.image = i; self.icon.backgroundColor = i ? UIColor.clearColor : UIColor.systemGray4Color; self.icon.layer.cornerRadius = s * 0.225;
    self.name.text = n;
    self.badge.hidden = (m == 0 || m == 3);
    UIImageSymbolConfiguration *c = [UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightBold];
    self.badge.image = [UIImage systemImageNamed:(m == 1 ? @"minus" : @"plus") withConfiguration:c];
    self.badge.backgroundColor = m == 1 ? UIColor.systemRedColor : UIColor.systemBlueColor; // белые символы без обводки
    self.contentView.alpha = m == 3 ? 0.4 : 1; // уже добавленные полупрозрачные
    [self setNeedsLayout];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    _icon.frame = CGRectMake((w - _s) / 2, 0, _s, _s);
    _name.frame = CGRectMake(0, _s + 4, w, 14);
    _badge.frame = CGRectMake(CGRectGetMinX(_icon.frame) - 6, -6, 20, 20);
}
@end

@interface EPRootViewController : UIViewController
@end

@interface EPController : NSObject <UICollectionViewDataSource, UICollectionViewDelegate, UITextFieldDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, strong) EPWindow *window;
@property (nonatomic, strong) UIView *dim, *capShadow, *hit;
@property (nonatomic, strong) UIView *capsule;
@property (nonatomic, strong) UIVisualEffectView *panel, *card;
@property (nonatomic, strong) UICollectionView *pinned, *grid;
@property (nonatomic, strong) UISearchTextField *search;
@property (nonatomic, strong) UILabel *cardOtherCap;
@property (nonatomic, strong) UIButton *editB, *gridB;
@property (nonatomic, assign) EPSide side;
@property (nonatomic, assign) CGFloat verticalPos, stripH, stripW, stripA;
@property (nonatomic, assign) NSInteger theme, attempts;
@property (nonatomic, assign) BOOL enabled, opened, closing, editing, cardOn, dragging, reordering, asleep, landscape;
@property (nonatomic, copy) NSArray<NSString *> *apps;
@property (nonatomic, copy) NSArray<NSDictionary *> *items;
@property (nonatomic, assign) int tokLock, tokBlank;
+ (instancetype)shared;
- (void)start;
- (void)layout;
- (void)styleChanged;
- (void)unloadPanel;
- (void)rotateToSize:(CGSize)size coordinator:(id<UIViewControllerTransitionCoordinator>)co;
@end

@implementation EPRootViewController
- (void)loadView { UIView *v = [UIView new]; v.backgroundColor = UIColor.clearColor; self.view = v; }
- (void)viewDidLayoutSubviews { [super viewDidLayoutSubviews]; [[EPController shared] layout]; }
- (void)traitCollectionDidChange:(UITraitCollection *)prev {
    [super traitCollectionDidChange:prev];
    if (prev.userInterfaceStyle != self.traitCollection.userInterfaceStyle) [[EPController shared] styleChanged];
}
// поворот: без анимаций, портретные координаты выставляются пока панель скрыта
- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)c {
    [super viewWillTransitionToSize:size withTransitionCoordinator:c];
    [[EPController shared] rotateToSize:size coordinator:c];
}
@end

static __weak UIWindow *gPrevKey; // окно SpringBoard, бывшее ключевым до открытия клавиатуры

@implementation EPController
+ (instancetype)shared { static EPController *c; static dispatch_once_t t; dispatch_once(&t, ^{ c = [EPController new]; }); return c; }
- (UIView *)root { return self.window.rootViewController.view; }

- (void)loadPrefs {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:EP_SUITE]; // домен com.ilya.edgepanel (= /var/jb/var/mobile/Library/Preferences/com.ilya.edgepanel.plist)
    id v;
    v = [d objectForKey:@"enabled"]; self.enabled = v ? [v boolValue] : YES;
    self.theme = [[d objectForKey:@"theme"] integerValue];
    v = [d objectForKey:@"side"]; self.side = (v && [v integerValue] == EPSideLeft) ? EPSideLeft : EPSideRight;
    v = [d objectForKey:@"verticalPos"]; self.verticalPos = v ? MIN(1, MAX(0, [v doubleValue])) : 0.5;
    self.apps = EPSplit([d stringForKey:@"apps"] ?: @"com.apple.mobilesafari,com.apple.camera,com.apple.mobilenotes,com.apple.calculator,com.apple.MobileSMS");
    v = [d objectForKey:@"stripHeight"]; self.stripH = v ? MIN(140, MAX(40, [v doubleValue])) : 68;
    v = [d objectForKey:@"stripWidth"]; self.stripW = v ? MIN(14, MAX(4, [v doubleValue])) : 4.5;
    v = [d objectForKey:@"stripAlpha"]; self.stripA = v ? MIN(1, MAX(0.2, [v doubleValue])) : 0.55;
}
- (void)save {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:EP_SUITE];
    [d setObject:[self.apps componentsJoinedByString:@","] forKey:@"apps"];
    [d setInteger:self.side forKey:@"side"];
    [d setDouble:self.verticalPos forKey:@"verticalPos"];
}
- (void)applyTheme { // 0 авто (реальный стиль экрана), 1 светлая, 2 тёмная
    UIUserInterfaceStyle st = self.theme == 1 ? UIUserInterfaceStyleLight : self.theme == 2 ? UIUserInterfaceStyleDark : UIScreen.mainScreen.traitCollection.userInterfaceStyle;
    gStyle = st;
    self.window.overrideUserInterfaceStyle = st;
}

- (void)start {
    if (self.window) return;
    [self loadPrefs];
    UIWindowScene *scene = EPFindScene();
    if (!scene) { if (++self.attempts < 40) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self start]; }); return; }
    self.window = [[EPWindow alloc] initWithWindowScene:scene];
    self.window.windowLevel = EP_LEVEL;
    self.window.backgroundColor = UIColor.clearColor;
    self.window.rootViewController = [EPRootViewController new];
    [self observe];
    self.window.hidden = NO;
    [self build];
    [self applyState];
}

// Подписки: блокировка, установка/удаление, ориентация, память (только события, без таймеров)
- (void)observe {
    __weak EPController *w = self; int t;
    notify_register_dispatch(EP_NOTIFY, &t, dispatch_get_main_queue(), ^(int x) { [w reload]; });
    notify_register_dispatch("com.apple.springboard.lockstate", &t, dispatch_get_main_queue(), ^(int x) { [w sleepCheck]; }); self.tokLock = t;
    notify_register_dispatch("com.apple.springboard.hasBlankedScreen", &t, dispatch_get_main_queue(), ^(int x) { [w sleepCheck]; }); self.tokBlank = t;
    void (^changed)(int) = ^(int x) { [w appsChanged]; };
    notify_register_dispatch("com.apple.mobile.application_installed", &t, dispatch_get_main_queue(), changed);
    notify_register_dispatch("com.apple.mobile.application_uninstalled", &t, dispatch_get_main_queue(), changed);
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter; NSOperationQueue *q = NSOperationQueue.mainQueue;
    [UIDevice.currentDevice beginGeneratingDeviceOrientationNotifications];
    void (^oc)(NSNotification *) = ^(NSNotification *n) { [w orientationChanged]; };
    for (NSString *name in @[@"SBActiveInterfaceOrientationDidChangeNotification", UIApplicationDidChangeStatusBarOrientationNotification, UIDeviceOrientationDidChangeNotification])
        [nc addObserverForName:name object:nil queue:q usingBlock:oc];
    [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:q usingBlock:^(NSNotification *n) { [EPIcons() removeAllObjects]; gApps = nil; }];
}
- (void)sleepCheck { // экран погас или устройство заблокировано: UI полностью спит
    uint64_t l = 0, b = 0;
    notify_get_state(self.tokLock, &l); notify_get_state(self.tokBlank, &b);
    self.asleep = (l != 0 || b != 0);
    [self applyState];
}
- (void)applyState {
    BOOL vis = self.enabled && !self.asleep && !self.landscape;
    self.window.hidden = !vis;
    if (!vis) [self collapseNow];
}
- (void)pruneApps { // убираем из панели удалённые приложения
    if (!gApps.count) return; // список не получен: ничего не трогаем
    id ctl = [objc_getClass("SBApplicationController") sharedInstance];
    if (!ctl) return;
    NSMutableArray *m = [NSMutableArray array];
    for (NSString *b in self.apps) if ([ctl applicationWithBundleIdentifier:b]) [m addObject:b];
    if (m.count == self.apps.count) return;
    self.apps = m; [self save];
}
- (void)appsChanged { // задержка 1 c: SpringBoard успевает зарегистрировать иконку
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [EPIcons() removeAllObjects];
        EPRefreshApps(^{
            [self pruneApps];
            [self.pinned reloadData]; [self resizePanel];
            if (self.cardOn) { [self refreshItems]; [self.grid reloadData]; }
        });
    });
}
- (void)reload { // изменение настроек из Preferences, без респринга
    [self loadPrefs]; [self applyTheme]; [self applyState]; [self collapseNow];
    [self refreshPanel];
    [UIView animateWithDuration:0.3 animations:^{ [self layout]; }];
}

- (void)build {
    UIView *root = [self root];
    self.dim = [[UIView alloc] initWithFrame:root.bounds];
    self.dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.dim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.12]; self.dim.alpha = 0; self.dim.hidden = YES;
    [self.dim addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dimTapped)]];
    [self.dim addGestureRecognizer:[self backPan]];
    [root addSubview:self.dim];
    self.capShadow = [UIView new];
    self.capShadow.userInteractionEnabled = NO;
    self.capShadow.layer.shadowColor = UIColor.blackColor.CGColor; self.capShadow.layer.shadowOpacity = 0.12;
    self.capShadow.layer.shadowOffset = CGSizeMake(0, 1); self.capShadow.layer.shadowRadius = 2;
    [root addSubview:self.capShadow];
    self.capsule = [UIView new]; // лёгкий вью без блюра: нулевая нагрузка на GPU в покое
    self.capsule.backgroundColor = [UIColor.labelColor colorWithAlphaComponent:0.32]; // динамический цвет сам адаптируется к теме
    self.capsule.layer.cornerCurve = kCACornerCurveContinuous; self.capsule.clipsToBounds = YES; self.capsule.userInteractionEnabled = NO;
    [root addSubview:self.capsule];
    self.hit = [UIView new]; self.hit.backgroundColor = UIColor.clearColor;
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(capDrag:)];
    lp.minimumPressDuration = 0.35;
    UITapGestureRecognizer *tp = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(capTap)];
    [tp requireGestureRecognizerToFail:lp];
    for (UIGestureRecognizer *g in @[lp, tp, [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(capPan:)]]) [self.hit addGestureRecognizer:g];
    [root addSubview:self.hit];
    [self applyTheme]; [self layout];
}

// ---- геометрия (iPhone 11: 414x896, safe top 48 / bottom 34) ----
- (CGRect)hitFrame { // 24 pt вдоль края экрана, по вертикали в пределах Safe Area
    CGSize b = [self root].bounds.size; UIEdgeInsets s = self.window.safeAreaInsets; CGFloat H = self.stripH + 24;
    CGFloat top = s.top + 8, usable = (b.height - s.bottom - 8) - top - H;
    CGFloat y = top + MIN(1, MAX(0, self.verticalPos)) * usable;
    return CGRectMake(self.side == EPSideLeft ? 0 : b.width - 24, y, 24, H);
}
- (CGRect)capsuleFrame { // тонкий язычок, отступ 2 pt от кромки
    CGSize b = [self root].bounds.size; CGRect h = [self hitFrame];
    return CGRectMake(self.side == EPSideLeft ? 2 : b.width - 2 - self.stripW, h.origin.y + 12, self.stripW, self.stripH);
}
- (CGRect)edgeFrame { // стартовый/конечный кадр панели: 6x72 прямо у кромки в точке индикатора
    CGSize b = [self root].bounds.size; CGRect c = [self capsuleFrame];
    return CGRectMake(self.side == EPSideLeft ? 0 : b.width - 6, CGRectGetMidY(c) - 36, 6, 72);
}
- (void)layoutCapsule {
    if (self.dragging) return;
    CGRect f = [self capsuleFrame], h = [self hitFrame];
    [UIView performWithoutAnimation:^{ // полоска никогда не анимирует перемещение при перестроениях SpringBoard
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        self.hit.frame = h;
        self.capsule.transform = self.capShadow.transform = CGAffineTransformIdentity;
        self.capShadow.frame = self.capsule.frame = f;
        self.capsule.layer.cornerRadius = f.size.width / 2.0;
        self.capShadow.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.capShadow.bounds cornerRadius:f.size.width / 2.0].CGPath;
        [CATransaction commit];
    }];
    if (!self.opened && !self.closing) self.capsule.alpha = self.capShadow.alpha = self.stripA;
}
- (CGFloat)panelHeight {
    CGSize b = [self root].bounds.size; UIEdgeInsets s = self.window.safeAreaInsets;
    CGFloat avail = b.height - s.top - s.bottom - 24;
    return MIN(avail, 10 + MAX(1, self.apps.count) * 80 + 52); // отступ + иконки + нижние кнопки
}
- (CGRect)panelFrame {
    CGSize b = [self root].bounds.size; UIEdgeInsets s = self.window.safeAreaInsets;
    CGFloat w = 86, h = [self panelHeight], cy = CGRectGetMidY([self capsuleFrame]);
    CGFloat y = MAX(s.top + 12, MIN(cy - h / 2, b.height - s.bottom - 12 - h));
    CGFloat x = self.side == EPSideLeft ? s.left + 12 : b.width - s.right - 12 - w;
    return CGRectMake(x, y, w, h);
}
- (CGRect)cardFrame { // рядом с панелью, не перекрывая её, отступ 16 pt от края экрана
    CGSize b = [self root].bounds.size; UIEdgeInsets s = self.window.safeAreaInsets; CGRect p = [self panelFrame];
    CGFloat avail = b.height - s.top - s.bottom - 24, h = MIN(avail, 560);
    CGFloat x = self.side == EPSideLeft ? CGRectGetMaxX(p) + 8 : 16;
    CGFloat w = self.side == EPSideLeft ? b.width - 16 - x : CGRectGetMinX(p) - 8 - 16;
    CGFloat y = MAX(s.top + 12, MIN(CGRectGetMidY(p) - h / 2, b.height - s.bottom - 12 - h));
    return CGRectMake(x, y, w, h);
}
- (void)layout {
    UIView *root = [self root]; if (!root || !self.capsule) return;
    if ([self isLandscapeNow]) { if (!self.landscape) [self enterLandscape]; return; }
    if (self.landscape) { [self leaveLandscape]; return; }
    [self layoutCapsule];
    if (self.opened) { self.panel.frame = [self panelFrame]; [self layoutPanelContents]; }
    if (self.cardOn) [self layoutCard];
}

// ---- поворот ----
- (void)enterLandscape {
    self.landscape = YES;
    [self collapseNow];
    self.window.hidden = YES;
}
- (void)rotateToSize:(CGSize)size coordinator:(id<UIViewControllerTransitionCoordinator>)co {
    if (size.width > size.height) { [self enterLandscape]; return; }
    if (self.landscape) [self leaveLandscape];
}

// ---- капсула: жесты ----
- (void)capTap { [self openPanel]; }
- (void)capPan:(UIPanGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateChanged || self.dragging) return;
    CGFloat tx = [g translationInView:g.view].x;
    if ((self.side == EPSideLeft ? tx : -tx) > 16) { g.enabled = NO; g.enabled = YES; [self openPanel]; }
}
- (void)capDrag:(UILongPressGestureRecognizer *)g {
    UIView *root = [self root]; CGPoint p = [g locationInView:root];
    CGSize b = root.bounds.size; UIEdgeInsets s = self.window.safeAreaInsets; CGFloat H = self.stripH + 24;
    if (g.state == UIGestureRecognizerStateBegan) {
        self.dragging = YES; EPHaptic(UIImpactFeedbackStyleMedium);
        [UIView animateWithDuration:0.2 delay:0 usingSpringWithDamping:0.7 initialSpringVelocity:0 options:0 animations:^{
            self.capsule.transform = self.capShadow.transform = CGAffineTransformMakeScale(1.6, 1.12);
            self.capsule.alpha = self.capShadow.alpha = 0.9; // при удержании ярче
        } completion:nil];
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGFloat cx = MIN(b.width - 12, MAX(12, p.x)), cy = MIN(b.height - s.bottom - 8 - H / 2, MAX(s.top + 8 + H / 2, p.y));
        self.hit.center = self.capsule.center = self.capShadow.center = CGPointMake(cx, cy);
    } else {
        CGPoint c = self.hit.center;
        self.side = c.x < b.width / 2 ? EPSideLeft : EPSideRight;
        CGFloat top = s.top + 8, usable = (b.height - s.bottom - 8) - top - H;
        self.verticalPos = MIN(1, MAX(0, (c.y - H / 2 - top) / usable));
        self.dragging = NO; [self save];
        [UIView animateWithDuration:0.3 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0.3 options:0 animations:^{
            CGRect f = [self capsuleFrame]; CGPoint c = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
            self.capsule.transform = self.capShadow.transform = CGAffineTransformIdentity;
            self.capsule.center = self.capShadow.center = c;
            self.hit.center = CGPointMake(CGRectGetMidX([self hitFrame]), CGRectGetMidY([self hitFrame]));
            self.capsule.alpha = self.capShadow.alpha = self.stripA;
        } completion:^(BOOL x) { [self layoutCapsule]; }];
    }
}

// ---- панель ----
- (void)buildPanel {
    if (self.panel) return;
    self.panel = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
    EPStyle(self.panel, 24); self.panel.hidden = YES;
    UICollectionViewFlowLayout *pl = [UICollectionViewFlowLayout new];
    pl.itemSize = CGSizeMake(70, 74); pl.minimumLineSpacing = 6; pl.sectionInset = UIEdgeInsetsMake(4, 8, 4, 8);
    self.pinned = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:pl];
    self.pinned.backgroundColor = UIColor.clearColor; self.pinned.showsVerticalScrollIndicator = NO;
    self.pinned.dataSource = self; self.pinned.delegate = self;
    [self.pinned registerClass:EPCell.class forCellWithReuseIdentifier:@"c"];
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(reorder:)];
    lp.minimumPressDuration = 0.25;
    [self.pinned addGestureRecognizer:lp];
    self.editB = [UIButton buttonWithType:UIButtonTypeSystem]; self.editB.clipsToBounds = YES;
    [self.editB addTarget:self action:@selector(toggleEdit) forControlEvents:UIControlEventTouchUpInside];
    self.gridB = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.gridB setImage:[UIImage systemImageNamed:@"square.grid.2x2" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold]] forState:UIControlStateNormal];
    [self.gridB addTarget:self action:@selector(toggleCard) forControlEvents:UIControlEventTouchUpInside];
    for (UIView *v in @[self.pinned, self.editB, self.gridB]) [self.panel.contentView addSubview:v];
    [self.panel addGestureRecognizer:[self backPan]];
    [[self root] addSubview:self.panel];
}
- (void)refreshPanel {
    if (!self.panel) return;
    [self.pinned reloadData];
    [self refreshButtons];
}
- (void)refreshButtons {
    UIImageSymbolConfiguration *c = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightBold];
    [self.editB setImage:[UIImage systemImageNamed:self.editing ? @"checkmark" : @"pencil" withConfiguration:c] forState:UIControlStateNormal];
    self.editB.tintColor = self.editing ? UIColor.whiteColor : UIColor.secondaryLabelColor;
    self.editB.backgroundColor = self.editing ? UIColor.systemBlueColor : UIColor.clearColor; // ✓ 24 pt systemBlue
    self.gridB.hidden = self.editing;
    self.gridB.tintColor = self.cardOn ? UIColor.systemBlueColor : UIColor.secondaryLabelColor;
    [self layoutPanelContents];
}
- (void)layoutPanelContents {
    if (!self.panel) return;
    CGFloat w = 86, y = 10, bar = 52; CGSize sz = [self panelFrame].size;
    CGFloat cy = sz.height - bar / 2, s = self.editing ? 24 : 32, ph = MAX(0, sz.height - y - bar);
    self.pinned.bounds = CGRectMake(0, 0, w, ph); self.pinned.center = CGPointMake(w / 2, y + ph / 2); // bounds/center: безопасно при transform во время анимации
    self.editB.bounds = CGRectMake(0, 0, s, s); self.editB.layer.cornerRadius = s / 2;
    self.editB.center = CGPointMake(self.editing ? w / 2 : 60, cy);
    self.gridB.bounds = CGRectMake(0, 0, 32, 32); self.gridB.center = CGPointMake(26, cy);
}
- (void)resizePanel { [UIView animateWithDuration:0.25 animations:^{ self.panel.frame = [self panelFrame]; [self layoutPanelContents]; }]; }

// ---- открытие/закрытие: морфинг из капсулы как у HUD громкости ----
- (void)styleChanged {
    [EPIcons() removeAllObjects];
    [self applyTheme];
    [self.pinned reloadData]; [self.grid reloadData];
}
- (void)syncStyle { // страховка: у окна с override нет traitCollectionDidChange при смене системной темы
    if (self.theme == 0 && UIScreen.mainScreen.traitCollection.userInterfaceStyle != gStyle) [self styleChanged];
}
- (BOOL)isLandscapeNow { return EPTrimLandscape(); }
- (void)leaveLandscape { // возврат в портрет: без анимаций перемещения
    [UIView performWithoutAnimation:^{
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        self.landscape = NO;
        self.window.hidden = !(self.enabled && !self.asleep);
        [[self root] layoutIfNeeded];
        [self layoutCapsule];
        [CATransaction commit];
    }];
}
// Возврат из ландшафта: окно скрыто до конца системной анимации игры, затем проявляется по alpha на готовом портретном экране
- (void)orientationChanged {
    if (!self.window) return;
    if (EPTrimLandscape()) { if (!self.landscape) [self enterLandscape]; return; }
    if (!self.landscape) return;
    for (NSNumber *d in @[@0.55, @0.9]) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!self.landscape || EPTrimLandscape()) return; // уже вернулись или снова ландшафт
        UIView *root = [self root];
        [UIView performWithoutAnimation:^{
            [CATransaction begin]; [CATransaction setDisableActions:YES];
            root.alpha = 0;
            [self leaveLandscape]; // портретные координаты без анимации, окно снова видимо
            [CATransaction commit];
        }];
        [UIView animateWithDuration:0.15 animations:^{ root.alpha = 1; }];
    });
}
- (void)unloadPanel { // панель и стопка выгружаются из памяти, остаётся только полоска
    [self.panel removeFromSuperview];
    self.pinned.dataSource = nil; self.pinned.delegate = nil;
    self.panel = nil; self.pinned = nil; self.editB = nil; self.gridB = nil;
}
- (void)syncOrientation {
    if (!self.window) return;
    if ([self isLandscapeNow]) { if (!self.landscape) [self enterLandscape]; }
    else if (self.landscape) [self leaveLandscape];
}
// ---- закрытие свайпом назад ----
- (UIPanGestureRecognizer *)backPan {
    UIPanGestureRecognizer *p = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(swipeBack:)];
    p.delegate = self; return p;
}
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if (self.editing || self.reordering || ![g isKindOfClass:UIPanGestureRecognizer.class]) return NO;
    CGPoint v = [(UIPanGestureRecognizer *)g velocityInView:g.view];
    BOOL toEdge = self.side == EPSideLeft ? v.x < 0 : v.x > 0;
    return toEdge && fabs(v.x) > fabs(v.y) * 1.5; // только горизонтальный жест, вертикальный скролл не трогаем
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b { return YES; }
- (void)swipeBack:(UIPanGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateChanged || !self.opened) return;
    CGFloat tx = [g translationInView:g.view].x;
    if (self.side == EPSideLeft ? tx < -28 : tx > 28) { g.enabled = NO; g.enabled = YES; [self closePanelAnimated:YES]; }
}
- (void)openPanel { // Fluid: сдвиг от края + масштаб 0.90 -> 1.0
    if (self.opened || !self.enabled || self.landscape) return;
    self.opened = YES; self.closing = NO;
    [self syncStyle];
    [self buildPanel]; [self refreshPanel];
    CGFloat tx = self.side == EPSideLeft ? -60 : 60;
    self.panel.hidden = NO; self.dim.hidden = NO; self.hit.hidden = YES;
    self.panel.transform = CGAffineTransformIdentity;
    self.panel.frame = [self panelFrame]; self.panel.layer.cornerRadius = 24; // сразу финальный frame
    [self layoutPanelContents];
    for (UIView *v in self.panel.contentView.subviews) { v.alpha = 1; v.transform = CGAffineTransformIdentity; }
    self.panel.alpha = 0;
    self.panel.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(0.90, 0.90), CGAffineTransformMakeTranslation(tx, 0));
    EPHaptic(UIImpactFeedbackStyleLight);
    [UIView animateWithDuration:0.15 animations:^{ self.capsule.alpha = self.capShadow.alpha = 0; }]; // полоска растворяется
    [UIView animateWithDuration:0.36 delay:0 usingSpringWithDamping:0.90 initialSpringVelocity:0.35 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.panel.transform = CGAffineTransformIdentity; self.panel.alpha = 1; self.dim.alpha = 1;
    } completion:nil];
}
- (void)closePanelAnimated:(BOOL)anim {
    if (!self.opened) return;
    self.opened = NO; self.closing = YES; self.editing = NO; // closing держит полоску невидимой, пока панель уходит
    [self hideCard];
    CGFloat tx = self.side == EPSideLeft ? -60 : 60;
    void (^fin)(BOOL) = ^(BOOL f) {
        if (self.opened) return; // успели открыть снова
        [self unloadPanel];
        self.dim.hidden = YES; self.dim.alpha = 0; self.closing = NO; self.hit.hidden = NO;
        self.capsule.alpha = self.capShadow.alpha = self.stripA;
    };
    if (!anim) { [self unloadCard]; fin(YES); return; }
    self.capsule.alpha = self.capShadow.alpha = 0;
    [UIView animateWithDuration:0.34 delay:0 usingSpringWithDamping:0.92 initialSpringVelocity:0.2 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.panel.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(0.90, 0.90), CGAffineTransformMakeTranslation(tx, 0));
        self.panel.alpha = 0; self.dim.alpha = 0;
    } completion:fin];
    [UIView animateWithDuration:0.18 delay:0.14 options:UIViewAnimationOptionBeginFromCurrentState animations:^{ // полоска проявляется на месте
        self.capsule.alpha = self.capShadow.alpha = self.stripA;
    } completion:nil];
}
- (void)collapseNow {
    self.opened = NO; self.closing = NO; self.editing = NO; self.cardOn = NO;
    [self unloadCard]; [self unloadPanel];
    self.dim.hidden = YES; self.dim.alpha = 0; self.hit.hidden = NO;
    self.capsule.alpha = self.capShadow.alpha = self.stripA;
}
- (void)dimTapped { [self closePanelAnimated:YES]; }

// ---- карточка "Все приложения" ----
- (void)toggleCard { self.cardOn ? [self hideCard] : [self showCard]; [self refreshButtons]; }
- (void)toggleEdit {
    if (self.editing) { self.editing = NO; [self save]; [self hideCard]; } // ✓ сохраняет и закрывает карточку
    else { self.editing = YES; [self showCard]; }
    [self refreshButtons]; [self.pinned reloadData]; [self.grid reloadData];
}
- (void)buildCard {
    self.card = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
    EPStyle(self.card, 24);
    UISearchTextField *tf = [UISearchTextField new];
    tf.placeholder = @"Поиск приложений"; tf.font = [UIFont systemFontOfSize:15];
    tf.returnKeyType = UIReturnKeySearch; tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    ((UITextField *)tf).delegate = self;
    [tf addTarget:self action:@selector(searchChanged) forControlEvents:UIControlEventEditingChanged];
    self.search = tf;
    self.cardOtherCap = EPCaption(@"Все приложения", 11);
    UICollectionViewFlowLayout *fl = [UICollectionViewFlowLayout new];
    fl.minimumLineSpacing = 14; fl.minimumInteritemSpacing = 0; fl.sectionInset = UIEdgeInsetsMake(0, 10, 12, 10);
    self.grid = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:fl];
    self.grid.backgroundColor = UIColor.clearColor; self.grid.dataSource = self; self.grid.delegate = self;
    self.grid.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.grid registerClass:EPCell.class forCellWithReuseIdentifier:@"c"];
    for (UIView *v in @[tf, self.cardOtherCap, self.grid]) [self.card.contentView addSubview:v];
    [[self root] addSubview:self.card];
    [self refreshItems];
    EPRefreshApps(^{ [self refreshItems]; [self.grid reloadData]; }); // обновляем список при каждом открытии карточки
}
- (void)layoutCard {
    if (!self.card) return;
    CGRect cf = [self cardFrame]; self.card.frame = cf;
    CGFloat w = cf.size.width, y = 12;
    self.search.frame = CGRectMake(12, y, w - 24, 36); y += 48;
    self.cardOtherCap.frame = CGRectMake(14, y, w - 28, 16); y += 20;
    UICollectionViewFlowLayout *fl = (UICollectionViewFlowLayout *)self.grid.collectionViewLayout;
    fl.itemSize = CGSizeMake(floor((w - 20) / 3), 56 + 4 + 14 + 4); // сетка 3 колонки
    [fl invalidateLayout];
    self.grid.frame = CGRectMake(0, y, w, cf.size.height - y);
}
- (void)showCard {
    if (self.cardOn || !self.opened) return;
    self.cardOn = YES; [self buildCard]; [self layoutCard];
    CGFloat tx = self.side == EPSideLeft ? -70 : 70;
    self.card.alpha = 0;
    self.card.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(0.92, 0.92), CGAffineTransformMakeTranslation(tx, 0));
    [UIView animateWithDuration:0.36 delay:0 usingSpringWithDamping:0.90 initialSpringVelocity:0.35 options:0 animations:^{
        self.card.alpha = 1; self.card.transform = CGAffineTransformIdentity;
    } completion:nil];
}
- (void)hideCard {
    if (!self.cardOn) return;
    self.cardOn = NO;
    [self endSearch]; // очистить поиск, спрятать клавиатуру, вернуть фокус
    CGFloat tx = self.side == EPSideLeft ? -70 : 70;
    [UIView animateWithDuration:0.32 delay:0 options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.card.alpha = 0;
        self.card.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(0.92, 0.92), CGAffineTransformMakeTranslation(tx, 0));
    } completion:^(BOOL f) { if (!self.cardOn) [self unloadCard]; }];
}
- (void)endSearch {
    self.search.text = nil;
    [self.search resignFirstResponder]; [[self root] endEditing:YES];
    if (self.window.isKeyWindow) { [self.window resignKeyWindow]; [gPrevKey makeKeyWindow]; } // возвращаем ключевое окно SpringBoard
    gPrevKey = nil;
}
- (void)unloadCard {
    [self endSearch];
    [self.card removeFromSuperview];
    self.card = nil; self.grid = nil; self.search = nil; self.items = nil; self.cardOtherCap = nil;
}
- (void)refreshItems {
    NSString *q = self.search.text ?: @""; NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *d in gApps) {
        if (q.length && [d[@"name"] rangeOfString:q options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location == NSNotFound) continue;
        [out addObject:d];
    }
    self.items = out;
}
- (void)searchChanged { [self refreshItems]; [self.grid reloadData]; [self layoutCard]; }
- (void)textFieldDidBeginEditing:(UITextField *)tf { // окно твика становится ключевым, чтобы появилась клавиатура
    for (UIWindow *w in self.window.windowScene.windows) if (w.isKeyWindow && w != self.window) gPrevKey = w;
    [self.window makeKeyWindow];
}
- (BOOL)textFieldShouldReturn:(UITextField *)tf { [tf resignFirstResponder]; return YES; }

// ---- запуск ----
- (void)launch:(NSString *)bid {
    [self closePanelAnimated:YES];
    SpringBoard *sb = (SpringBoard *)UIApplication.sharedApplication;
    if ([sb respondsToSelector:@selector(launchApplicationWithIdentifier:suspended:)]) [sb launchApplicationWithIdentifier:bid suspended:NO];
    else [[objc_getClass("LSApplicationWorkspace") defaultWorkspace] openApplicationWithBundleID:bid];
}

// ---- коллекции: стопка и сетка ----
- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)s { return cv == self.pinned ? self.apps.count : self.items.count; }
- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)i {
    EPCell *c = [cv dequeueReusableCellWithReuseIdentifier:@"c" forIndexPath:i];
    if (cv == self.pinned) { NSString *b = self.apps[i.item]; [c setBid:b name:EPName(b) side:52 mode:self.editing ? 1 : 0]; }
    else { NSDictionary *d = self.items[i.item]; BOOL added = [self.apps containsObject:d[@"id"]]; [c setBid:d[@"id"] name:d[@"name"] side:56 mode:self.editing ? (added ? 3 : 2) : 0]; }
    return c;
}
- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)i {
    if (cv == self.pinned) {
        if (!self.editing) { [self launch:self.apps[i.item]]; return; }
        NSMutableArray *m = [self.apps mutableCopy]; [m removeObjectAtIndex:i.item]; self.apps = m; [self save]; // удаление по "–"
        [cv deleteItemsAtIndexPaths:@[i]]; [self resizePanel]; [self.grid reloadData];
    } else {
        NSString *bid = self.items[i.item][@"id"];
        if (!self.editing) { [self launch:bid]; return; }
        if ([self.apps containsObject:bid]) return;
        self.apps = [self.apps arrayByAddingObject:bid]; [self save]; // добавление по "+"
        [self.pinned reloadData]; [self resizePanel]; [cv reloadItemsAtIndexPaths:@[i]];
    }
}
- (BOOL)collectionView:(UICollectionView *)cv canMoveItemAtIndexPath:(NSIndexPath *)i { return cv == self.pinned && self.editing; }
- (void)collectionView:(UICollectionView *)cv moveItemAtIndexPath:(NSIndexPath *)a toIndexPath:(NSIndexPath *)b {
    NSMutableArray *m = [self.apps mutableCopy]; NSString *x = m[a.item]; [m removeObjectAtIndex:a.item]; [m insertObject:x atIndex:b.item];
    self.apps = m; [self save];
}
- (void)reorder:(UILongPressGestureRecognizer *)g { // перетаскивание порядка в режиме редактирования
    UICollectionView *cv = self.pinned; CGPoint p = [g locationInView:cv];
    if (!self.editing) return;
    if (g.state == UIGestureRecognizerStateBegan) {
        NSIndexPath *ip = [cv indexPathForItemAtPoint:p];
        if (ip) self.reordering = [cv beginInteractiveMovementForItemAtIndexPath:ip];
    } else if (g.state == UIGestureRecognizerStateChanged) { if (self.reordering) [cv updateInteractiveMovementTargetPosition:p]; }
    else if (g.state == UIGestureRecognizerStateEnded) { if (self.reordering) [cv endInteractiveMovement]; self.reordering = NO; }
    else { if (self.reordering) [cv cancelInteractiveMovement]; self.reordering = NO; }
}
@end

%hook SpringBoard
- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [[EPController shared] start];
        EPRefreshApps(nil); // разовый прогрев списка; дальше обновление только по установке/удалению
    });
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
