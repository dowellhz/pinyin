#import "Client.h"
#import <Carbon/Carbon.h>

static const NSRange current = {NSNotFound, 0};

static NSRange selection(id<IMKTextInput> client) {
    @try { return client.selectedRange; }
    @catch (NSException *exception) { return current; }
}

static void recordSegment(Session *session, id<IMKTextInput> client, NSString *segment,
                          NSUInteger location, BOOL queriedCursor, NSRange preCursor,
                          BOOL learn, BOOL smart, BOOL postInsert) {
    if (!smart) [session resetContext];
    else if (session.terminal || location == NSNotFound) {
        // A terminal may count display cells, always return zero, or omit
        // ranges. Compare its own post-insertion position on the next key.
        NSRange cursor = (queriedCursor && preCursor.location == NSNotFound && !session.terminal)
                       ? preCursor : selection(client);
        if (cursor.length) [session resetContext];
        else if (session.terminal) [session recordOutput:segment endingAt:cursor.location client:client];
        // Editors without markedRange can still provide a real UTF-16 position.
        // Before final insertion the caret sits at the inline mark start; after
        // insertion it sits at the end of the committed text.
        else if (cursor.location < NSNotFound) {
            if (!postInsert)
                [session recordCommit:segment at:cursor.location + session.inlinePrefix.length];
            else if (cursor.location >= segment.length)
                [session recordCommit:segment at:cursor.location - segment.length];
            else [session resetContext];
        } else [session resetContext];
    } else [session recordCommit:segment at:location];
    if (learn) [session confirmedAt:location];
    else [session breakPhrase];
}

@implementation Session (Client)
- (void)prepareContextIn:(id<IMKTextInput>)client {
    if (self.deliveringClient || ![self needsCursorCheckIn:client]) return;
    NSRange cursor=selection(client);
    if (cursor.length) [self resetContext];
    [self checkCursor:cursor.length ? NSNotFound : cursor.location];
}
- (void)deliverTo:(id<IMKTextInput>)client {
    if (self.deliveringClient || !client) return;
    NSString *commit = self.commit;
    NSString *pending = self.preedit ?: @"";
    NSString *oldPrefix = self.inlinePrefix ?: @"";
    BOOL wasMarked = self.clientMarked;

    // Never emit insertText: (compositionend) and setMarkedText: (compositionstart)
    // in the same event turn: web editors (Blink/ProseMirror) process compositionend
    // flushes asynchronously and can enter a DOM reconciliation loop if a new
    // composition starts in the same synchronous IPC batch. Instead, keep partial
    // selections inside one continuous inline marked string like Apple Pinyin.
    if (commit.length && pending.length) {
        BOOL secure = IsSecureEventInputEnabled();
        BOOL learn = self.learning && !self.learning.paused && !secure;
        BOOL smart = self.ranker.enabled && !secure;
        NSUInteger location = NSNotFound;
        if (wasMarked && (learn || (smart && !self.terminal))) {
            @try {
                NSRange marked = client.markedRange;
                if (marked.length && marked.location < NSNotFound - oldPrefix.length)
                    location = marked.location + oldPrefix.length;
            } @catch (NSException *exception) {}
        }
        recordSegment(self, client, commit, location, NO, current, learn, smart, NO);
        NSString *nextPrefix = [oldPrefix stringByAppendingString:commit];
        NSString *fullMarked = [nextPrefix stringByAppendingString:pending];
        NSRange subSel = self.preeditSelection;
        NSRange fullSel = NSMakeRange(nextPrefix.length + subSel.location, subSel.length);
        self.inlinePrefix = nextPrefix;
        self.clientMarked = YES;
        self.markedClientText = fullMarked;
        self.markedClientSelection = fullSel;
        self.deliveringClient = YES;
        @try {
            [client setMarkedText:fullMarked selectionRange:fullSel replacementRange:current];
        } @finally {
            self.deliveringClient = NO;
        }
        return;
    }

    if (commit.length || (oldPrefix.length && !pending.length)) {
        NSString *fullCommit = commit.length ? [oldPrefix stringByAppendingString:commit] : oldPrefix;
        BOOL secure = IsSecureEventInputEnabled();
        BOOL learn = commit.length && self.learning && !self.learning.paused && !secure;
        BOOL smart = commit.length && self.ranker.enabled && !secure;
        NSUInteger location = NSNotFound;
        NSRange preCursor = current;
        BOOL queriedCursor = NO;
        if (commit.length && (learn || (smart && !self.terminal))) {
            @try {
                if (wasMarked) {
                    NSRange marked = client.markedRange;
                    if (marked.length && marked.location < NSNotFound - oldPrefix.length)
                        location = marked.location + oldPrefix.length;
                }
                if (location == NSNotFound && smart && !self.terminal && fullCommit.length == 1 &&
                    [@" ，。？！：；、" containsString:fullCommit]) {
                    preCursor = client.selectedRange;
                    queriedCursor = YES;
                    if (!preCursor.length) location = preCursor.location;
                }
            } @catch (NSException *exception) {
                // Some editors cannot report their marked range.
            }
        }
        [self resetClientState];
        self.deliveringClient = YES;
        @try {
            [client insertText:fullCommit replacementRange:current];
        } @finally {
            self.deliveringClient = NO;
        }
        if (commit.length)
            recordSegment(self, client, commit, location, queriedCursor, preCursor, learn, smart, YES);
        return;
    }

    // Empty marked text is needed on Esc and when Backspace deletes the last
    // character, but never emit a spurious or duplicate setMarkedText call.
    if (pending.length) {
        NSString *fullMarked = oldPrefix.length ? [oldPrefix stringByAppendingString:pending] : pending;
        NSRange subSel = self.preeditSelection;
        NSRange fullSel = NSMakeRange(oldPrefix.length + subSel.location, subSel.length);
        if (wasMarked && [fullMarked isEqualToString:self.markedClientText] &&
            NSEqualRanges(fullSel, self.markedClientSelection)) {
            return;
        }
        self.clientMarked = YES;
        self.markedClientText = fullMarked;
        self.markedClientSelection = fullSel;
        self.deliveringClient = YES;
        @try {
            [client setMarkedText:fullMarked selectionRange:fullSel replacementRange:current];
        } @finally {
            self.deliveringClient = NO;
        }
    } else if (wasMarked) {
        [self resetClientState];
        self.deliveringClient = YES;
        @try {
            [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:current];
        } @finally {
            self.deliveringClient = NO;
        }
    }
}
- (void)finishIn:(id<IMKTextInput>)client {
    if (self.deliveringClient) return;
    NSString *oldPrefix = self.inlinePrefix ?: @"";
    NSString *pending = self.preedit ?: @"";
    NSString *fullPending = oldPrefix.length ? [oldPrefix stringByAppendingString:pending] : pending;
    BOOL wasMarked = self.clientMarked;
    [self clear];
    [self resetClientState];
    if (!client) return;
    self.deliveringClient = YES;
    @try {
        if (fullPending.length) [client insertText:fullPending replacementRange:current];
        else if (wasMarked) [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:current];
    } @finally {
        self.deliveringClient = NO;
    }
}
@end
