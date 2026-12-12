#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <CoreFoundation/CoreFoundation.h>

@interface EPRootListController : PSListController
@end

@implementation EPRootListController
- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
        [self updateLargeIconsCell:NO]; // начальное состояние тумблера
    }
    return _specifiers;
}
// «Как в системе»: размер берётся с рабочего стола, тумблер серый
- (void)updateLargeIconsCell:(BOOL)animated {
    PSSpecifier *theme = nil, *large = nil;
    for (PSSpecifier *s in _specifiers) { // массив ещё может быть не привязан к таблице
        NSString *ident = [s propertyForKey:@"id"];
        if ([ident isEqualToString:@"THEME_CELL"]) theme = s;
        else if ([ident isEqualToString:@"LARGE_ICONS_CELL"]) large = s;
    }
    if (!theme || !large) return;
    [large setProperty:@([[self readPreferenceValue:theme] integerValue] != 0) forKey:@"enabled"];
    if (animated) [self reloadSpecifier:large animated:YES];
}
// Сначала запись настройки, потом обновление зависимой ячейки
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    if ([[specifier propertyForKey:@"id"] isEqualToString:@"THEME_CELL"]) [self updateLargeIconsCell:YES];
}
// Сброс позиции полоски: правый край, центр Safe Area
- (void)resetPosition {
    CFStringRef d = CFSTR("com.ilya.edgepanel");
    CFPreferencesSetAppValue(CFSTR("side"), (__bridge CFPropertyListRef)@1, d);
    CFPreferencesSetAppValue(CFSTR("verticalPos"), (__bridge CFPropertyListRef)@0.5, d);
    CFPreferencesAppSynchronize(d);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.ilya.edgepanel/prefschanged"), NULL, NULL, YES);
}
@end
