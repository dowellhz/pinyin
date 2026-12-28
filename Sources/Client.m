#import "Client.h"
#import <Carbon/Carbon.h>

static const NSRange current = {NSNotFound, 0};
static NSAttributedStringKey const MarkedClauseAttribute = @"NSMarkedClauseSegment";

static NSRange selection(id<IMKTextInput> client) {
    @try { return client.selectedRange; }
    @catch (NSException *exception) { return current; }
}

#ifdef QINGPIN_TESTING
BOOL (*QPTestSecureInputHook)(void) = NULL;
#endif

static BOOL isSecureInputActive(void) {
#ifdef QINGPIN_TESTING
    if (QPTestSecureInputHook) return QPTestSecureInputHook();
#endif
    return IsSecureEventInputEnabled();
}

static BOOL isPureChineseText(NSString *text) {
    if (!text.length) return NO;
    for (NSUInteger i = 0; i < text.length; ++i) {
        unichar c = [text characterAtIndex:i];
        if (c < 0x4e00 || c > 0x9fff) return NO;
    }
    return YES;
}

static void retractClientMark(id<IMKTextInput> client) {
    if (!client) return;
    @try {
        [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:current];
    } @catch (NSException *exception) {}
}

static void cleanAfterAbort(Session *session, id<IMKTextInput> client) {
    if (!session.clientActive || [session matchesBoundClient:client]) {
        [session discardPendingChoices];
        [session clear];
        [session resetClientState];
    }
}

// Pass an NSAttributedString with explicit underline and clause attributes so
// AppKit, WebKit and Chromium render standard IME underlines instead of falling
// back to markedTextAttributes background highlighting on bare NSString values.
static NSAttributedString *markedPreedit(NSString *prefix, NSString *pending, NSRange subSel) {
    NSString *full = prefix.length ? [prefix stringByAppendingString:pending] : pending;
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:full];
    if (!full.length) return attr;
    if (prefix.length && pending.length) {
        [attr setAttributes:@{NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle),
                              MarkedClauseAttribute: @0}
                      range:NSMakeRange(0, prefix.length)];
        [attr setAttributes:@{NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle),
                              MarkedClauseAttribute: @1}
                      range:NSMakeRange(prefix.length, pending.length)];
    } else {
        [attr setAttributes:@{NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle),
                              MarkedClauseAttribute: @0}
                      range:NSMakeRange(0, full.length)];
    }
    if (subSel.length && NSMaxRange(subSel) <= pending.length) {
        [attr addAttribute:NSUnderlineStyleAttributeName
                     value:@(NSUnderlineStyleThick)
                     range:NSMakeRange(prefix.length + subSel.location, subSel.length)];
    }
    return attr;
}

// Pure in-memory update for committed output only: never queries IMKTextInput or opens SQLite.
static void applyCommittedContext(Session *session, id<IMKTextInput> client, NSString *committed,
                                  NSUInteger startLocation, NSRange postCursor, BOOL smart) {
    if (!smart || !isPureChineseText(committed)) {
        [session resetContext];
        return;
    }
    if (session.terminal || startLocation == NSNotFound) {
        if (postCursor.length) [session resetContext];
        else if (session.terminal) [session recordOutput:committed endingAt:postCursor.location client:client];
        else if (postCursor.location < NSNotFound && postCursor.location >= committed.length)
            [session recordCommit:committed at:postCursor.location - committed.length];
        else [session resetContext];
    } else {
        [session recordCommit:committed at:startLocation];
    }
}

@implementation Session (Client)
- (BOOL)clearIfSecure:(BOOL)secure inClient:(id<IMKTextInput>)client {
    if (!secure) return NO;
    BOOL clearHostMark = !self.deliveringClient && [self ownsMarkInClient:client] && [self matchesBoundClient:client];
    [self discardPendingChoices];
    [self clear];
    [self resetClientState];
    [self purgeIdleState];
    if (clearHostMark) {
        self.deliveringClient = YES;
        @try {
            [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:current];
        } @catch (NSException *exception) {
        } @finally {
            self.deliveringClient = NO;
        }
    }
    return YES;
}

