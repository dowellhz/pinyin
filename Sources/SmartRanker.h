#import "Engine.h"

@class QPRankState;

// Main-thread interface. One instance shared by all IMK clients. Context
// belongs to the calling session and is never kept in the shared model.
@interface SmartRanker : NSObject
- (instancetype)initWithContents:(NSString *)contents;
@property(nonatomic) BOOL enabled;
@property(nonatomic, readonly) NSUInteger generation;
@property(atomic, readonly) BOOL ready;
- (void)warmUp;
// Only at process exit. Wait for outstanding work and model destruction.
- (void)shutdown;
- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items
                         input:(NSString *)input context:(NSString *)context;
// Optional, owned only by a single active Session composition.
- (QPRankState *)newCompositionState;
- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items
                         input:(NSString *)input context:(NSString *)context state:(QPRankState *)state;
@end
