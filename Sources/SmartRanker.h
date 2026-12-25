#import "Engine.h"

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
@end
