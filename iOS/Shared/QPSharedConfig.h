#import <Foundation/Foundation.h>
#import "Learning.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const QPAppGroupIdentifier;
FOUNDATION_EXPORT NSString *const QPThemeDidChangeNotification;
FOUNDATION_EXPORT NSString *const QPDarwinThemeChangedNotification;

typedef NS_ENUM(NSInteger, QPKeyboardLayoutMode) {
    QPKeyboardLayout26Key = 0,
    QPKeyboardLayout9Key = 1
};

@interface QPSharedConfig : NSObject
@property(class, nonatomic, readonly) NSUserDefaults *sharedDefaults;
@property(class, nonatomic) BOOL smartRankingEnabled;
@property(class, nonatomic) BOOL correctionsEnabled;
@property(class, nonatomic) BOOL hapticsEnabled;
@property(class, nonatomic) BOOL doubleSpacePeriodEnabled;
@property(class, nonatomic) BOOL learningPaused;
@property(class, nonatomic) BOOL predictionsEnabled;
@property(class, nonatomic, copy) NSString *themeIdentifier;
@property(class, nonatomic) QPKeyboardLayoutMode keyboardLayoutMode;
@property(class, nonatomic) BOOL t9DockLeft;

+ (nullable LearnedWords *)openLearnedStore;
+ (nullable NSURL *)learnedDatabaseURL;
#ifdef QINGPIN_TESTING
+ (void)configureTestingContainerRoot:(nullable NSURL *)rootURL suiteName:(nullable NSString *)suiteName;
+ (void)tearDownTestingContainer;
#endif
@end

NS_ASSUME_NONNULL_END
