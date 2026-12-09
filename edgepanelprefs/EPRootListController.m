#import <Preferences/PSListController.h>
#import <CoreFoundation/CoreFoundation.h>

@interface EPRootListController : PSListController
@end

@implementation EPRootListController
- (NSArray *)specifiers {
    if (!_specifiers) _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    return _specifiers;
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
