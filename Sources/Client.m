#import "Client.h"
#import <Carbon/Carbon.h>

static const NSRange current = {NSNotFound, 0};

@implementation Session (Client)
- (void)deliverTo:(id<IMKTextInput>)client {
    NSString *commit = self.commit;
    NSString *pending = self.preedit;
    if (commit.length) {
        BOOL learn = self.learning && !self.learning.paused && !IsSecureEventInputEnabled();
        NSUInteger location = NSNotFound;
        if (learn) {
            @try {
                NSRange marked = client.markedRange;
                if (marked.length) location = marked.location;
            } @catch (NSException *exception) {
                // Some editors cannot report their marked range.
            }
        }
        [client insertText:commit replacementRange:current];
        if (learn) [self confirmedAt:location];
        else [self breakPhrase];
    }
    // Keep the remaining pinyin marked after a partial selection. Empty marked
    // text is needed on Esc and when Backspace deletes the last character.
    if (pending.length || !commit.length) {
        [client setMarkedText:pending selectionRange:NSMakeRange(pending.length, 0)
              replacementRange:current];
    }
}
- (void)finishIn:(id<IMKTextInput>)client {
    NSString *pending = self.preedit;
    [self clear];
    if (pending.length) [client insertText:pending replacementRange:current];
}
@end
