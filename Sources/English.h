#import "Engine.h"

@interface English : NSObject
- (void)augment:(NSMutableArray<Candidate *> *)items input:(NSString *)input
      fullPinyin:(BOOL)full decode:(NSString *(^)(NSString *))decode;
@end
