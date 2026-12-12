// EdgePanel: боковая панель приложений. iOS 15.0 – 26.x, rootless, Theos.
// Настройки (домен com.ilya.edgepanel) описываются в edgepanelprefs/Resources/Root.plist.
// Аварийное отключение: файл EP_OFF_FILE (создаётся сам после 3 неудачных стартов).

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>
#import <rootless.h> // ROOT_PATH_NS: префикс джейлбрейка без жёстко вшитого /var/jb
#include <unistd.h>
#include <fcntl.h>
#include <stdio.h>

#pragma mark - Константы

// Файлы защиты лежат в /var/mobile (раздел данных), а не внутри jbroot, поэтому без ROOT_PATH
#define EP_OFF_FILE "/var/mobile/Library/Caches/ep_off"
#define EP_GUARD_FILE "/var/mobile/Library/Caches/ep_loading"
#define EP_SUITE @"com.ilya.edgepanel"
#define EP_NOTIFY "com.ilya.edgepanel/prefschanged"
#define EP_LEVEL (UIWindowLevelNormal + 100) // ниже статус-бара и баннеров

// Защита от бутлупа
static const int     kEPMaxFails      = 3;
static const int64_t kEPGuardSeconds  = 20; // сколько SpringBoard должен прожить, чтобы старт считался удачным

// Геометрия: все размеры в одном месте вместо чисел по коду
static const CGFloat kEPHitWidth      = 24;   // зона касания у кромки
static const CGFloat kEPHitPadding    = 12;   // запас зоны касания сверху и снизу от полоски
static const CGFloat kEPCapInset      = 2;    // отступ полоски от кромки
static const CGFloat kEPSafeGap       = 8;    // минимальный зазор полоски до Safe Area
static const CGFloat kEPPanelWidth    = 86;
static const CGFloat kEPPanelWidthBig = 96;   // режим крупных иконок
static const CGFloat kEPPanelMargin   = 12;
static const CGFloat kEPPanelTop      = 10;
static const CGFloat kEPPanelBar      = 52;   // высота нижних кнопок
static const CGFloat kEPRowHeight     = 80;   // ячейка 74 + интервал 6
static const CGFloat kEPRowHeightBig  = 70;   // ячейка 64 + интервал 6, без подписи
static const CGFloat kEPPeek          = 16;   // сдвиг полоски за край перед «выездом»
static const CGFloat kEPCardMaxHeight = 560;
static const CGFloat kEPCardSide      = 16;
static const CGFloat kEPCorner        = 24;
static const CGFloat kEPOpenSlide     = 60;
static const CGFloat kEPCardSlide     = 70;

// Жесты
static const CGFloat kEPOpenSwipe     = 10;
static const CGFloat kEPLargeHomeIcon = 68;   // обычные значки iPhone 60–64 pt, крупные заметно больше
static const CGFloat kEPCloseSwipe    = 28;

// Тёмный вариант иконки (iOS 15–17): светлые иконки затемняются сильнее тёмных
static const CGFloat kEPLightIconLuma = 0.6;
static const CGFloat kEPDimLight      = 0.45;
static const CGFloat kEPDimDark       = 0.18;

typedef NS_ENUM(NSInteger, EPSide)  { EPSideLeft = 0, EPSideRight = 1 };
typedef NS_ENUM(NSInteger, EPTheme) { EPThemeSystem = 0, EPThemeLight = 1, EPThemeDark = 2, EPThemeSchedule = 3 };

#pragma mark - Приватные интерфейсы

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

#pragma mark - Глобальные кэши

static NSArray<NSDictionary *> *gApps;  // список [{id,name}] без иконок; только main thread
static UIUserInterfaceStyle gStyle;     // эффективный стиль твика; 0 = ещё не вычислен
static BOOL gSystemTheme;               // тема «Как в системе»: вид значков задаёт рабочий стол
static __weak UIWindow *gPrevKey;       // ключевое окно SpringBoard до открытия клавиатуры

// NSCache сам освобождает память под давлением; лимит ограничивает пик на устройствах с 4 ГБ
static NSCache *EPIcons(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 45; });
    return cache;
}

#pragma mark - Утилиты

// Разбор списка bundle id из настроек (допускаются запятые, пробелы, переводы строк)
static NSArray *EPSplit(NSString *s) {
    NSMutableArray *a = [NSMutableArray array];
    for (NSString *p in [s componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@", \n;"]])
        if (p.length) [a addObject:p];
    return a;
}

// Генератор создаётся по событию: в покое Taptic Engine не удерживается
static void EPHaptic(UIImpactFeedbackStyle style) {
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:style] impactOccurred];
}

// Код .lproj для языка системы: у китайского и португальского он не равен префиксу
static NSString *EPLangCode(NSString *lang) {
    NSArray<NSString *> *p = [lang componentsSeparatedByString:@"-"];
    NSString *base = p.firstObject;
    if ([base isEqualToString:@"pt"]) return @"pt-BR";
    if (![base isEqualToString:@"zh"]) return base;
    for (NSString *t in @[@"Hant", @"TW", @"HK", @"MO"])
        if ([p containsObject:t]) return @"zh-Hant";
    return @"zh-Hans";
}

// Локализация из бандла настроек. Язык выбираем сами: SpringBoard не обязан поддерживать be/kk
static NSString *EPLoc(NSString *key, NSString *def) {
    static NSBundle *strings;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle *base = [NSBundle bundleWithPath:ROOT_PATH_NS(@"/Library/PreferenceBundles/EdgePanelPrefs.bundle")];
        NSString *code = @"en"; // английский — база
        for (NSString *lang in NSLocale.preferredLanguages) {
            NSString *c = EPLangCode(lang);
            if ([base.localizations containsObject:c] || [c isEqualToString:@"en"]) { code = c; break; }
        }
        NSString *path = [base pathForResource:code ofType:@"lproj"];
        if (path) strings = [NSBundle bundleWithPath:path];
    });
    return strings ? [strings localizedStringForKey:key value:def table:@"Localizable"] : def;
}

// "HH:mm" -> минуты от полуночи; при мусоре в настройке берём значение по умолчанию
static NSInteger EPMinutes(NSString *s, NSInteger fallback) {
    NSArray<NSString *> *p = [s componentsSeparatedByString:@":"];
    if (p.count != 2 || !p[0].length || !p[1].length) return fallback;
    NSInteger h = p[0].integerValue, m = p[1].integerValue;
    return (h >= 0 && h < 24 && m >= 0 && m < 60) ? h * 60 + m : fallback;
}

// Расписание вычисляется по запросу: ни таймеров, ни расхода батареи
static BOOL EPIsDarkBySchedule(NSString *start, NSString *end) {
    NSInteger from = EPMinutes(start, 21 * 60), to = EPMinutes(end, 7 * 60);
    NSDateComponents *c = [NSCalendar.currentCalendar components:NSCalendarUnitHour | NSCalendarUnitMinute fromDate:NSDate.date];
    NSInteger now = c.hour * 60 + c.minute;
    if (from <= to) return now >= from && now < to; // интервал внутри суток (равные значения = всегда светлая)
    return now >= from || now < to;                 // переход через полночь
}

#pragma mark - Материалы (blur / Liquid Glass)

// Класс берётся в рантайме, поэтому SDK 26 для сборки не нужен
static Class EPGlassClass(void) {
    if (@available(iOS 26.0, *)) return NSClassFromString(@"UIGlassEffect");
    return Nil;
}

static UIVisualEffect *EPGlassEffect(UIBlurEffectStyle fallback) {
    Class cls = EPGlassClass();
    if (cls) {
        SEL make = NSSelectorFromString(@"effectWithStyle:"); // 0 = regular
        if ([cls respondsToSelector:make]) return ((id (*)(id, SEL, NSInteger))objc_msgSend)(cls, make, 0);
        if ([cls respondsToSelector:@selector(new)]) return [cls new];
    }
    return [UIBlurEffect effectWithStyle:fallback];
}

// Форма материала. Стекло игнорирует layer.cornerRadius, ему нужен cornerConfiguration
static void EPStyle(UIVisualEffectView *v, CGFloat r) {
    if (EPGlassClass()) {
        Class radiusCls = NSClassFromString(@"UICornerRadius"), confCls = NSClassFromString(@"UICornerConfiguration");
        SEL fixed = NSSelectorFromString(@"fixedRadius:"), uniform = NSSelectorFromString(@"configurationWithUniformRadius:");
        SEL set = NSSelectorFromString(@"setCornerConfiguration:");
        if ([radiusCls respondsToSelector:fixed] && [confCls respondsToSelector:uniform] && [v respondsToSelector:set]) {
            id radius = ((id (*)(id, SEL, CGFloat))objc_msgSend)(radiusCls, fixed, r);
            id conf = ((id (*)(id, SEL, id))objc_msgSend)(confCls, uniform, radius);
            ((void (*)(id, SEL, id))objc_msgSend)(v, set, conf);
            return; // обводка не нужна: у стекла собственный блик по краю
        }
    }
    v.clipsToBounds = YES;
    v.layer.cornerRadius = r;
    v.layer.cornerCurve = kCACornerCurveContinuous;
    v.layer.borderWidth = 0.5;
    v.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.12].CGColor;
}

