#import <Foundation/Foundation.h>

typedef void (^WritingResult)(NSString *text, NSString *error);

@interface WritingTask : NSObject
- (void)start:(NSString *)provider instruction:(NSString *)instruction text:(NSString *)text
        reply:(WritingResult)reply;
- (void)cancel;
@end