- (BOOL)reconcileDeferredMarkInClient:(id<IMKTextInput>)client hasOrphanHostMark:(BOOL *)outOrphanMark {
    if (outOrphanMark) *outOrphanMark = NO;
    if (self.deliveringClient || !client || !self.clientActive || ![self matchesBoundClient:client]) return NO;
    if (!self.hasActiveComposition || self.terminal) return YES;
    const NSUInteger gen = self.clientGeneration;
    const BOOL hadMarkOnClient = [self ownsMarkInClient:client];
    const NSUInteger expectedLoc = self.markedClientLocation;
    const NSUInteger expectedLen = self.markedClientText.length;
    self.deliveringClient = YES;
    NSRange nowMarked = current;
    BOOL threw = NO;
    @try {
        @try {
            nowMarked = client.markedRange;
        } @catch (NSException *exception) {
            threw = YES;
            nowMarked = current;
        }
        if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
            cleanAfterAbort(self, client);
            return NO;
        }
        if (isSecureInputActive()) {
            [self discardPendingChoices];
            [self clear];
            [self resetClientState];
            [self purgeIdleState];
            if (hadMarkOnClient) retractClientMark(client);
            return NO;
        }
    } @finally {
        self.deliveringClient = NO;
    }
    if (expectedLoc == NSNotFound) {
        if (threw) {
            [self discardPendingChoices];
            [self clear];
            [self resetClientState];
            [self purgeIdleState];
        }
        return YES;
    }
    BOOL intact = (!threw && nowMarked.location == expectedLoc && nowMarked.length == expectedLen);
    if (!intact) {
        if (outOrphanMark && !threw && nowMarked.location != NSNotFound && nowMarked.length > 0) {
            *outOrphanMark = YES;
        }
        [self discardPendingChoices];
        [self clear];
        [self resetClientState];
        [self purgeIdleState];
    }
    return YES;
}

- (void)retractOrphanMarkInClient:(id<IMKTextInput>)client {
    if (self.deliveringClient || !client || !self.clientActive || ![self matchesBoundClient:client]) return;
    self.deliveringClient = YES;
    @try {
        retractClientMark(client);
    } @finally {
        self.deliveringClient = NO;
    }
}

- (BOOL)queryCaretRect:(NSRect *)outRect inClient:(id<IMKTextInput>)client {
    if (outRect) *outRect = NSZeroRect;
    if (self.deliveringClient || !client || !self.clientActive || ![self matchesBoundClient:client]) return NO;
    const NSUInteger gen = self.clientGeneration;
    const BOOL hadMarkOnClient = [self ownsMarkInClient:client];
    self.deliveringClient = YES;
    NSRect caret = NSZeroRect;
    @try {
        @try {
            [client attributesForCharacterIndex:0 lineHeightRectangle:&caret];
        } @catch (NSException *exception) {
            caret = NSZeroRect;
        }
        if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
            cleanAfterAbort(self, client);
            return NO;
        }
        if (isSecureInputActive()) {
            [self discardPendingChoices];
            [self clear];
            [self resetClientState];
            if (hadMarkOnClient) retractClientMark(client);
            return NO;
        }
    } @finally {
        self.deliveringClient = NO;
    }
    if (outRect) *outRect = caret;
    return YES;
}

- (void)prepareContextIn:(id<IMKTextInput>)client {
    if (self.deliveringClient || !client || !self.clientActive ||
        ![self matchesBoundClient:client] || ![self needsCursorCheckIn:client]) return;
    const NSUInteger gen = self.clientGeneration;
    self.deliveringClient = YES;
    NSRange cursor = current;
    @try {
        cursor = selection(client);
    } @finally {
        self.deliveringClient = NO;
    }
    if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
        cleanAfterAbort(self, client);
        return;
    }
    if (cursor.length) [self resetContext];
    [self checkCursor:cursor.length ? NSNotFound : cursor.location];
}

