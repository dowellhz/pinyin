#import "QPSharedConfig.h"
#import <CoreFoundation/CoreFoundation.h>

NSString *const QPAppGroupIdentifier = @"group.local.inputmethod.QingPin";
NSString *const QPThemeDidChangeNotification = @"QPThemeDidChangeNotification";
NSString *const QPDarwinThemeChangedNotification = @"local.inputmethod.QingPin.themeChanged";

static NSString *const kDisableSmart = @"DisableSmartRanking";
static NSString *const kDisableCorrections = @"DisableCorrections";
static NSString *const kEnableHaptics = @"EnableHaptics";
static NSString *const kDisableDoubleSpace = @"DisableDoubleSpacePeriod";
static NSString *const kPauseLearning = @"PauseLearning";
static NSString *const kDisablePredictions = @"DisablePredictions";
static NSString *const kKeyboardTheme = @"KeyboardTheme";
static NSString *const kKeyboardLayoutMode = @"KeyboardLayoutMode";
static NSString *const kT9DockLeft = @"T9DockLeft";

@implementation QPSharedConfig

#ifdef QINGPIN_TESTING
static NSURL *sTestContainerRoot = nil;
static NSString *sTestSuiteName = nil;
static NSUserDefaults *sTestDefaults = nil;
static BOOL sTestingActive = NO;

+ (void)configureTestingContainerRoot:(nullable NSURL *)rootURL suiteName:(nullable NSString *)suiteName {
    @synchronized(self) {
        if (sTestDefaults && sTestSuiteName.length) {
            [sTestDefaults removePersistentDomainForName:sTestSuiteName];
        }
        sTestContainerRoot = rootURL;
        sTestSuiteName = [suiteName copy];
        if (rootURL && suiteName.length) {
            [NSFileManager.defaultManager createDirectoryAtURL:rootURL
                                   withIntermediateDirectories:YES
                                                    attributes:@{NSFilePosixPermissions: @0700}
                                                         error:nil];
            sTestDefaults = [[NSUserDefaults alloc] initWithSuiteName:suiteName];
            [sTestDefaults removePersistentDomainForName:suiteName];
            sTestingActive = YES;
        } else {
            sTestDefaults = nil;
            sTestingActive = NO;
        }
    }
}

+ (void)tearDownTestingContainer {
    @synchronized(self) {
        if (sTestDefaults && sTestSuiteName.length) {
            [sTestDefaults removePersistentDomainForName:sTestSuiteName];
        }
        if (sTestContainerRoot) {
            [NSFileManager.defaultManager removeItemAtURL:sTestContainerRoot error:nil];
        }
        sTestDefaults = nil;
        sTestSuiteName = nil;
        sTestContainerRoot = nil;
        sTestingActive = NO;
    }
}
#endif

+ (nullable NSUserDefaults *)groupDefaultsIfAvailable {
#ifdef QINGPIN_TESTING
    if (sTestingActive && sTestDefaults) return sTestDefaults;
#endif
    static NSUserDefaults *sGroupDefaults = nil;
    if (sGroupDefaults) return sGroupDefaults;
    @synchronized(self) {
        if (sGroupDefaults) return sGroupDefaults;
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *groupURL = [fm containerURLForSecurityApplicationGroupIdentifier:QPAppGroupIdentifier];
        if (groupURL && [fm isWritableFileAtPath:groupURL.path]) {
            sGroupDefaults = [[NSUserDefaults alloc] initWithSuiteName:QPAppGroupIdentifier];
        }
        return sGroupDefaults;
    }
}

+ (NSUserDefaults *)sharedDefaults {
    NSUserDefaults *grp = [self groupDefaultsIfAvailable];
    return grp ?: NSUserDefaults.standardUserDefaults;
}

+ (BOOL)smartRankingEnabled {
    return ![self.sharedDefaults boolForKey:kDisableSmart];
}
+ (void)setSmartRankingEnabled:(BOOL)value {
    [self.sharedDefaults setBool:!value forKey:kDisableSmart];
}

+ (BOOL)correctionsEnabled {
    return ![self.sharedDefaults boolForKey:kDisableCorrections];
}
+ (void)setCorrectionsEnabled:(BOOL)value {
    [self.sharedDefaults setBool:!value forKey:kDisableCorrections];
}

