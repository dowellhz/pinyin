#import "Client.h"
#import <Carbon/Carbon.h>

static const NSRange current = {NSNotFound, 0};

@implementation Session (Client)
- (void)prepareContextIn:(id<IMKTextInput>)client {
    if (self.raw.length || !self.context.length) return;
    @try {
        NSRange cursor=client.selectedRange;
        [self checkCursor:cursor.length ? NSNotFound : cursor.location];
    } @catch (NSException *exception) {
        [self resetContext];
    }
}
- (void)deliverTo:(id<IMKTextInput>)client {
    NSString *commit = self.commit;
    NSString *pending = self.preedit;
    if (commit.length) {
        BOOL secure = IsSecureEventInputEnabled();
        BOOL learn = self.learning && !self.learning.paused && !secure;
        BOOL smart = self.ranker.enabled && !secure;
        NSUInteger location = NSNotFound;
        if (learn || smart) {
            @try {
                NSRange marked = client.markedRange;
                if (marked.length) location = marked.location;
                else if (smart && commit.length==1 && [@"，。？！：；、" containsString:commit]) {
                    NSRange cursor=client.selectedRange;
                    if (!cursor.length) location=cursor.location;
                }
            } @catch (NSException *exception) {
                // Some editors cannot report their marked range.
            }
        }
        [client insertText:commit replacementRange:current];
        if (smart) [self recordCommit:commit at:location];
        else [self resetContext];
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
