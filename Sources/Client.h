#import <InputMethodKit/InputMethodKit.h>
#import "Session.h"

// The client owns its document. Only touch the current marked range.
@interface Session (Client)
- (void)prepareContextIn:(id<IMKTextInput>)client;
- (void)deliverTo:(id<IMKTextInput>)client;
- (void)finishIn:(id<IMKTextInput>)client;
@end