+ (BOOL)hapticsEnabled {
    return [self.sharedDefaults boolForKey:kEnableHaptics];
}
+ (void)setHapticsEnabled:(BOOL)value {
    [self.sharedDefaults setBool:value forKey:kEnableHaptics];
}

+ (BOOL)doubleSpacePeriodEnabled {
    return ![self.sharedDefaults boolForKey:kDisableDoubleSpace];
}
+ (void)setDoubleSpacePeriodEnabled:(BOOL)value {
    [self.sharedDefaults setBool:!value forKey:kDisableDoubleSpace];
}

+ (BOOL)learningPaused {
    return [self.sharedDefaults boolForKey:kPauseLearning];
}
+ (void)setLearningPaused:(BOOL)value {
    [self.sharedDefaults setBool:value forKey:kPauseLearning];
}

+ (BOOL)predictionsEnabled {
    return ![self.sharedDefaults boolForKey:kDisablePredictions];
}
+ (void)setPredictionsEnabled:(BOOL)value {
    [self.sharedDefaults setBool:!value forKey:kDisablePredictions];
}

+ (NSString *)themeIdentifier {
    NSString *val = [self.sharedDefaults stringForKey:kKeyboardTheme];
    return val.length ? val : @"default";
}

+ (void)setThemeIdentifier:(NSString *)value {
    NSString *norm = value.length ? value : @"default";
    if ([norm isEqualToString:self.themeIdentifier]) return;
    [self.sharedDefaults setObject:norm forKey:kKeyboardTheme];
    [NSNotificationCenter.defaultCenter postNotificationName:QPThemeDidChangeNotification object:norm];
#ifdef QINGPIN_TESTING
    if (sTestingActive) return;
#endif
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)QPDarwinThemeChangedNotification,
                                         NULL, NULL, true);
}

+ (QPKeyboardLayoutMode)keyboardLayoutMode {
    NSInteger val = [self.sharedDefaults integerForKey:kKeyboardLayoutMode];
    return (val == QPKeyboardLayout9Key) ? QPKeyboardLayout9Key : QPKeyboardLayout26Key;
}

+ (void)setKeyboardLayoutMode:(QPKeyboardLayoutMode)value {
    QPKeyboardLayoutMode norm = (value == QPKeyboardLayout9Key) ? QPKeyboardLayout9Key : QPKeyboardLayout26Key;
    if (norm == self.keyboardLayoutMode) return;
    [self.sharedDefaults setInteger:norm forKey:kKeyboardLayoutMode];
    [NSNotificationCenter.defaultCenter postNotificationName:QPThemeDidChangeNotification object:@(norm)];
#ifdef QINGPIN_TESTING
    if (sTestingActive) return;
#endif
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)QPDarwinThemeChangedNotification,
                                         NULL, NULL, true);
}

+ (BOOL)t9DockLeft {
    return [self.sharedDefaults boolForKey:kT9DockLeft];
}

+ (void)setT9DockLeft:(BOOL)value {
    if (value == self.t9DockLeft) return;
    [self.sharedDefaults setBool:value forKey:kT9DockLeft];
}

+ (NSURL *)learnedDatabaseURL {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *root = nil;
#ifdef QINGPIN_TESTING
    if (sTestingActive && sTestContainerRoot) {
        root = sTestContainerRoot;
    }
#endif
    if (!root) {
        root = [fm containerURLForSecurityApplicationGroupIdentifier:QPAppGroupIdentifier];
    }
    if (!root || ![fm isWritableFileAtPath:root.path]) {
        root = [fm URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    }
    if (!root) return nil;
    NSURL *dir = [root URLByAppendingPathComponent:@"QingPin" isDirectory:YES];
    if (![fm createDirectoryAtURL:dir withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions: @0700} error:nil]) {
        return nil;
    }
    return [dir URLByAppendingPathComponent:@"learned.sqlite3"];
}

+ (LearnedWords *)openLearnedStore {
    NSURL *url = [self learnedDatabaseURL];
    if (!url) return nil;
    LearnedWords *store = [[LearnedWords alloc] initWithPath:url.path];
    store.paused = self.learningPaused;
    return store;
}

@end