// Apple не рекомендует анимировать alpha у стекла: вместо этого анимируется сам effect
static void EPSetShown(UIVisualEffectView *v, BOOL shown) {
    if (EPGlassClass()) {
        v.effect = shown ? EPGlassEffect(UIBlurEffectStyleSystemMaterial) : nil;
        v.contentView.alpha = shown ? 1 : 0;
    } else {
        v.alpha = shown ? 1 : 0;
    }
}

#pragma mark - Иконки

static id EPSharedIconController(void) {
    Class cls = objc_getClass("SBIconController");
    if (![cls respondsToSelector:@selector(sharedInstance)]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedInstance));
}

// Безопасный вызов геттера приватного объекта по имени
static id EPGet(id target, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    return [target respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(target, sel) : nil;
}

// Модель иконок SpringBoard (nil, если API недоступно)
static id EPIconModel(void) {
    id ic = EPSharedIconController();
    return EPGet(ic, @"model") ?: EPGet(ic, @"iconModel");
}

// Приватный селектор с сигнатурой (icon, объект, options): типы проверяются до вызова
static UIImage *EPStyledIcon(id cache, NSString *name, id icon, id look) {
    SEL sel = NSSelectorFromString(name);
    if (!look || ![cache respondsToSelector:sel]) return nil;
    NSMethodSignature *sig = [cache methodSignatureForSelector:sel];
    if (sig.numberOfArguments != 5 || sig.methodReturnType[0] != '@' || [sig getArgumentTypeAtIndex:3][0] != '@') return nil;
    id r = ((id (*)(id, SEL, id, id, NSUInteger))objc_msgSend)(cache, sel, icon, look, 0);
    return [r isKindOfClass:UIImage.class] ? r : nil;
}

// Вид значков рабочего стола (не путать с темой подложки)
typedef NS_ENUM(NSInteger, EPIconLook) { EPIconLookLight, EPIconLookDark, EPIconLookTinted, EPIconLookOther };

// Свойство берётся у SBIconController, его iconManager или родительских контроллеров
static id EPHomeProperty(NSArray<NSString *> *names) {
    id ic = EPSharedIconController();
    NSMutableArray *owners = [NSMutableArray array];
    if (ic) [owners addObject:ic];
    id mgr = EPGet(ic, @"iconManager");
    if (mgr) [owners addObject:mgr];
    if ([ic isKindOfClass:UIViewController.class])
        for (UIViewController *p = [(UIViewController *)ic parentViewController]; p; p = p.parentViewController) [owners addObject:p];
    for (id owner in owners)
        for (NSString *name in names) {
            id value = EPGet(owner, name);
            if (value) return value;
        }
    return nil;
}

// appearance — уже разрешённый вид (в т.ч. «Авто ночью»), configuration — настройка пользователя
static EPIconLook EPHomeLook(id *appearanceOut, UIColor **tintOut) {
    id look = EPHomeProperty(@[@"effectiveIconImageAppearance", @"currentIconImageAppearance"]);
    id conf = EPHomeProperty(@[@"effectiveIconImageStyleConfiguration", @"currentIconImageStyleConfiguration"]);
    id tint = EPGet(look, @"tintColor") ?: EPGet(conf, @"tintColor");
    *appearanceOut = look;
    *tintOut = [tint isKindOfClass:UIColor.class] ? tint : nil;
    NSString *name = look ? NSStringFromClass([look class]) : (conf ? NSStringFromClass([conf class]) : @"");
    if ([name containsString:@"Tinted"]) return EPIconLookTinted;
    if ([name containsString:@"Clear"]) return EPIconLookOther;
    if ([name containsString:@"WithLightIcons"]) return EPIconLookLight;
    if (!look && [name containsString:@"Automatic"])
        return UIScreen.mainScreen.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark ? EPIconLookDark : EPIconLookLight;
    if ([name containsString:@"Dark"]) return EPIconLookDark;
    return EPIconLookLight; // неизвестно = светлые (заводской вид), тема подложки не влияет
}

// iOS 18+: картинка из кэша рабочего стола строго в его конфигурации
static UIImage *EPHomeScreenIcon(NSString *bid, EPIconLook look, id appearance, UIColor *tint, UITraitCollection *tc) {
    id model = EPIconModel();
    SEL get = NSSelectorFromString(@"applicationIconForBundleIdentifier:");
    if (![model respondsToSelector:get]) return nil;
    id icon = ((id (*)(id, SEL, id))objc_msgSend)(model, get, bid);
    if (!icon) return nil;
    id ic = EPSharedIconController();
    id mgr = EPGet(ic, @"iconManager");
    NSMutableArray *caches = [NSMutableArray array];
    id c = EPGet(ic, @"homescreenIconImageCache"); if (c) [caches addObject:c];
    c = EPGet(mgr, @"iconImageCache"); if (c) [caches addObject:c];
    c = EPGet(ic, @"tableUIIconImageCache"); if (c) [caches addObject:c]; // последним: картинки мелкие
    // imageForIcon: без вида ненадёжен для светлых (и для тонированных, если можем покрасить сами)
    BOOL plainOK = look == EPIconLookDark || look == EPIconLookOther || (look == EPIconLookTinted && !tint);
    SEL image = NSSelectorFromString(@"imageForIcon:");
    for (id cache in caches) {
        UIImage *styled = EPStyledIcon(cache, @"imageForIcon:imageAppearance:options:", icon, appearance)
            ?: EPStyledIcon(cache, @"imageForIcon:compatibleWithTraitCollection:options:", icon, tc);
        if (styled) return styled;
        if (!plainOK || ![cache respondsToSelector:image]) continue;
        id result = ((id (*)(id, SEL, id))objc_msgSend)(cache, image, icon);
        if ([result isKindOfClass:UIImage.class]) return result;
    }
    return nil;
}

// Программное тонирование: обесцветить, умножить на оттенок, вернуть исходную альфу
static UIImage *EPTintIcon(UIImage *img, UIColor *tint) {
    CGRect r = (CGRect){CGPointZero, img.size};
    return [[[UIGraphicsImageRenderer alloc] initWithSize:r.size] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [img drawInRect:r];
        [UIColor.whiteColor setFill]; UIRectFillUsingBlendMode(r, kCGBlendModeSaturation);
        [tint setFill]; UIRectFillUsingBlendMode(r, kCGBlendModeMultiply);
        [img drawInRect:r blendMode:kCGBlendModeDestinationIn alpha:1];
    }];
}

// Средняя яркость: картинка сжимается в 1 пиксель, это дешевле любого фильтра
static CGFloat EPLuma(UIImage *img) {
    uint8_t px[4] = {0};
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, 1, 1, 8, 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!ctx) return 0;
    CGContextDrawImage(ctx, CGRectMake(0, 0, 1, 1), img.CGImage);
    CGContextRelease(ctx);
    return (0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2]) / 255.0;
}

// Масштабированная иконка с кэшем по bid, размеру и виду
static UIImage *EPIcon(NSString *bid, CGFloat sz) {
    UIUserInterfaceStyle st = gStyle ?: UIScreen.mainScreen.traitCollection.userInterfaceStyle;
    BOOL modern = NO;
    if (@available(iOS 18.0, *)) modern = YES;
    id appearance = nil;
    UIColor *tint = nil;
    EPIconLook look = modern ? EPHomeLook(&appearance, &tint) : EPIconLookLight;
    // До iOS 18 значки рабочего стола всегда светлые: в «Как в системе» их не темним
    BOOL dark = modern ? look == EPIconLookDark : (!gSystemTheme && st == UIUserInterfaceStyleDark);
    NSString *key = [NSString stringWithFormat:@"%@@%d@%d@%d@%@", bid, (int)sz, (int)look, dark, tint.description ?: @""];
    UIImage *cached = [EPIcons() objectForKey:key];
    if (cached) return cached;

    // Трейты берутся от вида значков, а не от темы подложки
    UITraitCollection *tc = [UITraitCollection traitCollectionWithUserInterfaceStyle:
                             dark ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight];
    __block UIImage *raw = modern ? EPHomeScreenIcon(bid, look, appearance, tint, tc) : nil;
    if (!raw && [UIImage respondsToSelector:@selector(_applicationIconImageForBundleIdentifier:format:scale:)]) {
        [tc performAsCurrentTraitCollection:^{
            raw = [UIImage _applicationIconImageForBundleIdentifier:bid format:2 scale:UIScreen.mainScreen.scale];
        }];
        if (raw && look == EPIconLookTinted && tint) raw = EPTintIcon(raw, tint);
    }
    if (!raw) return nil;

    BOOL darken = !modern && dark; // до iOS 18 тёмный вариант рисуем сами
    CGFloat dim = darken ? (EPLuma(raw) > kEPLightIconLuma ? kEPDimLight : kEPDimDark) : 0;
    CGRect r = CGRectMake(0, 0, sz, sz);
    UIImage *result = [[[UIGraphicsImageRenderer alloc] initWithSize:r.size] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [raw drawInRect:r];
        if (darken) { // SourceAtop сохраняет прозрачные углы
            [[UIColor colorWithWhite:0 alpha:dim] setFill];
            UIRectFillUsingBlendMode(r, kCGBlendModeSourceAtop);
        }
    }];
    [EPIcons() setObject:result forKey:key];
    return result;
}

