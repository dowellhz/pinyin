#import "QPSharedConfig.h"
#import <CoreFoundation/CoreFoundation.h>

NSString *const QPThemeDidChangeNotification = @"QPThemeDidChangeNotification";

static NSString *hostIdentifier(void) {
#ifdef QINGPIN_TESTING
    return @"local.inputmethod.ZiZai.tests";
#else
    return [NSBundle.mainBundle objectForInfoDictionaryKey:@"QPHostIdentifier"];
#endif
}

NSString *QPDarwinThemeChangedNotification(void) {
    return [hostIdentifier() stringByAppendingString:@".settingsChanged"];
}

static NSString *const kDisableSmart = @"DisableSmartRanking";
static NSString *const kDisableCorrections = @"DisableCorrections";
static NSString *const kEnableHaptics = @"EnableHaptics";
static NSString *const kDisableDoubleSpace = @"DisableDoubleSpacePeriod";
static NSString *const kPauseLearning = @"PauseLearning";
static NSString *const kDisablePredictions = @"DisablePredictions";
static NSString *const kKeyboardTheme = @"KeyboardTheme";
static NSString *const kKeyboardLayoutMode = @"KeyboardLayoutMode";
static NSString *const kT9DockLeft = @"T9DockLeft";

static NSString *const kEraseRequest = @"EraseRequest";
static NSString *const kThemeRevision = @"ThemeRevision";
static NSString *const kLayoutRevision = @"LayoutRevision";

@implementation QPSharedConfig

static NSDictionary *sHostSettings;
static BOOL sHostWriteOK;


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
        sHostSettings = nil;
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
        sHostSettings = nil;
        sTestContainerRoot = nil;
        sTestingActive = NO;
    }
}
#endif

+ (NSUserDefaults *)sharedDefaults {
#ifdef QINGPIN_TESTING
    if (sTestingActive) return sTestDefaults;
#endif
    return NSUserDefaults.standardUserDefaults;
}

+ (NSURL *)settingsURL {
    NSURL *root = nil;
#ifdef QINGPIN_TESTING
    if (sTestingActive) root = sTestContainerRoot;
#endif
    if (!root) {
        NSString *host = hostIdentifier();
        if (!host.length) return nil;
        NSString *group = [@"group." stringByAppendingString:host];
        root = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group];
    }
    return [root URLByAppendingPathComponent:@"KeyboardSettings.plist"];
}

+ (NSArray<NSString *> *)switchKeys {
    return @[kDisableSmart, kDisableCorrections, kEnableHaptics, kDisableDoubleSpace,
             kPauseLearning, kDisablePredictions];
}

+ (BOOL)validSettings:(NSDictionary *)settings {
    for (NSString *key in self.switchKeys) {
        if (![settings[key] isKindOfClass:NSNumber.class]) return NO;
    }
    for (NSString *key in @[kKeyboardTheme, kThemeRevision, kLayoutRevision, kEraseRequest]) {
        if (![settings[key] isKindOfClass:NSString.class]) return NO;
    }
    return [settings[kKeyboardLayoutMode] isKindOfClass:NSNumber.class];
}

+ (void)importSettings:(NSDictionary *)settings host:(BOOL)host {
    NSUserDefaults *local = self.sharedDefaults;
    for (NSString *key in self.switchKeys) {
        if (![settings[key] isEqual:[local objectForKey:key]]) [local setObject:settings[key] forKey:key];
    }
    // A local keyboard choice survives unrelated host changes.
    for (NSString *key in @[kKeyboardTheme, kKeyboardLayoutMode]) {
        NSString *revision = [key isEqual:kKeyboardTheme] ? kThemeRevision : kLayoutRevision;
        if (!host && [settings[revision] isEqual:[local stringForKey:revision]]) continue;
        [local setObject:settings[key] forKey:key];
        [local setObject:settings[revision] forKey:revision];
    }
}

+ (BOOL)writeSettings:(NSDictionary *)settings {
    NSURL *url = self.settingsURL;
    sHostWriteOK = url && [settings writeToURL:url error:nil];
    if (!sHostWriteOK) return NO;
    sHostSettings = [settings copy];
    [self importSettings:settings host:YES];
#ifdef QINGPIN_TESTING
    if (sTestingActive) return YES;
#endif
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)QPDarwinThemeChangedNotification(),
                                         NULL, NULL, true);
    return YES;
}

+ (BOOL)prepareHostSettings {
    NSURL *url = self.settingsURL;
    sHostSettings = @{};
    sHostWriteOK = NO;
    if (!url) return NO;
    NSError *error = nil;
    NSDictionary *settings = [NSDictionary dictionaryWithContentsOfURL:url error:&error];
    if (!settings && [error.domain isEqual:NSCocoaErrorDomain] && error.code == NSFileReadNoSuchFileError) {
        NSMutableDictionary *initial = [@{kKeyboardTheme:self.themeIdentifier,
            kKeyboardLayoutMode:@(self.keyboardLayoutMode), kThemeRevision:NSUUID.UUID.UUIDString,
            kLayoutRevision:NSUUID.UUID.UUIDString, kEraseRequest:@""} mutableCopy];
        for (NSString *key in self.switchKeys) initial[key] = @([self.sharedDefaults boolForKey:key]);
        return [self writeSettings:initial];
    }
    if (![self validSettings:settings]) return NO;
    sHostSettings = settings;
    [self importSettings:settings host:YES];
    sHostWriteOK = YES;
    return YES;
}

