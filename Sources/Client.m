#import "Client.h"
#import <Carbon/Carbon.h>

static const NSRange current = {NSNotFound, 0};
static NSAttributedStringKey const MarkedClauseAttribute = @"NSMarkedClauseSegment";

static NSRange selection(id<IMKTextInput> client) {
    @try { return client.selectedRange; }
    @catch (NSException *exception) { return current; }
}

static BOOL queryClientUniqueIdentifier(id<IMKTextInput> client, NSString **outID) {
    if (outID) *outID = nil;
    if (!client || ![(id)client respondsToSelector:@selector(uniqueClientIdentifierString)]) return YES;
    @try {
        NSString *cid = [(id)client uniqueClientIdentifierString];
        if (outID && [cid isKindOfClass:NSString.class] && cid.length > 0) {
            *outID = [cid copy];
        }
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

static BOOL isUnavailableMarkedRange(NSRange r) {
    return r.location == NSNotFound && r.length == NSNotFound;
}

static BOOL isEmptyMarkedRange(NSRange r) {
    return !isUnavailableMarkedRange(r) && (r.location == NSNotFound || r.length == 0);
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

static BOOL retractClientMark(id<IMKTextInput> client) {
    if (!client) return NO;
    @try {
        [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:current];
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

static void cleanAfterAbort(Session *session, id<IMKTextInput> client) {
    if (!session.clientActive || [session matchesBoundClient:client]) {
        [session discardPendingChoices];
        [session clear];
        [session resetClientState];
    }
}

// Inspects ONLY the client's active markedRange (never surrounding document text) to classify
// a deferred mark into Intact, Gone, Unknown, or Aborted. Re-verifies generation, client ownership,
// and Secure Event Input immediately after each synchronous RPC before issuing any follow-up read.
static QPMarkReconcileState inspectHostMarkInSession(Session *session,
                                                     id<IMKTextInput> client,
                                                     NSUInteger startGen,
                                                     BOOL startActive,
                                                     BOOL hadMarkOnClient,
                                                     NSString *expectedText,
                                                     NSUInteger expectedLoc,
                                                     NSUInteger fallbackCursor,
                                                     NSUInteger fallbackLen,
                                                     BOOL rangeSupported,
                                                     BOOL allowCaretOutsideAsGone,
                                                     NSUInteger *outResolvedLoc,
                                                     BOOL *outShiftedOwnMark,
                                                     BOOL *outForeignHostMark,
                                                     NSRange *outForeignRange,
                                                     NSString **outForeignClientID,
                                                     BOOL *outUnverifiedHostMark,
                                                     BOOL *outTurnedSecure) {
    if (outResolvedLoc) *outResolvedLoc = NSNotFound;
    if (outShiftedOwnMark) *outShiftedOwnMark = NO;
    if (outForeignHostMark) *outForeignHostMark = NO;
    if (outForeignRange) *outForeignRange = current;
    if (outForeignClientID) *outForeignClientID = nil;
    if (outUnverifiedHostMark) *outUnverifiedHostMark = NO;
    if (outTurnedSecure) *outTurnedSecure = NO;
    NSUInteger expectedLen = expectedText.length;
    if (!client) return QPMarkReconcileAborted;
    if (!hadMarkOnClient || !expectedLen) return QPMarkReconcileUnknown;

    NSRange nowMarked = current;
    BOOL threw = NO;
    @try {
        nowMarked = client.markedRange;
    } @catch (NSException *exception) {
        threw = YES;
        nowMarked = current;
    }
    if (session.clientGeneration != startGen || session.clientActive != startActive ||
        (startActive && ![session matchesBoundClient:client])) {
        return QPMarkReconcileAborted;
    }
    if (isSecureInputActive()) {
        if (outTurnedSecure) *outTurnedSecure = YES;
        return QPMarkReconcileAborted;
    }
    if (threw || isUnavailableMarkedRange(nowMarked)) {
        return QPMarkReconcileUnknown;
    }
    if (isEmptyMarkedRange(nowMarked)) {
        if (!rangeSupported) return QPMarkReconcileUnknown;
        // Re-query once when markedRange previously succeeded to distinguish a single transient
        // empty return upon focus resume from a genuine host composition cancellation.
        @try {
            nowMarked = client.markedRange;
        } @catch (NSException *exception) {
            threw = YES;
            nowMarked = current;
        }
        if (session.clientGeneration != startGen || session.clientActive != startActive ||
            (startActive && ![session matchesBoundClient:client])) {
            return QPMarkReconcileAborted;
        }
        if (isSecureInputActive()) {
            if (outTurnedSecure) *outTurnedSecure = YES;
            return QPMarkReconcileAborted;
        }
        if (threw || isUnavailableMarkedRange(nowMarked)) {
            return QPMarkReconcileUnknown;
        }
        if (isEmptyMarkedRange(nowMarked)) {
            if ([(id)client respondsToSelector:@selector(hasMarkedText)]) {
                BOOL hasMark = NO;
                BOOL hasMarkThrew = NO;
                @try {
                    hasMark = [(id)client hasMarkedText];
                } @catch (NSException *exception) {
                    hasMarkThrew = YES;
                }
                if (session.clientGeneration != startGen || session.clientActive != startActive ||
                    (startActive && ![session matchesBoundClient:client])) {
                    return QPMarkReconcileAborted;
                }
                if (isSecureInputActive()) {
                    if (outTurnedSecure) *outTurnedSecure = YES;
                    return QPMarkReconcileAborted;
                }
                if (hasMarkThrew || hasMark) {
                    return QPMarkReconcileUnknown;
                }
            }
            if (allowCaretOutsideAsGone && expectedLoc != NSNotFound) {
                NSRange sel = selection(client);
                if (session.clientGeneration != startGen || session.clientActive != startActive ||
                    (startActive && ![session matchesBoundClient:client])) {
                    return QPMarkReconcileAborted;
                }
                if (isSecureInputActive()) {
                    if (outTurnedSecure) *outTurnedSecure = YES;
                    return QPMarkReconcileAborted;
                }
                if (sel.location != NSNotFound &&
                    (sel.location < expectedLoc || NSMaxRange(sel) > expectedLoc + expectedLen)) {
                    return QPMarkReconcileGone;
                }
            }
            // Two synchronous queries inside the same event turn cannot prove the host cancelled
            // an active composition when the caret has not moved outside the expected span.
            return QPMarkReconcileUnknown;
        }
    }
    if (nowMarked.length != expectedLen) {
        NSString *fClientID = nil;
        queryClientUniqueIdentifier(client, &fClientID);
        if (session.clientGeneration != startGen || session.clientActive != startActive ||
            (startActive && ![session matchesBoundClient:client])) {
            return QPMarkReconcileAborted;
        }
        if (isSecureInputActive()) {
            if (outTurnedSecure) *outTurnedSecure = YES;
            return QPMarkReconcileAborted;
        }
        if (outForeignHostMark) *outForeignHostMark = YES;
        if (outForeignRange) *outForeignRange = nowMarked;
        if (outForeignClientID) *outForeignClientID = fClientID;
        return QPMarkReconcileGone;
    }
    if (![(id)client respondsToSelector:@selector(attributedSubstringFromRange:)]) {
        if (outUnverifiedHostMark) *outUnverifiedHostMark = YES;
        return QPMarkReconcileUnknown;
    }
    NSAttributedString *sub = nil;
    BOOL subThrew = NO;
    @try {
        sub = [client attributedSubstringFromRange:nowMarked];
    } @catch (NSException *exception) {
        subThrew = YES;
        sub = nil;
    }
    if (session.clientGeneration != startGen || session.clientActive != startActive ||
        (startActive && ![session matchesBoundClient:client])) {
        return QPMarkReconcileAborted;
    }
    if (isSecureInputActive()) {
        if (outTurnedSecure) *outTurnedSecure = YES;
        return QPMarkReconcileAborted;
    }
    if (subThrew || !sub || !sub.string) {
        if (outUnverifiedHostMark) *outUnverifiedHostMark = YES;
        return QPMarkReconcileUnknown;
    }
    if (![sub.string isEqualToString:expectedText]) {
        NSString *fClientID = nil;
        queryClientUniqueIdentifier(client, &fClientID);
        if (session.clientGeneration != startGen || session.clientActive != startActive ||
            (startActive && ![session matchesBoundClient:client])) {
            return QPMarkReconcileAborted;
        }
        if (isSecureInputActive()) {
            if (outTurnedSecure) *outTurnedSecure = YES;
            return QPMarkReconcileAborted;
        }
        // Active markedText belongs to another edit target under the same proxy: never retract or overwrite it.
        if (outForeignHostMark) *outForeignHostMark = YES;
        if (outForeignRange) *outForeignRange = nowMarked;
        if (outForeignClientID) *outForeignClientID = fClientID;
        return QPMarkReconcileGone;
    }
    BOOL locMatches = NO;
    if (expectedLoc != NSNotFound) {
        locMatches = (nowMarked.location == expectedLoc);
    } else if (fallbackCursor != NSNotFound) {
        NSRange nowSel = selection(client);
        if (session.clientGeneration != startGen || session.clientActive != startActive ||
            (startActive && ![session matchesBoundClient:client])) {
            return QPMarkReconcileAborted;
        }
        if (isSecureInputActive()) {
            if (outTurnedSecure) *outTurnedSecure = YES;
            return QPMarkReconcileAborted;
        }
        if (nowSel.location != NSNotFound && nowSel.location == nowMarked.location + nowMarked.length) {
            locMatches = (fallbackLen == expectedLen && fallbackCursor >= expectedLen &&
                          nowMarked.location + expectedLen == fallbackCursor);
        } else if (nowSel.location != NSNotFound && nowSel.location == nowMarked.location) {
            locMatches = (nowMarked.location == fallbackCursor);
        } else {
            locMatches = (nowMarked.location == fallbackCursor) ||
                         (fallbackLen == expectedLen && fallbackCursor >= expectedLen &&
                          nowMarked.location + expectedLen == fallbackCursor);
        }
    } else {
        locMatches = YES;
    }
    if (!locMatches) {
        if (outShiftedOwnMark) *outShiftedOwnMark = YES;
        return QPMarkReconcileGone;
    }
    if (outResolvedLoc) *outResolvedLoc = nowMarked.location;
    return QPMarkReconcileIntact;
}

static BOOL resolveMarkedLocationIfNeeded(Session *session, id<IMKTextInput> client,
                                          NSUInteger gen, NSUInteger fullMarkedLen) {
    if ((session.markedClientLocation != NSNotFound && session.markedClientRangeSupported) || session.terminal) return YES;
    NSRange mr = current;
    @try {
        mr = client.markedRange;
    } @catch (NSException *exception) {
        mr = current;
    }
    if (!session.clientActive || session.clientGeneration != gen || ![session matchesBoundClient:client]) {
        cleanAfterAbort(session, client);
        return NO;
    }
    if (isSecureInputActive()) {
        [session discardPendingChoices];
        [session clear];
        [session resetClientState];
        [session purgeIdleState];
        retractClientMark(client);
        return NO;
    }
    if (mr.length > 0 && mr.location != NSNotFound) {
        session.markedClientLocation = mr.location;
        session.markedClientRangeSupported = YES;
        return YES;
    }
    if (session.markedClientLocation != NSNotFound) return YES;
    NSRange sel = selection(client);
    if (!session.clientActive || session.clientGeneration != gen || ![session matchesBoundClient:client]) {
        cleanAfterAbort(session, client);
        return NO;
    }
    if (isSecureInputActive()) {
        [session discardPendingChoices];
        [session clear];
        [session resetClientState];
        [session purgeIdleState];
        retractClientMark(client);
        return NO;
    }
    if (sel.location != NSNotFound && sel.length == 0) {
        if (session.markedClientFallbackCursor == NSNotFound) {
            session.markedClientFallbackCursor = sel.location;
            session.markedClientFallbackLen = fullMarkedLen;
        } else if (fullMarkedLen != session.markedClientFallbackLen) {
            if (sel.location == session.markedClientFallbackCursor) {
                session.markedClientLocation = sel.location;
            } else if (sel.location >= fullMarkedLen &&
                       sel.location + session.markedClientFallbackLen ==
                       session.markedClientFallbackCursor + fullMarkedLen) {
                session.markedClientLocation = sel.location - fullMarkedLen;
            } else {
                session.markedClientFallbackCursor = sel.location;
                session.markedClientFallbackLen = fullMarkedLen;
            }
        }
    }
    return YES;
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
    BOOL clearHostMark = !self.deliveringClient &&
                         (([self ownsMarkInClient:client] && [self matchesBoundClient:client]) ||
                          [self hasUnresolvedMarkForClient:client]);
    [self clearUnresolvedMark];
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

- (QPMarkReconcileState)reconcileDeferredMarkInClient:(id<IMKTextInput>)client hasOrphanHostMark:(BOOL *)outOrphanMark {
    return [self reconcileDeferredMarkInClient:client
                             hasOrphanHostMark:outOrphanMark
                            hasForeignHostMark:NULL
                              foreignMarkRange:NULL
                               foreignClientID:NULL
                         hasUnverifiedHostMark:NULL];
}

- (QPMarkReconcileState)reconcileDeferredMarkInClient:(id<IMKTextInput>)client
                                    hasOrphanHostMark:(BOOL *)outOrphanMark
                                   hasForeignHostMark:(BOOL *)outForeignMark
                                     foreignMarkRange:(NSRange *)outForeignRange
                                      foreignClientID:(NSString **)outForeignClientID
                                hasUnverifiedHostMark:(BOOL *)outUnverifiedMark {
    if (outOrphanMark) *outOrphanMark = NO;
    if (outForeignMark) *outForeignMark = NO;
    if (outForeignRange) *outForeignRange = current;
    if (outForeignClientID) *outForeignClientID = nil;
    if (outUnverifiedMark) *outUnverifiedMark = NO;
    if (self.deliveringClient || !client || !self.clientActive || ![self matchesBoundClient:client]) {
        return QPMarkReconcileAborted;
    }
    if (!self.hasActiveComposition || self.terminal) return QPMarkReconcileIntact;
    const NSUInteger gen = self.clientGeneration;
    const BOOL hadMarkOnClient = [self ownsMarkInClient:client];
    NSString *expectedText = [self.markedClientText copy];
    const NSUInteger expectedLoc = self.markedClientLocation;
    const NSUInteger fallbackCursor = self.markedClientFallbackCursor;
    const NSUInteger fallbackLen = self.markedClientFallbackLen;
    const BOOL rangeSupported = self.markedClientRangeSupported;
    self.deliveringClient = YES;
    QPMarkReconcileState state = QPMarkReconcileUnknown;
    NSUInteger resolvedLoc = NSNotFound;
    BOOL shiftedOwnMark = NO;
    BOOL foreignHostMark = NO;
    NSRange foreignRange = current;
    NSString *foreignClientID = nil;
    BOOL unverifiedHostMark = NO;
    BOOL turnedSecure = NO;
    @try {
        state = inspectHostMarkInSession(self, client, gen, YES, hadMarkOnClient,
                                         expectedText, expectedLoc, fallbackCursor, fallbackLen,
                                         rangeSupported, YES, &resolvedLoc, &shiftedOwnMark,
                                         &foreignHostMark, &foreignRange, &foreignClientID,
                                         &unverifiedHostMark, &turnedSecure);
        if (state == QPMarkReconcileAborted) {
            if (turnedSecure && self.clientActive && self.clientGeneration == gen && [self matchesBoundClient:client]) {
                [self clearUnresolvedMark];
                [self discardPendingChoices];
                [self clear];
                [self resetClientState];
                [self purgeIdleState];
                if (hadMarkOnClient) retractClientMark(client);
            } else {
                cleanAfterAbort(self, client);
            }
            return QPMarkReconcileAborted;
        }
    } @finally {
        self.deliveringClient = NO;
    }
    if (outForeignMark) *outForeignMark = foreignHostMark;
    if (outForeignRange) *outForeignRange = foreignRange;
    if (outForeignClientID) *outForeignClientID = foreignClientID;
    if (outUnverifiedMark) *outUnverifiedMark = unverifiedHostMark;
    if (state == QPMarkReconcileIntact) {
        self.markedClientRangeSupported = YES;
        if (self.markedClientLocation == NSNotFound && resolvedLoc != NSNotFound) {
            self.markedClientLocation = resolvedLoc;
        }
    } else if (state == QPMarkReconcileGone) {
        if (outOrphanMark && shiftedOwnMark) {
            *outOrphanMark = YES;
        }
        [self discardPendingChoices];
        [self clear];
        [self resetClientState];
        [self purgeIdleState];
    }
    return state;
}

- (QPMarkReconcileState)reconcileUnresolvedMarkInClient:(id<IMKTextInput>)client
                                      hasOrphanHostMark:(BOOL *)outOrphanMark
                                     hasForeignHostMark:(BOOL *)outForeignMark
                                       foreignMarkRange:(NSRange *)outForeignRange
                                        foreignClientID:(NSString **)outForeignClientID
                                  hasUnverifiedHostMark:(BOOL *)outUnverifiedMark {
    if (outOrphanMark) *outOrphanMark = NO;
    if (outForeignMark) *outForeignMark = NO;
    if (outForeignRange) *outForeignRange = current;
    if (outForeignClientID) *outForeignClientID = nil;
    if (outUnverifiedMark) *outUnverifiedMark = NO;
    if (self.deliveringClient || !client || !self.clientActive || ![self matchesBoundClient:client]) {
        return QPMarkReconcileAborted;
    }
    if (![self hasUnresolvedMarkForClient:client]) return QPMarkReconcileGone;
    const NSUInteger gen = self.clientGeneration;
    NSString *expectedText = [self.unresolvedMarkText copy];
    const NSUInteger expectedLoc = self.unresolvedMarkLocation;
    const NSUInteger fallbackCursor = self.unresolvedMarkFallbackCursor;
    const NSUInteger fallbackLen = self.unresolvedMarkFallbackLen;
    const BOOL rangeSupported = self.unresolvedMarkRangeSupported;
    if (self.terminal) {
        [self clearUnresolvedMark];
        return QPMarkReconcileGone;
    }
    self.deliveringClient = YES;
    QPMarkReconcileState state = QPMarkReconcileUnknown;
    BOOL shiftedOwnMark = NO;
    BOOL foreignHostMark = NO;
    NSRange foreignRange = current;
    NSString *foreignClientID = nil;
    BOOL unverifiedHostMark = NO;
    BOOL turnedSecure = NO;
    @try {
        state = inspectHostMarkInSession(self, client, gen, YES, YES,
                                         expectedText, expectedLoc, fallbackCursor, fallbackLen,
                                         rangeSupported, NO, NULL, &shiftedOwnMark,
                                         &foreignHostMark, &foreignRange, &foreignClientID,
                                         &unverifiedHostMark, &turnedSecure);
        if (state == QPMarkReconcileAborted) {
            [self clearUnresolvedMark];
            if (turnedSecure && self.clientActive && self.clientGeneration == gen && [self matchesBoundClient:client]) {
                [self discardPendingChoices];
                [self clear];
                [self resetClientState];
                [self purgeIdleState];
                retractClientMark(client);
            } else {
                cleanAfterAbort(self, client);
            }
            return QPMarkReconcileAborted;
        }
    } @finally {
        self.deliveringClient = NO;
    }
    // Only clear the unresolved-mark record once the host confirms the mark is gone (or foreign) and did not shift.
    // While intact, shifted, or temporarily unreadable/empty (`Unknown`), keep the record armed until
    // `retractOrphanMarkInClient:` or `deliverTo:` actually clears or replaces the lingering host mark.
    if (state == QPMarkReconcileGone && !shiftedOwnMark) {
        [self clearUnresolvedMark];
    }
    if (outOrphanMark && shiftedOwnMark) *outOrphanMark = YES;
    if (outForeignMark) *outForeignMark = foreignHostMark;
    if (outForeignRange) *outForeignRange = foreignRange;
    if (outForeignClientID) *outForeignClientID = foreignClientID;
    if (outUnverifiedMark) *outUnverifiedMark = unverifiedHostMark;
    return state;
}

- (QPMarkReconcileState)inspectForeignHostMarkInClient:(id<IMKTextInput>)client
                                             lastRange:(NSRange *)ioRange
                                  lastClientIdentifier:(NSString **)ioClientID {
    if (self.deliveringClient || !client || !self.clientActive || ![self matchesBoundClient:client]) {
        return QPMarkReconcileAborted;
    }
    const NSUInteger gen = self.clientGeneration;
    self.deliveringClient = YES;
    NSRange mr = current;
    BOOL threw = NO;
    @try {
        NSString *nowClientID = nil;
        BOOL idOK = queryClientUniqueIdentifier(client, &nowClientID);
        if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
            cleanAfterAbort(self, client);
            return QPMarkReconcileAborted;
        }
        if (isSecureInputActive()) {
            [self clearUnresolvedMark];
            [self discardPendingChoices];
            [self clear];
            [self resetClientState];
            [self purgeIdleState];
            return QPMarkReconcileAborted;
        }
        BOOL switchedTarget = (idOK && nowClientID.length > 0 && ioClientID && (*ioClientID).length > 0 &&
                               ![nowClientID isEqualToString:*ioClientID]);
        @try {
            mr = client.markedRange;
        } @catch (NSException *exception) {
            threw = YES;
            mr = current;
        }
        if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
            cleanAfterAbort(self, client);
            return QPMarkReconcileAborted;
        }
        if (isSecureInputActive()) {
            [self clearUnresolvedMark];
            [self discardPendingChoices];
            [self clear];
            [self resetClientState];
            [self purgeIdleState];
            return QPMarkReconcileAborted;
        }
        if (threw || !idOK) {
            return QPMarkReconcileUnknown;
        }
        if (isUnavailableMarkedRange(mr)) {
            if (switchedTarget) {
                if ([(id)client respondsToSelector:@selector(hasMarkedText)]) {
                    BOOL hasMark = NO;
                    BOOL hasMarkThrew = NO;
                    @try {
                        hasMark = [(id)client hasMarkedText];
                    } @catch (NSException *exception) {
                        hasMarkThrew = YES;
                    }
                    if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
                        cleanAfterAbort(self, client);
                        return QPMarkReconcileAborted;
                    }
                    if (isSecureInputActive()) {
                        [self clearUnresolvedMark];
                        [self discardPendingChoices];
                        [self clear];
                        [self resetClientState];
                        [self purgeIdleState];
                        return QPMarkReconcileAborted;
                    }
                    if (hasMarkThrew) return QPMarkReconcileUnknown;
                    if (hasMark) {
                        *ioClientID = nowClientID;
                        return QPMarkReconcileIntact;
                    }
                }
                return QPMarkReconcileGone;
            }
            return QPMarkReconcileUnknown;
        }
        if (isEmptyMarkedRange(mr)) {
            @try {
                mr = client.markedRange;
            } @catch (NSException *exception) {
                threw = YES;
                mr = current;
            }
            if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
                cleanAfterAbort(self, client);
                return QPMarkReconcileAborted;
            }
            if (isSecureInputActive()) {
                [self clearUnresolvedMark];
                [self discardPendingChoices];
                [self clear];
                [self resetClientState];
                [self purgeIdleState];
                return QPMarkReconcileAborted;
            }
            if (threw || isUnavailableMarkedRange(mr)) {
                return QPMarkReconcileUnknown;
            }
            if (isEmptyMarkedRange(mr)) {
                if ([(id)client respondsToSelector:@selector(hasMarkedText)]) {
                    BOOL hasMark = NO;
                    BOOL hasMarkThrew = NO;
                    @try {
                        hasMark = [(id)client hasMarkedText];
                    } @catch (NSException *exception) {
                        hasMarkThrew = YES;
                    }
                    if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
                        cleanAfterAbort(self, client);
                        return QPMarkReconcileAborted;
                    }
                    if (isSecureInputActive()) {
                        [self clearUnresolvedMark];
                        [self discardPendingChoices];
                        [self clear];
                        [self resetClientState];
                        [self purgeIdleState];
                        return QPMarkReconcileAborted;
                    }
                    if (hasMarkThrew) {
                        return QPMarkReconcileUnknown;
                    }
                    if (hasMark) {
                        if (switchedTarget) *ioClientID = nowClientID;
                        return QPMarkReconcileIntact;
                    }
                }
                return QPMarkReconcileGone;
            }
        }
        if (ioRange) *ioRange = mr;
        if (ioClientID && nowClientID.length > 0) {
            *ioClientID = nowClientID;
        }
        return QPMarkReconcileIntact;
    } @finally {
        self.deliveringClient = NO;
    }
}

- (BOOL)retractOrphanMarkInClient:(id<IMKTextInput>)client {
    if (self.deliveringClient || !client || !self.clientActive || ![self matchesBoundClient:client]) return NO;
    const NSUInteger gen = self.clientGeneration;
    self.deliveringClient = YES;
    BOOL ok = NO;
    @try {
        ok = retractClientMark(client);
        if (!self.clientActive || self.clientGeneration != gen || ![self matchesBoundClient:client]) {
            cleanAfterAbort(self, client);
            return NO;
        }
    } @finally {
        self.deliveringClient = NO;
    }
    if (ok && [self hasUnresolvedMarkForClient:client]) {
        [self clearUnresolvedMark];
    }
    return ok;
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
            if ([self hasUnresolvedMarkForClient:client]) [self clearUnresolvedMark];
            if (!resolveMarkedLocationIfNeeded(self, client, gen, fullMarked.length)) {
                return NO;
            }
            return YES;
        }

        if (commit.length || (oldPrefix.length && !pending.length)) {
            if (self.commitPaused) return NO;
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
            if ([self hasUnresolvedMarkForClient:client]) [self clearUnresolvedMark];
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
            if ([self hasUnresolvedMarkForClient:client]) [self clearUnresolvedMark];
            if (!resolveMarkedLocationIfNeeded(self, client, gen, fullMarked.length)) {
                return NO;
            }
        } else if (wasMarked) {
            @try {
                [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:current];
            } @catch (NSException *exception) {
                [self clear];
                [self resetClientState];
                return NO;
            }
            if ([self hasUnresolvedMarkForClient:client]) [self clearUnresolvedMark];
            [self resetClientState];
        }
        return YES;
    } @finally {
        self.deliveringClient = NO;
    }
}

