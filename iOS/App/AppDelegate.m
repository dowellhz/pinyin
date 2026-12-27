#import "AppDelegate.h"
#import "HomeViewController.h"
#import "QPKeyboardTheme.h"

static UIColor *QPDynamicThemeColor(UIColor *(^resolver)(QPKeyboardTheme *t)) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        BOOL dark = (tc.userInterfaceStyle == UIUserInterfaceStyleDark);
        return resolver([QPKeyboardTheme themeForDark:dark]);
    }];
}

@implementation SceneDelegate

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)connectionOptions {
    (void)session; (void)connectionOptions;
    if (![scene isKindOfClass:UIWindowScene.class]) return;

    UIColor *bgColor = QPDynamicThemeColor(^UIColor *(QPKeyboardTheme *t) { return t.keyboardBackground; });
    UIColor *textColor = QPDynamicThemeColor(^UIColor *(QPKeyboardTheme *t) { return t.keyTextColor; });

    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.backgroundColor = bgColor;
    self.window.tintColor = textColor;
    self.window.rootViewController = [[HomeViewController alloc] init];
    [self.window makeKeyAndVisible];
}

@end

@implementation AppDelegate

- (UISceneConfiguration *)application:(UIApplication *)application
configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession
                              options:(UISceneConnectionOptions *)options {
    (void)application; (void)options;
    UISceneConfiguration *cfg = [[UISceneConfiguration alloc] initWithName:@"Default Configuration"
                                                               sessionRole:connectingSceneSession.role];
    cfg.delegateClass = SceneDelegate.class;
    return cfg;
}

@end
