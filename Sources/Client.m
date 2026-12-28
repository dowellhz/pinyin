#import "Client.h"
#import <Carbon/Carbon.h>

static const NSRange current = {NSNotFound, 0};

static NSRange selection(id<IMKTextInput> client) {
    @try { return client.selectedRange; }
    @catch (NSException *exception) { return current; }
}

@implementation Session (Client)
- (void)prepareContextIn:(id<IMKTextInput>)client {
    if (![self needsCursorCheckIn:client]) return;
    NSRange cursor=selection(client);
    if (cursor.length) [self resetContext];
    [self checkCursor:cursor.length ? NSNotFound : cursor.location];
}
- (void)deliverTo:(id<IMKTextInput>)client {
    NSString *commit = self.commit;
    NSString *pending = self.preedit;
    BOOL wasMarked = self.clientMarked;
    if (commit.length) {
        BOOL secure = IsSecureEventInputEnabled();
        BOOL learn = self.learning && !self.learning.paused && !secure;
        BOOL smart = self.ranker.enabled && !secure;
        NSUInteger location = NSNotFound;
        NSRange preCursor = current;
        BOOL queriedCursor = NO;
        if (learn || (smart && !self.terminal)) {
            @try {
                if (wasMarked) {
                    NSRange marked = client.markedRange;
                    if (marked.length) location = marked.location;
                }
                if (location==NSNotFound && smart && !self.terminal && commit.length==1 &&
                    [@" ，。？！：；、" containsString:commit]) {
                    preCursor = client.selectedRange;
                    queriedCursor = YES;
                    if (!preCursor.length) location = preCursor.location;
                }
            } @catch (NSException *exception) {
                // Some editors cannot report their marked range.
            }
        }
        [client insertText:commit replacementRange:current];
        self.clientMarked = NO;
        if (!smart) [self resetContext];
        else if (self.terminal || location==NSNotFound) {
            // A terminal may count display cells, always return zero, or omit
            // ranges. Compare its own post-insertion position on the next key.
            NSRange cursor = (queriedCursor && preCursor.location == NSNotFound && !self.terminal)
                           ? preCursor : selection(client);
            if (cursor.length) [self resetContext];
            else if (self.terminal) [self recordOutput:commit endingAt:cursor.location client:client];
            // Editors without markedRange can still provide a real UTF-16
            // end position. Do not infer adjacency for persistent learning.
            else if (cursor.location<NSNotFound && cursor.location>=commit.length)
                [self recordCommit:commit at:cursor.location-commit.length];
            else [self resetContext];
        } else [self recordCommit:commit at:location];
        if (learn) [self confirmedAt:location];
        else [self breakPhrase];
    }
    // Keep the remaining pinyin marked after a partial selection. Empty marked
    // text is needed on Esc and when Backspace deletes the last character, but
    // never emit a spurious empty setMarkedText when no inline mark was active.
    if (pending.length || (!commit.length && wasMarked)) {
        [client setMarkedText:pending selectionRange:self.preeditSelection
              replacementRange:current];
        self.clientMarked = pending.length > 0;
    }
}
- (void)finishIn:(id<IMKTextInput>)client {
    NSString *pending = self.preedit;
    BOOL wasMarked = self.clientMarked;
    [self clear];
    self.clientMarked = NO;
    if (pending.length) [client insertText:pending replacementRange:current];
    else if (wasMarked) [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:current];
}
@end