- (BOOL)deliverTo:(id<IMKTextInput>)client {
    if (self.deliveringClient || !client || !self.clientActive || ![self matchesBoundClient:client]) return NO;
    const NSUInteger gen = self.clientGeneration;
    self.deliveringClient = YES;
    @try {
        NSString *commit = self.commit;
        NSString *pending = self.preedit ?: @"";
        NSString *oldPrefix = self.inlinePrefix ?: @"";
        BOOL wasMarked = self.clientMarked;

        // Keep partial selections inside one continuous inline marked string so web
        // editors never receive insertText: and setMarkedText: on the same keystroke.
        // Session caps uncommitted accumulation once inlinePrefix reaches MaxInlinePrefix.
        if (commit.length && pending.length) {
            BOOL secure = isSecureInputActive();
            BOOL learn = self.learning && !self.learning.paused && !secure;
            NSUInteger location = NSNotFound;
            if (wasMarked && learn) {
                @try {
                    NSRange marked = client.markedRange;
                    if (marked.length && marked.location < NSNotFound - oldPrefix.length)
                        location = marked.location + oldPrefix.length;
                } @catch (NSException *exception) {}
            }
            if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
                cleanAfterAbort(self, client);
                return NO;
            }
            NSString *nextPrefix = [oldPrefix stringByAppendingString:commit];
            NSRange subSel = self.preeditSelection;
            NSString *fullMarked = [nextPrefix stringByAppendingString:pending];
            NSRange fullSel = NSMakeRange(nextPrefix.length + subSel.location, subSel.length);
            @try {
                [client setMarkedText:markedPreedit(nextPrefix, pending, subSel)
                       selectionRange:fullSel
                     replacementRange:current];
            } @catch (NSException *exception) {
                [self clear];
                [self resetClientState];
                return NO;
            }
            if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
                cleanAfterAbort(self, client);
                return NO;
            }
            if (isSecureInputActive()) {
                // Secure input turned on mid-preedit: purge local state and retract the mark
                // just written to `client` (which still matches `gen` and bound client).
                [self discardPendingChoices];
                [self clear];
                [self resetClientState];
                retractClientMark(client);
                return NO;
            }
            // Partial preedit is not yet committed to the host document: keep `self.context`
            // strictly for committed Chinese text, while `inlinePrefix` ranks the remainder.
            if (!learn) [self breakPhrase];
            else [self stageConfirmedAt:location];
            self.inlinePrefix = nextPrefix;
            self.clientMarked = YES;
            [self recordMarkOwner:client];
            self.markedClientText = fullMarked;
            self.markedClientSelection = fullSel;
            if (!wasMarked && !self.terminal) {
                NSRange mr = current;
                @try {
                    mr = client.markedRange;
                } @catch (NSException *exception) {
                    mr = current;
                }
                if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
                    cleanAfterAbort(self, client);
                    return NO;
                }
                if (isSecureInputActive()) {
                    [self discardPendingChoices];
                    [self clear];
                    [self resetClientState];
                    [self purgeIdleState];
                    retractClientMark(client);
                    return NO;
                }
                self.markedClientLocation = (mr.length > 0) ? mr.location : NSNotFound;
            }
            return YES;
        }

        if (commit.length || (oldPrefix.length && !pending.length)) {
            NSString *fullCommit = commit.length ? [oldPrefix stringByAppendingString:commit] : oldPrefix;
            BOOL secure = isSecureInputActive();
            BOOL flushLearn = self.learning && !self.learning.paused && !secure;
            BOOL learn = commit.length && flushLearn;
            BOOL smart = fullCommit.length && self.ranker.enabled && !secure;
            BOOL pureChineseCommit = smart && isPureChineseText(fullCommit);
            NSUInteger fullLocation = NSNotFound;
            NSUInteger segLocation = NSNotFound;
            if (wasMarked && (learn || (pureChineseCommit && !self.terminal))) {
                @try {
                    NSRange marked = client.markedRange;
                    if (marked.length && marked.location < NSNotFound - oldPrefix.length) {
                        fullLocation = marked.location;
                        segLocation = marked.location + oldPrefix.length;
                    }
                } @catch (NSException *exception) {
                    // Some editors cannot report their marked range.
                }
            }
            if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
                cleanAfterAbort(self, client);
                return NO;
            }
            if (isSecureInputActive()) secure = YES;
            @try {
                [client insertText:fullCommit replacementRange:current];
            } @catch (NSException *exception) {
                [self clear];
                [self resetClientState];
                return NO;
            }
            if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
                cleanAfterAbort(self, client);
                return NO;
            }
            if (isSecureInputActive()) secure = YES;
            pureChineseCommit = !secure && fullCommit.length && self.ranker.enabled && isPureChineseText(fullCommit);
            // Query post-insertion cursor (when markedRange was unavailable) strictly OUTSIDE
            // SQLite transactions, and re-verify session generation and secure input upon return.
            NSRange postCursor = current;
            if (pureChineseCommit && (self.terminal || fullLocation == NSNotFound)) {
                postCursor = selection(client);
                if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
                    cleanAfterAbort(self, client);
                    return NO;
                }
                if (isSecureInputActive()) secure = YES;
            }
            flushLearn = self.learning && !self.learning.paused && !secure;
            learn = commit.length && flushLearn;
            smart = fullCommit.length && self.ranker.enabled && !secure;
            applyCommittedContext(self, client, fullCommit, fullLocation, postCursor, smart);
            if (flushLearn && [self hasPendingLearningForCommit:learn]) {
                BOOL persisted = [self.learning performBatch:^{
                    [self flushPendingChoices];
                    if (learn) [self confirmedAt:segLocation];
                }];
                if (!persisted) {
                    [self discardPendingChoices];
                    [self breakPhrase];
                } else if (!learn) {
                    [self breakPhrase];
                }
            } else {
                [self discardPendingChoices];
                [self breakPhrase];
            }
            [self resetClientState];
            [self scheduleIdleCleanupIfNeeded];
            return YES;
        }

        // Empty marked text is needed on Esc and when Backspace deletes the last
        // character, but never emit a spurious or duplicate setMarkedText call.
        if (pending.length) {
            NSString *fullMarked = oldPrefix.length ? [oldPrefix stringByAppendingString:pending] : pending;
            NSRange subSel = self.preeditSelection;
            NSRange fullSel = NSMakeRange(oldPrefix.length + subSel.location, subSel.length);
            if (wasMarked && [fullMarked isEqualToString:self.markedClientText] &&
                NSEqualRanges(fullSel, self.markedClientSelection)) {
                return YES;
            }
            @try {
                [client setMarkedText:markedPreedit(oldPrefix, pending, subSel)
                       selectionRange:fullSel
                     replacementRange:current];
            } @catch (NSException *exception) {
                [self clear];
                [self resetClientState];
                return NO;
            }
            if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
                cleanAfterAbort(self, client);
                return NO;
            }
            if (isSecureInputActive()) {
                [self discardPendingChoices];
                [self clear];
                [self resetClientState];
                retractClientMark(client);
                return NO;
            }
            self.clientMarked = YES;
            [self recordMarkOwner:client];
            self.markedClientText = fullMarked;
            self.markedClientSelection = fullSel;
            if (!wasMarked && !self.terminal) {
                NSRange mr = current;
                @try {
                    mr = client.markedRange;
                } @catch (NSException *exception) {
                    mr = current;
                }
                if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
                    cleanAfterAbort(self, client);
                    return NO;
                }
                if (isSecureInputActive()) {
                    [self discardPendingChoices];
                    [self clear];
                    [self resetClientState];
                    [self purgeIdleState];
                    retractClientMark(client);
                    return NO;
                }
                self.markedClientLocation = (mr.length > 0) ? mr.location : NSNotFound;
            }
        } else if (wasMarked) {
            @try {
                [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:current];
            } @catch (NSException *exception) {
                [self clear];
                [self resetClientState];
                return NO;
            }
            [self resetClientState];
        }
        return YES;
    } @finally {
        self.deliveringClient = NO;
    }
}

- (void)finishIn:(id<IMKTextInput>)client {
    [self finishIn:client secure:isSecureInputActive()];
}

- (void)finishIn:(id<IMKTextInput>)client secure:(BOOL)secure {
    if (self.deliveringClient) return;
    BOOL ownsMark = [self ownsMarkInClient:client];
    BOOL ownsPending = client && (ownsMark || (!self.clientMarked && [self matchesBoundClient:client]));
    NSString *oldPrefix = self.inlinePrefix ?: @"";
    NSString *pending = self.preedit ?: @"";
    NSString *fullPending = oldPrefix.length ? [oldPrefix stringByAppendingString:pending] : pending;
    [self clear];
    [self resetClientState];
    if (!client) return;
    self.deliveringClient = YES;
    @try {
        if (secure) {
            if (ownsMark) [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:current];
        } else if (fullPending.length && ownsPending) {
            [client insertText:fullPending replacementRange:current];
        } else if (ownsMark) {
            [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:current];
        }
    } @catch (NSException *exception) {
    } @finally {
        self.deliveringClient = NO;
    }
}
@end
