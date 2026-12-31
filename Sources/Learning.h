#import "Candidate.h"

typedef NS_ENUM(NSInteger, WordPreference) {
    WordLower = -1, WordDefault = 0, WordPin = 1, WordForget = 2
};

// One bounded, local store per process. Only Session supplies confirmed choices.
@interface LearnedWords : NSObject
@property(nonatomic) BOOL paused;
@property(nonatomic, readonly) NSUInteger generation;
@property(nonatomic, readonly) NSUInteger epoch;
+ (instancetype)localStore;
- (instancetype)initWithPath:(NSString *)path;
- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items input:(NSString *)input;
- (void)record:(NSDictionary<NSString *,NSString *> *)entries;
- (NSArray<NSString *> *)frequentPhrases;
// Active 2..6-char learned/pinned pure-Chinese phrases mapped as code -> @[word, @(cost)] (nil when paused/empty).
- (NSDictionary<NSString *, NSArray *> *)activePhraseEntries;
- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items input:(NSString *)input
                   application:(NSString *)app previous:(NSString *)previous;
- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items input:(NSString *)input
                   application:(NSString *)app previous:(NSString *)previous strongContext:(BOOL)strong;
- (void)record:(NSDictionary<NSString *,NSString *> *)entries code:(NSString *)code
   application:(NSString *)app previous:(NSString *)previous;
- (BOOL)performBatch:(void (^)(void))block;
- (NSString *)predictionAfter:(NSString *)word application:(NSString *)app;
- (BOOL)setPreference:(WordPreference)action code:(NSString *)code word:(NSString *)word;
#if TARGET_OS_OSX
- (NSArray<NSArray<NSString *> *> *)managedWordsMatching:(NSString *)query;
#endif
- (BOOL)erase;
@end