+ (BOOL)lastHostWriteSucceeded {
    return sHostWriteOK;
}

+ (BOOL)requestLearningErase {
    if (!sHostSettings.count) { sHostWriteOK = NO; return NO; }
    NSMutableDictionary *next = [sHostSettings mutableCopy];
    next[kEraseRequest] = NSUUID.UUID.UUIDString;
    return [self writeSettings:next];
}

+ (BOOL)applyHostSettingsToStore:(LearnedWords *)store {
    NSURL *url = self.settingsURL;
    NSDictionary *settings = url ? [NSDictionary dictionaryWithContentsOfURL:url error:nil] : nil;
    if (![self validSettings:settings]) {
        store.paused = YES;
        return NO;
    }
    [self importSettings:settings host:NO];
    NSString *request = settings[kEraseRequest];
    if (request.length) {
        NSURL *marker = [self.learnedDatabaseURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"LastErase"];
        NSString *done = marker ? [NSString stringWithContentsOfURL:marker encoding:NSUTF8StringEncoding error:nil] : nil;
        if (![request isEqual:done] && (!marker || ![store erase] ||
            ![request writeToURL:marker atomically:YES encoding:NSUTF8StringEncoding error:nil])) {
            store.paused = YES;
            return NO;
        }
    }
    store.paused = self.learningPaused;
    return YES;
}

+ (void)setPreference:(id)value key:(NSString *)key {
    if (!sHostSettings) {
        [self.sharedDefaults setObject:value forKey:key];
        return;
    }
    if (!sHostSettings.count) {
        sHostWriteOK = NO;
        return;
    }
    NSMutableDictionary *next = [sHostSettings mutableCopy];
    next[key] = value;
    if ([key isEqual:kKeyboardTheme]) next[kThemeRevision] = NSUUID.UUID.UUIDString;
    if ([key isEqual:kKeyboardLayoutMode]) next[kLayoutRevision] = NSUUID.UUID.UUIDString;
    [self writeSettings:next];
}

+ (BOOL)smartRankingEnabled {
    return ![self.sharedDefaults boolForKey:kDisableSmart];
}
+ (void)setSmartRankingEnabled:(BOOL)value {
    [self setPreference:@(!value) key:kDisableSmart];
}

+ (BOOL)correctionsEnabled {
    return ![self.sharedDefaults boolForKey:kDisableCorrections];
}
+ (void)setCorrectionsEnabled:(BOOL)value {
    [self setPreference:@(!value) key:kDisableCorrections];
}

+ (BOOL)hapticsEnabled {
    return [self.sharedDefaults boolForKey:kEnableHaptics];
}
+ (void)setHapticsEnabled:(BOOL)value {
    [self setPreference:@(value) key:kEnableHaptics];
}

+ (BOOL)doubleSpacePeriodEnabled {
    return ![self.sharedDefaults boolForKey:kDisableDoubleSpace];
}
+ (void)setDoubleSpacePeriodEnabled:(BOOL)value {
    [self setPreference:@(!value) key:kDisableDoubleSpace];
}

+ (BOOL)learningPaused {
    return [self.sharedDefaults boolForKey:kPauseLearning];
}
+ (void)setLearningPaused:(BOOL)value {
    [self setPreference:@(value) key:kPauseLearning];
}

+ (BOOL)predictionsEnabled {
    return ![self.sharedDefaults boolForKey:kDisablePredictions];
}
+ (void)setPredictionsEnabled:(BOOL)value {
    [self setPreference:@(!value) key:kDisablePredictions];
}

+ (NSString *)themeIdentifier {
    NSString *val = [self.sharedDefaults stringForKey:kKeyboardTheme];
    return val.length ? val : @"default";
}

+ (void)setThemeIdentifier:(NSString *)value {
    NSString *norm = value.length ? value : @"default";
    if (!sHostSettings && [norm isEqualToString:self.themeIdentifier]) return;
    [self setPreference:norm key:kKeyboardTheme];
    if (!sHostSettings || sHostWriteOK) [NSNotificationCenter.defaultCenter postNotificationName:QPThemeDidChangeNotification object:norm];
}

+ (QPKeyboardLayoutMode)keyboardLayoutMode {
    NSInteger val = [self.sharedDefaults integerForKey:kKeyboardLayoutMode];
    return (val == QPKeyboardLayout9Key) ? QPKeyboardLayout9Key : QPKeyboardLayout26Key;
}

+ (void)setKeyboardLayoutMode:(QPKeyboardLayoutMode)value {
    QPKeyboardLayoutMode norm = (value == QPKeyboardLayout9Key) ? QPKeyboardLayout9Key : QPKeyboardLayout26Key;
    if (!sHostSettings && norm == self.keyboardLayoutMode) return;
    [self setPreference:@(norm) key:kKeyboardLayoutMode];
    if (!sHostSettings || sHostWriteOK) [NSNotificationCenter.defaultCenter postNotificationName:QPThemeDidChangeNotification object:@(norm)];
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