#pragma mark - Размер значков рабочего стола

typedef struct { CGSize size; CGFloat scale, radius; } EPImageInfo; // раскладка SBIconImageInfo

// Публичного флага «Крупные» нет: измеряем значок на самом рабочем столе
static BOOL EPHomeUsesLargeIcons(void) {
    if (@available(iOS 18.0, *)) {
        if (UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPhone) return NO;
        id ic = EPSharedIconController();
        if (![ic isKindOfClass:UIViewController.class] || ![(UIViewController *)ic isViewLoaded]) return NO;
        NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:[(UIViewController *)ic view]];
        Class iconView = objc_getClass("SBIconView");
        SEL info = NSSelectorFromString(@"iconImageInfo");
        for (NSUInteger i = 0; i < queue.count && i < 600; i++) { // обход в ширину с пределом
            UIView *v = queue[i];
            if (iconView && [v isKindOfClass:iconView] && [v respondsToSelector:info] &&
                [v methodSignatureForSelector:info].methodReturnLength == sizeof(EPImageInfo)) {
                CGFloat w = ((EPImageInfo (*)(id, SEL))objc_msgSend)(v, info).size.width;
                if (w >= 40 && w <= 90) return w >= kEPLargeHomeIcon; // виджеты и миниатюры отсеиваются
            }
            [queue addObjectsFromArray:v.subviews];
        }
    }
    return NO;
}

#pragma mark - Список приложений

// Имя из кэша списка, иначе из SpringBoard, в крайнем случае bundle id
static NSString *EPName(NSString *bid) {
    for (NSDictionary *d in gApps) if ([d[@"id"] isEqualToString:bid]) return d[@"name"];
    id a = [[objc_getClass("SBApplicationController") sharedInstance] applicationWithBundleIdentifier:bid];
    NSString *n = [a respondsToSelector:@selector(displayName)] ? [a displayName] : nil;
    return n.length ? n : bid;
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

// Сбор через LaunchServices в фоне (не блокирует UI), проверка иконок SpringBoard — в main
static void EPRefreshApps(void (^done)(void)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray *bad = @[@"AAUI", @"AirPlay", @"AirDrop", @"Setup", @"Spotlight", @"PreBoard",
                         @"WebSheet", @"Previews", @"PreviewShell", @"Continuity", @"Diagnosis", @"Feedback", @"FieldTest"];
        NSMutableArray *out = [NSMutableArray array];
        id ws = [objc_getClass("LSApplicationWorkspace") defaultWorkspace];
        SEL sel = NSSelectorFromString(@"allInstalledApplications");
        NSArray *all = [ws respondsToSelector:sel] ? ((NSArray *(*)(id, SEL))objc_msgSend)(ws, sel) : @[];
        for (id p in all) {
            @try { // KVC по приватному объекту: исключение не должно уронить SpringBoard
                NSString *b = [p valueForKey:@"applicationIdentifier"], *n = [p valueForKey:@"localizedName"];
                NSArray *tags = [p respondsToSelector:NSSelectorFromString(@"appTags")] ? [p valueForKey:@"appTags"] : nil;
                if (!b.length || !n.length || [tags containsObject:@"hidden"]) continue;
                BOOL skip = NO;
                for (NSString *k in bad)
                    if ([b rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) { skip = YES; break; }
                if (!skip) [out addObject:@{@"id": b, @"name": n}];
            } @catch (...) {}
        }
        [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            id ctl = [objc_getClass("SBApplicationController") sharedInstance];
            id model = EPIconModel();
            NSMutableArray *known = [NSMutableArray array], *shown = [NSMutableArray array];
            for (NSDictionary *d in out) {
                if (![ctl applicationWithBundleIdentifier:d[@"id"]]) continue;
                [known addObject:d];
                if (EPHasIcon(model, d[@"id"])) [shown addObject:d];
            }
            NSArray *res = shown.count ? shown : known;
            if (res.count) gApps = [res copy]; // пустой результат не затирает рабочий список
            if (done) done();
        });
    });
}

#pragma mark - Сцена и ориентация

static UIWindowScene *EPFindScene(void) {
    UIApplication *app = UIApplication.sharedApplication;
    UIWindowScene *s = nil;
    if ([app respondsToSelector:@selector(windowSceneManager)]) {
        id mgr = [(SpringBoard *)app windowSceneManager];
        if ([mgr respondsToSelector:@selector(activeDisplayWindowScene)]) s = (UIWindowScene *)[mgr activeDisplayWindowScene];
    }
    if (!s) for (UIScene *c in app.connectedScenes)
        if ([c isKindOfClass:UIWindowScene.class]) { s = (UIWindowScene *)c; break; }
    return s;
}

// Ориентация сцены переднего приложения (сцены приложений живут в FrontBoard, не в connectedScenes)
static BOOL EPFrontAppLandscape(void) {
    id app = UIApplication.sharedApplication;
    NSString *bid = EPGet(EPGet(app, @"_accessibilityFrontMostApplication"), @"bundleIdentifier");
    if (!bid.length) return NO; // на экране SpringBoard
    Class cls = objc_getClass("FBSceneManager");
    if (![cls respondsToSelector:@selector(sharedInstance)]) return NO;
    id mgr = ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedInstance));
    SEL each = NSSelectorFromString(@"enumerateScenesWithBlock:");
    if (![mgr respondsToSelector:each]) return NO;
    __block BOOL land = NO;
    void (^check)(id, BOOL *) = ^(id scene, BOOL *stop) {
        NSString *sid = EPGet(scene, @"identifier");
        id settings = EPGet(scene, @"settings");
        SEL fg = NSSelectorFromString(@"isForeground"), ori = NSSelectorFromString(@"interfaceOrientation");
        if (![sid containsString:bid] || ![settings respondsToSelector:fg] || ![settings respondsToSelector:ori]) return;
        if (!((BOOL (*)(id, SEL))objc_msgSend)(settings, fg)) return;
        NSInteger o = ((NSInteger (*)(id, SEL))objc_msgSend)(settings, ori);
        if (UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)o)) { land = YES; *stop = YES; }
    };
    ((void (*)(id, SEL, id))objc_msgSend)(mgr, each, check);
    return land;
}

// Ландшафт по любому из источников
static BOOL EPTrimLandscape(void) {
    UIApplication *app = UIApplication.sharedApplication;
    SEL s = NSSelectorFromString(@"activeInterfaceOrientation");
    if ([app respondsToSelector:s] &&
        UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)((NSInteger (*)(id, SEL))objc_msgSend)(app, s))) return YES;
    // Активные сцены основного экрана (внешние дисплеи всегда альбомные — их пропускаем)
    for (UIScene *c in app.connectedScenes) {
        if (c.activationState != UISceneActivationStateForegroundActive || ![c isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *ws = (UIWindowScene *)c;
        if (ws.screen == UIScreen.mainScreen && UIInterfaceOrientationIsLandscape(ws.interfaceOrientation)) return YES;
    }
    if (EPFrontAppLandscape()) return YES;
    CGSize b = UIScreen.mainScreen.bounds.size;
    if (b.width > b.height) return YES;
    // Полноэкранное видео: SpringBoard остаётся в портрете, а устройство повёрнуто
    return UIDeviceOrientationIsLandscape(UIDevice.currentDevice.orientation);
}

#pragma mark - EPWindow

@interface EPWindow : UIWindow
@end

@implementation EPWindow
// Пропускаем касания мимо наших вью в приложения под окном
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self || hit == self.rootViewController.view) return nil;
    return hit;
}
@end

#pragma mark - EPCell

@interface EPCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *icon, *badge;
@property (nonatomic, strong) UILabel *name;
- (void)setBid:(NSString *)bid name:(NSString *)n side:(CGFloat)s mode:(NSInteger)m large:(BOOL)large; // mode: 0 нет, 1 "–", 2 "+", 3 уже добавлено
@end

