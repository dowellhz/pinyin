#import "Engine.h"

@interface QPRankState : NSObject
// Valid only for the most recent completed lookup in this composition.
@property(nonatomic,readonly) BOOL strongContext;
@property(nonatomic) BOOL disableCorrections;
// Optional snapshot of active 2..6-char learned/pinned phrases (code -> @[word, @(cost)]) for sentence lattice fusion.
@property(nonatomic,copy) NSDictionary<NSString *, NSArray *> *learnedPhrases;
// Opt-in delivery on the main queue. Superseded keys never publish results.
@property(nonatomic,copy) void (^lateRanking)(NSArray<Candidate *> *,BOOL);
- (void)cancelPending;
@end

// Main-thread interface. One instance shared by all IMK clients. Context
// belongs to the calling session and is never kept in the shared model.
@interface SmartRanker : NSObject
- (instancetype)initWithContents:(NSString *)contents;
@property(nonatomic) BOOL enabled;
@property(nonatomic, readonly) BOOL inMemoryCooldown;
@property(nonatomic, readonly) NSUInteger generation;
@property(atomic, readonly) BOOL ready;
@property(atomic, readonly) BOOL supportsVariants;
- (void)warmUp;
// Unload neural weights immediately and suppress reloading until `seconds` elapse.
- (void)enterMemoryCooldown:(NSTimeInterval)seconds;
// Only at process exit. Wait for outstanding work and model destruction.
- (void)shutdown;
- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items
                         input:(NSString *)input context:(NSString *)context;
// Optional, owned only by a single active Session composition.
- (QPRankState *)newCompositionState;
- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items
                         input:(NSString *)input context:(NSString *)context state:(QPRankState *)state;
@end
