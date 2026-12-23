#import "Layout.h"
#import "Session.h"

@interface CandidateStrip : NSView
- (NSRect)prepare:(id<CandidateSource>)source inFrame:(NSRect)visible near:(NSRect)caret;
@end

@interface Panel : NSPanel
- (void)show:(id<CandidateSource>)session near:(NSRect)caret onClick:(void (^)(NSInteger index))onClick;
@end