@implementation EPCell { CGFloat _s; }
- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f];
    if (!self) return nil;
    // Иконка со скруглением continuous, как на рабочем столе
    _icon = [UIImageView new]; _icon.clipsToBounds = YES; _icon.layer.cornerCurve = kCACornerCurveContinuous;
    // Подпись в одну строку системным шрифтом
    _name = [UILabel new]; _name.font = [UIFont systemFontOfSize:11];
    _name.textAlignment = NSTextAlignmentCenter; _name.lineBreakMode = NSLineBreakByTruncatingTail; _name.textColor = UIColor.labelColor;
    // Бейдж редактирования
    _badge = [UIImageView new]; _badge.layer.cornerRadius = 10; _badge.clipsToBounds = YES;
    _badge.contentMode = UIViewContentModeCenter; _badge.tintColor = UIColor.whiteColor;
    for (UIView *v in @[_icon, _name, _badge]) [self.contentView addSubview:v];
    return self;
}
- (void)setBid:(NSString *)bid name:(NSString *)n side:(CGFloat)s mode:(NSInteger)m large:(BOOL)large {
    _s = s;
    UIImage *i = EPIcon(bid, s);
    self.icon.image = i;
    self.icon.backgroundColor = i ? UIColor.clearColor : UIColor.systemGray4Color; // заглушка без иконки
    self.icon.layer.cornerRadius = s * 0.225; // пропорция радиуса иконки iOS
    self.name.text = n;
    self.name.hidden = large; // крупные иконки идут без подписей
    self.accessibilityLabel = n; self.isAccessibilityElement = YES; // VoiceOver знает имя и без подписи
    self.badge.hidden = (m == 0 || m == 3);
    UIImageSymbolConfiguration *c = [UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightBold];
    self.badge.image = [UIImage systemImageNamed:(m == 1 ? @"minus" : @"plus") withConfiguration:c];
    self.badge.backgroundColor = m == 1 ? UIColor.systemRedColor : UIColor.systemBlueColor;
    self.contentView.alpha = m == 3 ? 0.4 : 1; // уже добавленные полупрозрачные
    [self setNeedsLayout];
}
// Ручная вёрстка: дешевле Auto Layout при прокрутке
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    _icon.frame = CGRectMake((w - _s) / 2, 0, _s, _s);
    _name.frame = CGRectMake(0, _s + 4, w, 14);
    _badge.frame = CGRectMake(CGRectGetMinX(_icon.frame) - 6, -6, 20, 20);
}
@end

#pragma mark - Интерфейсы контроллеров

@interface EPRootViewController : UIViewController
@end

@interface EPController : NSObject <UICollectionViewDataSource, UICollectionViewDelegate, UITextFieldDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, strong) EPWindow *window;
@property (nonatomic, strong) UIView *dim, *capShadow, *hit, *capsule;
@property (nonatomic, strong) UIVisualEffectView *panel, *card;
@property (nonatomic, strong) UICollectionView *pinned, *grid;
@property (nonatomic, strong) UISearchTextField *search;
@property (nonatomic, strong) UILabel *cardCaption;
@property (nonatomic, strong) UIButton *editB, *gridB;
@property (nonatomic, assign) EPSide side;
@property (nonatomic, assign) EPTheme theme;
@property (nonatomic, assign) CGFloat verticalPos, stripH, stripW, stripA;
@property (nonatomic, assign) BOOL largeIcons;
@property (nonatomic, assign) BOOL homeLarge; // «Крупные» на рабочем столе
@property (nonatomic, assign) BOOL enabled, opened, closing, editing, cardOn, dragging, reordering, asleep, landscape;
@property (nonatomic, copy) NSString *darkStart, *darkEnd;
@property (nonatomic, copy) NSArray<NSString *> *apps;
@property (nonatomic, copy) NSArray<NSDictionary *> *items;
@property (nonatomic, assign) int tokLock, tokBlank;
@property (nonatomic, strong) id sceneObserver;
+ (instancetype)shared;
- (void)start;
- (void)layout;
- (void)syncStyle;
- (void)orientationChanged;
- (void)closePanelAnimated:(BOOL)animated;
@end

#pragma mark - EPRootViewController

@implementation EPRootViewController
- (void)loadView { UIView *v = [UIView new]; v.backgroundColor = UIColor.clearColor; self.view = v; }
- (void)viewDidLayoutSubviews { [super viewDidLayoutSubviews]; [[EPController shared] layout]; }
// Контракт UIKit: окно твика всегда портретное, поэтому координаты не пересчитываются при повороте
- (BOOL)shouldAutorotate { return NO; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskPortrait; }
// Срабатывает только без override стиля; основная синхронизация — в openPanel/reload
- (void)traitCollectionDidChange:(UITraitCollection *)prev {
    [super traitCollectionDidChange:prev];
    if (prev.userInterfaceStyle != self.traitCollection.userInterfaceStyle) [[EPController shared] syncStyle];
}
@end

@implementation EPController

#pragma mark - Жизненный цикл

+ (instancetype)shared {
    static EPController *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [EPController new]; });
    return c;
}
- (UIView *)root { return self.window.rootViewController.view; }

- (void)start {
    if (self.window) return;
    UIWindowScene *scene = EPFindScene();
    if (!scene) { // сцены ещё нет: ждём событие UIKit, а не опрашиваем по таймеру
        if (self.sceneObserver) return;
        __weak typeof(self) weakSelf = self;
        self.sceneObserver = [NSNotificationCenter.defaultCenter addObserverForName:UISceneDidActivateNotification
            object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { [weakSelf start]; }];
        return;
    }
    if (self.sceneObserver) { [NSNotificationCenter.defaultCenter removeObserver:self.sceneObserver]; self.sceneObserver = nil; }
    [self loadPrefs];
    self.window = [[EPWindow alloc] initWithWindowScene:scene];
    self.window.windowLevel = EP_LEVEL;
    self.window.backgroundColor = UIColor.clearColor;
    self.window.rootViewController = [EPRootViewController new];
    [self observe];
    self.window.hidden = NO;
    [self build];
    [self sleepCheck];         // старт мог произойти на заблокированном экране
    [self orientationChanged]; // или в ландшафте
}

// Только подписки на события: в покое код твика не выполняется
- (void)observe {
    __weak typeof(self) weakSelf = self;
    int t = 0;
    notify_register_dispatch(EP_NOTIFY, &t, dispatch_get_main_queue(), ^(int x) { [weakSelf reload]; });
    notify_register_dispatch("com.apple.springboard.lockstate", &t, dispatch_get_main_queue(), ^(int x) { [weakSelf sleepCheck]; });
    self.tokLock = t;
    notify_register_dispatch("com.apple.springboard.hasBlankedScreen", &t, dispatch_get_main_queue(), ^(int x) { [weakSelf sleepCheck]; });
    self.tokBlank = t;
    // Darwin-уведомления приходят раньше, чем SpringBoard обновит модель: только сбрасываем кэши
    void (^invalidate)(int) = ^(int x) { [EPIcons() removeAllObjects]; }; // список не обнуляем
    notify_register_dispatch("com.apple.mobile.application_installed", &t, dispatch_get_main_queue(), invalidate);
    notify_register_dispatch("com.apple.mobile.application_uninstalled", &t, dispatch_get_main_queue(), invalidate);

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    NSOperationQueue *q = NSOperationQueue.mainQueue;
    // Это уведомление SpringBoard шлёт уже после регистрации приложения, задержка не нужна
    [nc addObserverForName:@"SBInstalledApplicationsDidChangeNotification" object:nil queue:q
                usingBlock:^(NSNotification *n) { [weakSelf appsChanged]; }];
    [UIDevice.currentDevice beginGeneratingDeviceOrientationNotifications];
    for (NSString *name in @[@"SBActiveInterfaceOrientationDidChangeNotification",
                             UIApplicationDidChangeStatusBarOrientationNotification, UIDeviceOrientationDidChangeNotification,
                             UIApplicationDidBecomeActiveNotification]) // страховка возврата полоски
        [nc addObserverForName:name object:nil queue:q usingBlock:^(NSNotification *n) { [weakSelf orientationChanged]; }];
    [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:q
                usingBlock:^(NSNotification *n) { [EPIcons() removeAllObjects]; }];
    // Смена языка/региона: имена и иконки перестраиваются в фоне
    [nc addObserverForName:NSCurrentLocaleDidChangeNotification object:nil queue:q
                usingBlock:^(NSNotification *n) { [weakSelf appsChanged]; }];
    // Смена вида значков на рабочем столе (тонирование, тёмные)
    for (NSString *name in @[@"SBHIconImageAppearanceDidChangeNotification", @"SBIconImageStyleDidChangeNotification"])
        [nc addObserverForName:name object:nil queue:q usingBlock:^(NSNotification *n) {
            [EPIcons() removeAllObjects];
            [weakSelf redrawIcons];
        }];
}

#pragma mark - Настройки и тема