- (void)finishIn:(id<IMKTextInput>)client {
    [self finishIn:client secure:isSecureInputActive() verifyMark:NO];
}

- (void)finishIn:(id<IMKTextInput>)client secure:(BOOL)secure {
    [self finishIn:client secure:secure verifyMark:NO];
}

- (void)finishIn:(id<IMKTextInput>)client secure:(BOOL)secure verifyMark:(BOOL)verifyMark {
    if (self.deliveringClient) return;
    const NSUInteger startGen = self.clientGeneration;
    const BOOL startActive = self.clientActive;
    BOOL ownsMark = [self ownsMarkInClient:client];
    BOOL ownsPending = client && (ownsMark || (!self.clientMarked && [self matchesBoundClient:client]));
    NSString *oldPrefix = self.inlinePrefix ?: @"";
    NSString *pending = self.preedit ?: @"";
    NSString *fullPending = oldPrefix.length ? [oldPrefix stringByAppendingString:pending] : pending;
    NSString *expectedText = [self.markedClientText copy];
    NSUInteger expectedLoc = self.markedClientLocation;
    NSUInteger fallbackCursor = self.markedClientFallbackCursor;
    NSUInteger fallbackLen = self.markedClientFallbackLen;
    BOOL rangeSupported = self.markedClientRangeSupported;
    BOOL isTerminal = self.terminal;
    [self discardPendingChoices];
    [self clear];
    [self resetClientState];
    if (secure) {
        [self clearUnresolvedMark];
        [self purgeIdleState];
    }
    if (!client) return;
    if ([self hasUnresolvedMarkForClient:client]) [self clearUnresolvedMark];
    self.deliveringClient = YES;
    @try {
        if (secure) {
            if (ownsMark) [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:current];
        } else if (verifyMark && !isTerminal) {
            BOOL shiftedOwnMark = NO;
            BOOL foreignHostMark = NO;
            BOOL unverifiedHostMark = NO;
            BOOL turnedSecure = NO;
            QPMarkReconcileState state = inspectHostMarkInSession(self, client, startGen, startActive,
                                                                  ownsMark, expectedText, expectedLoc,
                                                                  fallbackCursor, fallbackLen, rangeSupported,
                                                                  YES, NULL, &shiftedOwnMark,
                                                                  &foreignHostMark, NULL, NULL,
                                                                  &unverifiedHostMark, &turnedSecure);
            if (state == QPMarkReconcileAborted) {
                if (turnedSecure && self.clientGeneration == startGen && self.clientActive == startActive &&
                    (!startActive || [self matchesBoundClient:client])) {
                    [self clearUnresolvedMark];
                    [self purgeIdleState];
                    if (ownsMark) retractClientMark(client);
                }
            } else if (state == QPMarkReconcileIntact) {
                if (fullPending.length && ownsPending) {
                    [client insertText:fullPending replacementRange:current];
                } else if (ownsMark) {
                    retractClientMark(client);
                }
            } else if (state == QPMarkReconcileGone) {
                [self purgeIdleState];
                if (shiftedOwnMark && ownsMark && !foreignHostMark) retractClientMark(client);
            } else {
                // QPMarkReconcileUnknown: neither blindly commit stale pending text nor blindly clear an unverified mark.
                // Remember our unresolved mark so returning to the original editor can verify ownership or retract cleanly.
                [self purgeIdleState];
                if (ownsMark && expectedText.length) {
                    [self recordUnresolvedMarkForClient:client
                                                   text:expectedText
                                               location:expectedLoc
                                         fallbackCursor:fallbackCursor
                                            fallbackLen:fallbackLen
                                         rangeSupported:rangeSupported];
                }
            }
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
