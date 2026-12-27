#import "QPSharedConfig.h"

NSString *const QPAppGroupIdentifier = @"group.local.inputmethod.QingPin";

static NSString *const kDisableSmart = @"DisableSmartRanking";
static NSString *const kDisableCorrections = @"DisableCorrections";
static NSString *const kEnableHaptics = @"EnableHaptics";
static NSString *const kDisableDoubleSpace = @"DisableDoubleSpacePeriod";
static NSString *const kPauseLearning = @"PauseLearning";
static NSString *const kDisablePredictions = @"DisablePredictions";

@implementation QPSharedConfig

+ (NSUserDefaults *)sharedDefaults {
    static NSUserDefaults *defaults;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        if ([fm containerURLForSecurityApplicationGroupIdentifier:QPAppGroupIdentifier]) {
            defaults = [[NSUserDefaults alloc] initWithSuiteName:QPAppGroupIdentifier];
        }
        if (!defaults) defaults = NSUserDefaults.standardUserDefaults;
    });
    return defaults;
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

+ (NSURL *)learnedDatabaseURL {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *root = [fm containerURLForSecurityApplicationGroupIdentifier:QPAppGroupIdentifier];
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