- (void)loadPrefs {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:EP_SUITE];
    id v;
    v = [d objectForKey:@"enabled"]; self.enabled = v ? [v boolValue] : YES;
    self.largeIcons = [d boolForKey:@"largeIcons"]; // по умолчанию NO
    NSInteger theme = [d integerForKey:@"theme"];
    self.theme = (theme >= EPThemeSystem && theme <= EPThemeSchedule) ? (EPTheme)theme : EPThemeSystem;
    gSystemTheme = self.theme == EPThemeSystem;
    self.darkStart = [d stringForKey:@"darkStart"] ?: @"21:00";
    self.darkEnd = [d stringForKey:@"darkEnd"] ?: @"07:00";
    v = [d objectForKey:@"side"]; self.side = (v && [v integerValue] == EPSideLeft) ? EPSideLeft : EPSideRight;
    // Значения ограничиваются: plist могли отредактировать вручную
    v = [d objectForKey:@"verticalPos"]; self.verticalPos = v ? MIN(1, MAX(0, [v doubleValue])) : 0.5;
    self.apps = EPSplit([d stringForKey:@"apps"] ?: @"com.apple.mobilesafari,com.apple.camera,com.apple.mobilenotes,com.apple.calculator,com.apple.MobileSMS");
    v = [d objectForKey:@"stripHeight"]; self.stripH = v ? MIN(140, MAX(40, [v doubleValue])) : 68;
    v = [d objectForKey:@"stripWidth"]; self.stripW = v ? MIN(14, MAX(4, [v doubleValue])) : 4.5;
    v = [d objectForKey:@"stripAlpha"]; self.stripA = v ? MIN(1, MAX(0.2, [v doubleValue])) : 0.55;
}
// Сохраняем только то, что меняется жестами внутри SpringBoard
- (void)save {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:EP_SUITE];
    [d setObject:[self.apps componentsJoinedByString:@","] forKey:@"apps"];
    [d setInteger:self.side forKey:@"side"];
    [d setDouble:self.verticalPos forKey:@"verticalPos"];
}
- (UIUserInterfaceStyle)effectiveStyle {
    switch (self.theme) {
        case EPThemeLight: return UIUserInterfaceStyleLight;
        case EPThemeDark: return UIUserInterfaceStyleDark;
        case EPThemeSchedule:
            return EPIsDarkBySchedule(self.darkStart, self.darkEnd) ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
        case EPThemeSystem: break;
    }
    return UIScreen.mainScreen.traitCollection.userInterfaceStyle; // оформление SpringBoard
}
- (void)applyTheme {
    gStyle = [self effectiveStyle]; // до override: колбэк UIKit увидит уже новое значение
    // «Как в системе» — без override, тогда UIKit сам присылает traitCollectionDidChange:
    UIUserInterfaceStyle forced = self.theme == EPThemeSystem ? UIUserInterfaceStyleUnspecified : gStyle;
    if (self.window.overrideUserInterfaceStyle != forced) self.window.overrideUserInterfaceStyle = forced;
}
// Перерисовка видимых ячеек кроссфейдом: картинки рендерятся синхронно, пустых кадров нет
- (void)redrawIcons {
    for (UICollectionView *cv in @[self.pinned ?: (id)NSNull.null, self.grid ?: (id)NSNull.null]) {
        if (![cv isKindOfClass:UICollectionView.class]) continue;
        [UIView transitionWithView:cv duration:0.2
                           options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction
                        animations:^{ [cv reloadData]; } completion:nil];
    }
}
// Кэш не сбрасываем: стиль входит в ключ. applyTheme вызывается всегда, чтобы снять старый override
- (void)syncStyle {
    if (!self.window) return;
    UIUserInterfaceStyle old = gStyle;
    [self applyTheme];
    if (gStyle != old) [self redrawIcons];
}
// Изменение настроек из Preferences, без респринга
- (void)reload {
    [self loadPrefs];
    [self syncStyle];
    [self applyState];
    [self collapseNow];
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.3 animations:^{ [weakSelf layout]; }];
}

#pragma mark - Состояние и поворот

// Экран погас или устройство заблокировано: UI полностью спит
- (void)sleepCheck {
    uint64_t locked = 0, blanked = 0;
    notify_get_state(self.tokLock, &locked);
    notify_get_state(self.tokBlank, &blanked);
    self.asleep = (locked != 0 || blanked != 0);
    [self applyState];
    if (!self.asleep) [self syncStyle]; // пробуждение: полоска получает актуальную тему без таймеров
}
- (void)applyState {
    BOOL visible = self.enabled && !self.asleep && !self.landscape;
    self.window.hidden = !visible;
    if (!visible) [self collapseNow];
}
- (void)orientationChanged {
    if (!self.window) return;
    if (EPTrimLandscape()) { // ландшафт: мгновенно сворачиваемся и прячем окно
        [self collapseNow];
        self.landscape = YES;
        self.window.hidden = YES;
        return;
    }
    // Портрет: состояние восстанавливается всегда, анимация — только если были скрыты
    BOOL comeback = self.landscape || self.window.hidden;
    BOOL visible = self.enabled && !self.asleep;
    self.landscape = NO;
    UIView *root = [self root];
    __weak typeof(self) weakSelf = self;
    [UIView performWithoutAnimation:^{
        if (comeback) root.alpha = 0;
        [weakSelf layoutCapsule];
        if (comeback && !weakSelf.opened) {
            CGFloat tx = weakSelf.side == EPSideLeft ? -kEPPeek : kEPPeek;
            weakSelf.capsule.transform = weakSelf.capShadow.transform = CGAffineTransformMakeTranslation(tx, 0);
        }
        weakSelf.window.hidden = !visible;
    }];
    if (!comeback || !visible) { root.alpha = 1; return; }
    // Мягкий выезд из-за края
    [UIView animateWithDuration:0.28 delay:0 usingSpringWithDamping:0.85 initialSpringVelocity:0.4
                        options:UIViewAnimationOptionAllowUserInteraction animations:^{
        weakSelf.capsule.transform = weakSelf.capShadow.transform = CGAffineTransformIdentity;
        root.alpha = 1;
    } completion:nil];
}

#pragma mark - Построение полоски

- (void)build {
    UIView *root = [self root];
    // Затемнение под панелью: тап или свайп закрывает
    self.dim = [[UIView alloc] initWithFrame:root.bounds];
    self.dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.dim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.12]; self.dim.alpha = 0; self.dim.hidden = YES;
    [self.dim addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dimTapped)]];
    [self.dim addGestureRecognizer:[self backPan]];
    [root addSubview:self.dim];
    // Тень отдельным слоем: у капсулы включён clipsToBounds
    self.capShadow = [UIView new];
    self.capShadow.userInteractionEnabled = NO;
    self.capShadow.layer.shadowColor = UIColor.blackColor.CGColor; self.capShadow.layer.shadowOpacity = 0.12;
    self.capShadow.layer.shadowOffset = CGSizeMake(0, 1); self.capShadow.layer.shadowRadius = 2;
    [root addSubview:self.capShadow];
    // Плоский вью без блюра: нулевая нагрузка на GPU в покое
    self.capsule = [UIView new];
    self.capsule.backgroundColor = [UIColor.labelColor colorWithAlphaComponent:0.32]; // динамический цвет следует теме
    self.capsule.layer.cornerCurve = kCACornerCurveContinuous;
    self.capsule.clipsToBounds = YES; self.capsule.userInteractionEnabled = NO;
    [root addSubview:self.capsule];
    // Прозрачная зона касания шире полоски
    self.hit = [UIView new]; self.hit.backgroundColor = UIColor.clearColor;
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(capDrag:)];
    lp.minimumPressDuration = 0.35;
    UITapGestureRecognizer *tp = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(capTap)];
    [tp requireGestureRecognizerToFail:lp];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(capPan:)];
    pan.delegate = self; pan.cancelsTouchesInView = YES; // направление проверяется до начала жеста
    for (UIGestureRecognizer *g in @[lp, tp, pan]) [self.hit addGestureRecognizer:g];
    [root addSubview:self.hit];
    [self applyTheme];
    [self layout];
}

#pragma mark - Геометрия

