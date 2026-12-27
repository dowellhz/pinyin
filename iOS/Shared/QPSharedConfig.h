#import <Foundation/Foundation.h>
#import "Learning.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const QPAppGroupIdentifier;

@interface QPSharedConfig : NSObject
@property(class, nonatomic, readonly) NSUserDefaults *sharedDefaults;
@property(class, nonatomic) BOOL smartRankingEnabled;
@property(class, nonatomic) BOOL correctionsEnabled;
@property(class, nonatomic) BOOL hapticsEnabled;
@property(class, nonatomic) BOOL doubleSpacePeriodEnabled;
@property(class, nonatomic) BOOL learningPaused;
@property(class, nonatomic) BOOL predictionsEnabled;

+ (nullable LearnedWords *)openLearnedStore;
+ (nullable NSURL *)learnedDatabaseURL;
@end

NS_ASSUME_NONNULL_END
