#import "Engine.h"

// One bounded, local store per process. Only Session supplies confirmed choices.
@interface LearnedWords : NSObject
@property(nonatomic) BOOL paused;
@property(nonatomic, readonly) NSUInteger generation;
+ (instancetype)localStore;
- (instancetype)initWithPath:(NSString *)path;
- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items input:(NSString *)input;
- (void)record:(NSDictionary<NSString *,NSString *> *)entries;
- (NSArray<NSString *> *)frequentPhrases;
- (BOOL)erase;
@end