// В «Как в системе» размер диктует рабочий стол, иначе — тумблер
- (BOOL)isEffectiveLargeIcons { return self.theme == EPThemeSystem ? self.homeLarge : self.largeIcons; }
- (CGFloat)panelWidth { return [self isEffectiveLargeIcons] ? kEPPanelWidthBig : kEPPanelWidth; }
// Зона касания вдоль края, по вертикали в пределах Safe Area
- (CGRect)hitFrame {
    CGSize b = [self root].bounds.size; UIEdgeInsets s = self.window.safeAreaInsets;
    CGFloat h = self.stripH + 2 * kEPHitPadding;
    CGFloat top = s.top + kEPSafeGap, usable = (b.height - s.bottom - kEPSafeGap) - top - h;
    CGFloat y = top + MIN(1, MAX(0, self.verticalPos)) * usable;
    return CGRectMake(self.side == EPSideLeft ? 0 : b.width - kEPHitWidth, y, kEPHitWidth, h);
}
// Видимый язычок внутри зоны касания
- (CGRect)capsuleFrame {
    CGSize b = [self root].bounds.size; CGRect h = [self hitFrame];
    CGFloat x = self.side == EPSideLeft ? kEPCapInset : b.width - kEPCapInset - self.stripW;
    return CGRectMake(x, h.origin.y + kEPHitPadding, self.stripW, self.stripH);
}
- (CGFloat)panelHeight {
    UIEdgeInsets s = self.window.safeAreaInsets;
    CGFloat avail = [self root].bounds.size.height - s.top - s.bottom - 2 * kEPPanelMargin;
    return MIN(avail, kEPPanelTop + MAX(1, self.apps.count) * ([self isEffectiveLargeIcons] ? kEPRowHeightBig : kEPRowHeight) + kEPPanelBar);
}
// Панель центрируется по полоске и не выходит за Safe Area
- (CGRect)panelFrame {
    CGSize b = [self root].bounds.size; UIEdgeInsets s = self.window.safeAreaInsets;
    CGFloat h = [self panelHeight], cy = CGRectGetMidY([self capsuleFrame]);
    CGFloat y = MAX(s.top + kEPPanelMargin, MIN(cy - h / 2, b.height - s.bottom - kEPPanelMargin - h));
    CGFloat x = self.side == EPSideLeft ? s.left + kEPPanelMargin : b.width - s.right - kEPPanelMargin - [self panelWidth];
    return CGRectMake(x, y, [self panelWidth], h);
}
// Карточка рядом с панелью, не перекрывая её
- (CGRect)cardFrame {
    CGSize b = [self root].bounds.size; UIEdgeInsets s = self.window.safeAreaInsets; CGRect p = [self panelFrame];
    CGFloat h = MIN(b.height - s.top - s.bottom - 2 * kEPPanelMargin, kEPCardMaxHeight);
    CGFloat x = self.side == EPSideLeft ? CGRectGetMaxX(p) + kEPSafeGap : kEPCardSide;
    CGFloat w = self.side == EPSideLeft ? b.width - kEPCardSide - x : CGRectGetMinX(p) - kEPSafeGap - kEPCardSide;
    CGFloat y = MAX(s.top + kEPPanelMargin, MIN(CGRectGetMidY(p) - h / 2, b.height - s.bottom - kEPPanelMargin - h));
    return CGRectMake(x, y, w, h);
}
- (void)layoutCapsule {
    if (self.dragging || !self.capsule) return;
    CGRect f = [self capsuleFrame], h = [self hitFrame];
    __weak typeof(self) weakSelf = self;
    [UIView performWithoutAnimation:^{ // полоска не «плавает» при перестроениях SpringBoard
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        weakSelf.hit.frame = h;
        weakSelf.capsule.transform = weakSelf.capShadow.transform = CGAffineTransformIdentity;
        weakSelf.capShadow.frame = weakSelf.capsule.frame = f;
        weakSelf.capsule.layer.cornerRadius = f.size.width / 2;
        // shadowPath избавляет от offscreen-рендера тени
        weakSelf.capShadow.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:weakSelf.capShadow.bounds cornerRadius:f.size.width / 2].CGPath;
        [CATransaction commit];
    }];
    if (!self.opened && !self.closing) self.capsule.alpha = self.capShadow.alpha = self.stripA;
}
- (void)layout {
    if (![self root] || !self.capsule) return;
    BOOL land = EPTrimLandscape();
    if (land || self.landscape) { [self orientationChanged]; return; } // единая точка смены ориентации
    [self layoutCapsule];
    if (self.opened) { self.panel.frame = [self panelFrame]; [self layoutPanelContents]; }
    if (self.cardOn) [self layoutCard];
}

#pragma mark - Жесты полоски

- (void)capTap { [self openPanel]; }
// Свайп от края внутрь открывает панель
- (void)capPan:(UIPanGestureRecognizer *)g {
    if ((g.state != UIGestureRecognizerStateBegan && g.state != UIGestureRecognizerStateChanged) || self.dragging) return;
    CGFloat tx = [g translationInView:g.view].x;
    if ((self.side == EPSideLeft ? tx : -tx) >= kEPOpenSwipe) { g.enabled = NO; g.enabled = YES; [self openPanel]; }
}
// Долгое удержание: перенос полоски к любому краю
- (void)capDrag:(UILongPressGestureRecognizer *)g {
    UIView *root = [self root]; CGPoint p = [g locationInView:root];
    CGSize b = root.bounds.size; UIEdgeInsets s = self.window.safeAreaInsets;
    CGFloat h = self.stripH + 2 * kEPHitPadding;
    __weak typeof(self) weakSelf = self;
    if (g.state == UIGestureRecognizerStateBegan) {
        self.dragging = YES; EPHaptic(UIImpactFeedbackStyleMedium);
        [UIView animateWithDuration:0.2 delay:0 usingSpringWithDamping:0.7 initialSpringVelocity:0 options:0 animations:^{
            weakSelf.capsule.transform = weakSelf.capShadow.transform = CGAffineTransformMakeScale(1.6, 1.12);
            weakSelf.capsule.alpha = weakSelf.capShadow.alpha = 0.9;
        } completion:nil];
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGFloat cx = MIN(b.width - kEPHitWidth / 2, MAX(kEPHitWidth / 2, p.x));
        CGFloat cy = MIN(b.height - s.bottom - kEPSafeGap - h / 2, MAX(s.top + kEPSafeGap + h / 2, p.y));
        self.hit.center = self.capsule.center = self.capShadow.center = CGPointMake(cx, cy);
    } else { // отпустили: прилипаем к ближайшему краю и сохраняем
        CGPoint c = self.hit.center;
        self.side = c.x < b.width / 2 ? EPSideLeft : EPSideRight;
        CGFloat top = s.top + kEPSafeGap, usable = (b.height - s.bottom - kEPSafeGap) - top - h;
        self.verticalPos = MIN(1, MAX(0, (c.y - h / 2 - top) / usable));
        self.dragging = NO; [self save];
        [UIView animateWithDuration:0.3 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0.3 options:0 animations:^{
            CGRect f = [weakSelf capsuleFrame], hf = [weakSelf hitFrame];
            weakSelf.capsule.transform = weakSelf.capShadow.transform = CGAffineTransformIdentity;
            weakSelf.capsule.center = weakSelf.capShadow.center = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
            weakSelf.hit.center = CGPointMake(CGRectGetMidX(hf), CGRectGetMidY(hf));
            weakSelf.capsule.alpha = weakSelf.capShadow.alpha = weakSelf.stripA;
        } completion:^(BOOL x) { [weakSelf layoutCapsule]; }];
    }
}

#pragma mark - Панель

// Создаётся только на время показа
- (void)buildPanel {
    if (self.panel) return;
    self.panel = [[UIVisualEffectView alloc] initWithEffect:EPGlassEffect(UIBlurEffectStyleSystemMaterial)];
    EPStyle(self.panel, kEPCorner); self.panel.hidden = YES;
    UICollectionViewFlowLayout *fl = [UICollectionViewFlowLayout new];
    fl.itemSize = [self isEffectiveLargeIcons] ? CGSizeMake(80, 64) : CGSizeMake(70, 74); fl.minimumLineSpacing = 6; fl.sectionInset = UIEdgeInsetsMake(4, 8, 4, 8);
    self.pinned = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:fl];
    self.pinned.backgroundColor = UIColor.clearColor; self.pinned.showsVerticalScrollIndicator = NO;
    self.pinned.dataSource = self; self.pinned.delegate = self;
    [self.pinned registerClass:EPCell.class forCellWithReuseIdentifier:@"c"];
    // Перестановка иконок в режиме редактирования
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(reorder:)];
    lp.minimumPressDuration = 0.25;
    [self.pinned addGestureRecognizer:lp];
    // Кнопки «редактировать» и «все приложения»
    self.editB = [UIButton buttonWithType:UIButtonTypeSystem]; self.editB.clipsToBounds = YES;
    [self.editB addTarget:self action:@selector(toggleEdit) forControlEvents:UIControlEventTouchUpInside];
    self.gridB = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *c = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold];
    [self.gridB setImage:[UIImage systemImageNamed:@"square.grid.2x2" withConfiguration:c] forState:UIControlStateNormal];
    [self.gridB addTarget:self action:@selector(toggleCard) forControlEvents:UIControlEventTouchUpInside];
    for (UIView *v in @[self.pinned, self.editB, self.gridB]) [self.panel.contentView addSubview:v];
    [self.panel addGestureRecognizer:[self backPan]];
    [[self root] addSubview:self.panel];
}
- (void)refreshButtons {
    UIImageSymbolConfiguration *c = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightBold];
    [self.editB setImage:[UIImage systemImageNamed:self.editing ? @"checkmark" : @"pencil" withConfiguration:c] forState:UIControlStateNormal];
    self.editB.tintColor = self.editing ? UIColor.whiteColor : UIColor.secondaryLabelColor;
    self.editB.backgroundColor = self.editing ? UIColor.systemBlueColor : UIColor.clearColor;
    self.gridB.hidden = self.editing;
    self.gridB.tintColor = self.cardOn ? UIColor.systemBlueColor : UIColor.secondaryLabelColor;
    [self layoutPanelContents];
}
- (void)layoutPanelContents {
    if (!self.panel) return;
    CGFloat w = [self panelWidth]; CGSize sz = [self panelFrame].size;
    CGFloat cy = sz.height - kEPPanelBar / 2, s = self.editing ? 24 : 32, ph = MAX(0, sz.height - kEPPanelTop - kEPPanelBar);
    // bounds/center вместо frame: безопасно при активном transform
    self.pinned.bounds = CGRectMake(0, 0, w, ph); self.pinned.center = CGPointMake(w / 2, kEPPanelTop + ph / 2);
    self.editB.bounds = CGRectMake(0, 0, s, s); self.editB.layer.cornerRadius = s / 2;
    self.editB.center = CGPointMake(self.editing ? w / 2 : w / 2 + 17, cy);
    self.gridB.bounds = CGRectMake(0, 0, 32, 32); self.gridB.center = CGPointMake(w / 2 - 17, cy);
}
- (void)resizePanel {
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.25 animations:^{
        weakSelf.panel.frame = [weakSelf panelFrame];
        [weakSelf layoutPanelContents];
    }];
}
// Выгрузка из памяти: в покое остаётся только полоска
- (void)unloadPanel {
    [self.panel removeFromSuperview];
    self.pinned.dataSource = nil; self.pinned.delegate = nil;
    self.panel = nil; self.pinned = nil; self.editB = nil; self.gridB = nil;
}

