#import "Engine.h"

@interface English : NSObject
- (NSArray<Candidate *> *)completions:(NSString *)input;
- (void)augment:(NSMutableArray<Candidate *> *)items input:(NSString *)input
      fullPinyin:(BOOL)full decode:(NSString *(^)(NSString *))decode;
@end