#pragma mark - Открытие и закрытие

- (CGAffineTransform)hiddenTransform:(CGFloat)scale slide:(CGFloat)slide {
    CGFloat tx = self.side == EPSideLeft ? -slide : slide;
    return CGAffineTransformConcat(CGAffineTransformMakeScale(scale, scale), CGAffineTransformMakeTranslation(tx, 0));
}
- (void)openPanel {
    if (self.opened || !self.enabled || self.landscape) return;
    self.opened = YES; self.closing = NO;
    if (@available(iOS 18.0, *)) [EPIcons() removeAllObjects]; // вид системных иконок мог измениться
    [self syncStyle]; // смена расписания/системной темы учитывается здесь
    [self pruneApps];
    if (self.theme == EPThemeSystem) self.homeLarge = EPHomeUsesLargeIcons(); // до построения панели
    [self buildPanel];
    [self.pinned reloadData];
    [self refreshButtons];
    self.panel.hidden = NO; self.dim.hidden = NO; self.hit.hidden = YES;
    self.panel.transform = CGAffineTransformIdentity;
    self.panel.frame = [self panelFrame]; // сразу финальный frame, анимируется только transform
    [self layoutPanelContents];
    EPSetShown(self.panel, NO);
    self.panel.transform = [self hiddenTransform:0.90 slide:kEPOpenSlide];
    EPHaptic(UIImpactFeedbackStyleLight);
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.15 animations:^{ weakSelf.capsule.alpha = weakSelf.capShadow.alpha = 0; }];
    [UIView animateWithDuration:0.36 delay:0 usingSpringWithDamping:0.90 initialSpringVelocity:0.35
                        options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        weakSelf.panel.transform = CGAffineTransformIdentity;
        EPSetShown(weakSelf.panel, YES);
        weakSelf.dim.alpha = 1;
    } completion:nil];
}
- (void)closePanelAnimated:(BOOL)animated {
    if (!self.opened) return;
    self.opened = NO; self.closing = YES; self.editing = NO; // closing держит полоску невидимой, пока панель уходит
    [self hideCard];
    __weak typeof(self) weakSelf = self;
    void (^finish)(BOOL) = ^(BOOL f) {
        if (weakSelf.opened) return; // успели открыть снова
        [weakSelf unloadPanel];
        weakSelf.dim.hidden = YES; weakSelf.dim.alpha = 0; weakSelf.closing = NO; weakSelf.hit.hidden = NO;
        weakSelf.capsule.alpha = weakSelf.capShadow.alpha = weakSelf.stripA;
    };
    if (!animated) { [self unloadCard]; finish(YES); return; }
    self.capsule.alpha = self.capShadow.alpha = 0;
    [UIView animateWithDuration:0.34 delay:0 usingSpringWithDamping:0.92 initialSpringVelocity:0.2
                        options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        weakSelf.panel.transform = [weakSelf hiddenTransform:0.90 slide:kEPOpenSlide];
        EPSetShown(weakSelf.panel, NO);
        weakSelf.dim.alpha = 0;
    } completion:finish];
    // Полоска проявляется на месте под конец ухода панели (задержка — часть анимации, не таймер)
    [UIView animateWithDuration:0.18 delay:0.14 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        weakSelf.capsule.alpha = weakSelf.capShadow.alpha = weakSelf.stripA;
    } completion:nil];
}
// Мгновенное сворачивание: блокировка, поворот, настройки
- (void)collapseNow {
    self.opened = NO; self.closing = NO; self.editing = NO; self.cardOn = NO;
    [self unloadCard]; [self unloadPanel];
    self.dim.hidden = YES; self.dim.alpha = 0; self.hit.hidden = NO;
    self.capsule.alpha = self.capShadow.alpha = self.stripA;
}
- (void)dimTapped { [self closePanelAnimated:YES]; }

#pragma mark - Закрытие свайпом

- (UIPanGestureRecognizer *)backPan {
    UIPanGestureRecognizer *p = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(swipeBack:)];
    p.delegate = self;
    return p;
}
// capPan: горизонтально внутрь экрана; backPan: горизонтально к краю
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if (![g isKindOfClass:UIPanGestureRecognizer.class]) return YES;
    CGPoint v = [(UIPanGestureRecognizer *)g velocityInView:g.view];
    if (g.view == self.hit) {
        BOOL inward = self.side == EPSideLeft ? v.x > 0 : v.x < 0;
        return inward && fabs(v.x) > fabs(v.y); // вертикальное движение — сразу NO
    }
    if (self.editing || self.reordering) return NO;
    BOOL toEdge = self.side == EPSideLeft ? v.x < 0 : v.x > 0;
    return toEdge && fabs(v.x) > fabs(v.y) * 1.5;
}
// Жесты полоски ни с кем не делят касание
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b {
    return a.view != self.hit && b.view != self.hit;
}
- (void)swipeBack:(UIPanGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateChanged || !self.opened) return;
    CGFloat tx = [g translationInView:g.view].x;
    if (self.side == EPSideLeft ? tx < -kEPCloseSwipe : tx > kEPCloseSwipe) {
        g.enabled = NO; g.enabled = YES; // отменяем жест, чтобы не сработал повторно
        [self closePanelAnimated:YES];
    }
}

#pragma mark - Карточка «Все приложения»

- (void)toggleCard { self.cardOn ? [self hideCard] : [self showCard]; [self refreshButtons]; }
- (void)toggleEdit {
    if (self.editing) { self.editing = NO; [self save]; [self hideCard]; } // ✓ сохраняет и закрывает карточку
    else { self.editing = YES; [self showCard]; }
    [self refreshButtons];
    [self.pinned reloadData];
    [self.grid reloadData];
}
- (void)buildCard {
    self.card = [[UIVisualEffectView alloc] initWithEffect:EPGlassEffect(UIBlurEffectStyleSystemMaterial)];
    EPStyle(self.card, kEPCorner);
    // Системное поле поиска
    UISearchTextField *tf = [UISearchTextField new];
    tf.placeholder = EPLoc(@"SEARCH_APPS", @"Search Apps"); tf.font = [UIFont systemFontOfSize:15];
    tf.returnKeyType = UIReturnKeySearch;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.delegate = self;
    [tf addTarget:self action:@selector(searchChanged) forControlEvents:UIControlEventEditingChanged];
    self.search = tf;
    // Заголовок секции
    self.cardCaption = [UILabel new];
    self.cardCaption.text = EPLoc(@"ALL_APPS", @"All Apps");
    self.cardCaption.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    self.cardCaption.textColor = UIColor.secondaryLabelColor;
    // Сетка приложений
    UICollectionViewFlowLayout *fl = [UICollectionViewFlowLayout new];
    fl.minimumLineSpacing = 14; fl.minimumInteritemSpacing = 0; fl.sectionInset = UIEdgeInsetsMake(0, 10, 12, 10);
    self.grid = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:fl];
    self.grid.backgroundColor = UIColor.clearColor; self.grid.dataSource = self; self.grid.delegate = self;
    self.grid.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.grid registerClass:EPCell.class forCellWithReuseIdentifier:@"c"];
    for (UIView *v in @[tf, self.cardCaption, self.grid]) [self.card.contentView addSubview:v];
    [[self root] addSubview:self.card];
    [self refreshItems]; // сразу из кэша
    __weak typeof(self) weakSelf = self;
    EPRefreshApps(^{ [weakSelf refreshItems]; [weakSelf.grid reloadData]; }); // затем актуальный список
}
- (void)layoutCard {
    if (!self.card) return;
    CGRect cf = [self cardFrame];
    self.card.bounds = CGRectMake(0, 0, cf.size.width, cf.size.height); // безопасно при transform
    self.card.center = CGPointMake(CGRectGetMidX(cf), CGRectGetMidY(cf));
    CGFloat w = cf.size.width, y = 12;
    self.search.frame = CGRectMake(12, y, w - 24, 36); y += 48;
    self.cardCaption.frame = CGRectMake(14, y, w - 28, 16); y += 20;
    UICollectionViewFlowLayout *fl = (UICollectionViewFlowLayout *)self.grid.collectionViewLayout;
    fl.itemSize = CGSizeMake(floor((w - 20) / 3), [self isEffectiveLargeIcons] ? 70 : 78); // 3 колонки
    [fl invalidateLayout];
    self.grid.frame = CGRectMake(0, y, w, cf.size.height - y);
}
- (void)showCard {
    if (self.cardOn || !self.opened) return;
    self.cardOn = YES;
    [self unloadCard]; // прежняя карточка могла ещё доигрывать закрытие
    [self buildCard];
    [self layoutCard];
    EPSetShown(self.card, NO);
    self.card.transform = [self hiddenTransform:0.92 slide:kEPCardSlide];
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.36 delay:0 usingSpringWithDamping:0.90 initialSpringVelocity:0.35 options:0 animations:^{
        EPSetShown(weakSelf.card, YES);
        weakSelf.card.transform = CGAffineTransformIdentity;
    } completion:nil];
}
- (void)hideCard {
    if (!self.cardOn) return;
    self.cardOn = NO;
    [self endSearch];
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.32 delay:0
                        options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
        EPSetShown(weakSelf.card, NO);
        weakSelf.card.transform = [weakSelf hiddenTransform:0.92 slide:kEPCardSlide];
    } completion:^(BOOL f) { if (!weakSelf.cardOn) [weakSelf unloadCard]; }];
}
- (void)unloadCard {
    [self endSearch];
    [self.card removeFromSuperview];
    self.card = nil; self.grid = nil; self.search = nil; self.items = nil; self.cardCaption = nil;
}

#pragma mark - Поиск и клавиатура

// Очистить поиск, спрятать клавиатуру, вернуть фокус SpringBoard
- (void)endSearch {
    self.search.text = nil;
    [self.search resignFirstResponder];
    [[self root] endEditing:YES];
    if (self.window.isKeyWindow) { [self.window resignKeyWindow]; [gPrevKey makeKeyWindow]; }
    gPrevKey = nil;
}
- (void)refreshItems {
    NSString *q = self.search.text ?: @"";
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *d in gApps) {
        if (q.length && [d[@"name"] rangeOfString:q options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location == NSNotFound) continue;
        [out addObject:d];
    }
    self.items = out;
}
- (void)searchChanged { [self refreshItems]; [self.grid reloadData]; }
// Окно твика становится ключевым только на время ввода, иначе клавиатура не появится
- (void)textFieldDidBeginEditing:(UITextField *)tf {
    for (UIWindow *w in self.window.windowScene.windows) if (w.isKeyWindow && w != self.window) gPrevKey = w;
    [self.window makeKeyWindow];
}
- (BOOL)textFieldShouldReturn:(UITextField *)tf { [tf resignFirstResponder]; return YES; }

#pragma mark - Установка, удаление и запуск приложений

// Убираем из панели удалённые приложения
- (void)pruneApps {
    id ctl = [objc_getClass("SBApplicationController") sharedInstance];
    if (![ctl respondsToSelector:@selector(allApplications)] || ![ctl allApplications].count) return; // не готово
    NSMutableArray *m = [NSMutableArray array];
    for (NSString *b in self.apps) if ([ctl applicationWithBundleIdentifier:b]) [m addObject:b];
    if (m.count == self.apps.count) return;
    self.apps = m;
    [self save];
}
- (void)appsChanged {
    [EPIcons() removeAllObjects];
    __weak typeof(self) weakSelf = self;
    EPRefreshApps(^{
        [weakSelf pruneApps];
        [weakSelf.pinned reloadData];
        if (weakSelf.opened) [weakSelf resizePanel];
        if (weakSelf.cardOn) { [weakSelf refreshItems]; [weakSelf.grid reloadData]; }
    });
}
- (void)launch:(NSString *)bid {
    [self closePanelAnimated:YES];
    SpringBoard *sb = (SpringBoard *)UIApplication.sharedApplication;
    if ([sb respondsToSelector:@selector(launchApplicationWithIdentifier:suspended:)]) {
        [sb launchApplicationWithIdentifier:bid suspended:NO];
    } else { // запасной путь через LaunchServices
        id ws = [objc_getClass("LSApplicationWorkspace") defaultWorkspace];
        if ([ws respondsToSelector:@selector(openApplicationWithBundleID:)]) [ws openApplicationWithBundleID:bid];
    }
}

#pragma mark - Коллекции

- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)s {
    return cv == self.pinned ? self.apps.count : self.items.count;
}
- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)i {
    EPCell *c = [cv dequeueReusableCellWithReuseIdentifier:@"c" forIndexPath:i];
    if (cv == self.pinned) {
        NSString *b = self.apps[i.item];
        [c setBid:b name:EPName(b) side:([self isEffectiveLargeIcons] ? 60 : 52) mode:self.editing ? 1 : 0 large:[self isEffectiveLargeIcons]];
    } else {
        NSDictionary *d = self.items[i.item];
        BOOL added = [self.apps containsObject:d[@"id"]];
        [c setBid:d[@"id"] name:d[@"name"] side:([self isEffectiveLargeIcons] ? 66 : 56) mode:self.editing ? (added ? 3 : 2) : 0 large:[self isEffectiveLargeIcons]];
    }
    return c;
}
- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)i {
    if (cv == self.pinned) {
        if (!self.editing) { [self launch:self.apps[i.item]]; return; }
        NSMutableArray *m = [self.apps mutableCopy]; [m removeObjectAtIndex:i.item]; // удаление по "–"
        self.apps = m; [self save];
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
    NSMutableArray *m = [self.apps mutableCopy];
    NSString *x = m[a.item];
    [m removeObjectAtIndex:a.item];
    [m insertObject:x atIndex:b.item];
    self.apps = m; [self save];
}
// Интерактивное перетаскивание средствами UICollectionView
- (void)reorder:(UILongPressGestureRecognizer *)g {
    if (!self.editing) return;
    UICollectionView *cv = self.pinned;
    CGPoint p = [g locationInView:cv];
    if (g.state == UIGestureRecognizerStateBegan) {
        NSIndexPath *ip = [cv indexPathForItemAtPoint:p];
        if (ip) self.reordering = [cv beginInteractiveMovementForItemAtIndexPath:ip];
    } else if (g.state == UIGestureRecognizerStateChanged) {
        if (self.reordering) [cv updateInteractiveMovementTargetPosition:p];
    } else {
        if (self.reordering) g.state == UIGestureRecognizerStateEnded ? [cv endInteractiveMovement] : [cv cancelInteractiveMovement];
        self.reordering = NO;
    }
}
@end

#pragma mark - Хуки и защита от бутлупа

%hook SpringBoard
- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    dispatch_async(dispatch_get_main_queue(), ^{ // следующий проход runloop: SpringBoard закончил свою инициализацию
        [[EPController shared] start];
        EPRefreshApps(nil); // разовый прогрев списка
        // Единственная отложенная операция: «прожил N секунд» нельзя узнать из события
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kEPGuardSeconds * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            unlink(EP_GUARD_FILE);
        });
    });
}
%end

// Возврат на рабочий стол: перепроверяем ориентацию, чтобы полоска не «зависла» скрытой
%hook SBIconController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    [[EPController shared] orientationChanged];
}
%end

// Свайп вверх за Home Bar сворачивает открытую панель
static void EPHomeBarPulled(void) {
    EPController *c = [EPController shared];
    if (c.opened) [c closePanelAnimated:YES];
}

%group EPHomeBarGesture // сигнатура с andGesture:
%hook SBFluidSwitcherGestureManager
- (void)grabberTongueBeganPulling:(id)tongue withDistance:(double)distance andVelocity:(double)velocity andGesture:(id)gesture {
    EPHomeBarPulled();
    %orig;
}
%end
%end

%group EPHomeBarPlain // старая сигнатура без жеста
%hook SBFluidSwitcherGestureManager
- (void)grabberTongueBeganPulling:(id)tongue withDistance:(double)distance andVelocity:(double)velocity {
    EPHomeBarPulled();
    %orig;
}
%end
%end

%ctor {
    if (access(EP_OFF_FILE, F_OK) == 0) return; // твик отключён защитой
    int fails = 0;
    FILE *f = fopen(EP_GUARD_FILE, "r");
    if (f) { if (fscanf(f, "%d", &fails) != 1) fails = 1; fclose(f); }
    if (fails >= kEPMaxFails) {
        unlink(EP_GUARD_FILE);
        int fd = open(EP_OFF_FILE, O_CREAT | O_WRONLY, 0644);
        if (fd >= 0) close(fd);
        return;
    }
    f = fopen(EP_GUARD_FILE, "w"); // счётчик пишется до установки хуков
    if (f) { fprintf(f, "%d", fails + 1); fclose(f); }
    %init;
    // Приватный API: хук ставится, только если класс и метод существуют
    Class gm = objc_getClass("SBFluidSwitcherGestureManager");
    if (gm && class_getInstanceMethod(gm, NSSelectorFromString(@"grabberTongueBeganPulling:withDistance:andVelocity:andGesture:"))) {
        %init(EPHomeBarGesture);
    } else if (gm && class_getInstanceMethod(gm, NSSelectorFromString(@"grabberTongueBeganPulling:withDistance:andVelocity:"))) {
        %init(EPHomeBarPlain);
    }
}
