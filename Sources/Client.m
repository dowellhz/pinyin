#import "Client.h"
#import <Carbon/Carbon.h>

static const NSRange kEmptyRange = {NSNotFound, 0};
static NSAttributedStringKey const MarkedClauseAttribute = @"NSMarkedClauseSegment";

#ifdef QINGPIN_TESTING
BOOL (*QPTestSecureInputHook)(void) = NULL;
#endif

BOOL QPIsSecureInputActive(void) {
#ifdef QINGPIN_TESTING
    if (QPTestSecureInputHook) return QPTestSecureInputHook();
#endif
    return IsSecureEventInputEnabled();
}

static inline BOOL isUnavailableMarkedRange(NSRange r) {
    return r.location == NSNotFound && r.length == NSNotFound;
}

static inline BOOL isEmptyMarkedRange(NSRange r) {
    return !isUnavailableMarkedRange(r) && (r.location == NSNotFound || r.length == 0);
}

static BOOL isPureChineseText(NSString *text) {
    if (!text.length) return NO;
    for (NSUInteger i = 0; i < text.length; ++i) {
        unichar c = [text characterAtIndex:i];
        if (c < 0x4e00 || c > 0x9fff) return NO;
    }
    return YES;
}

static NSRange queryRawSelection(id<IMKTextInput> client) {
    @try { return client.selectedRange; }
    @catch (NSException *exception) { return kEmptyRange; }
}

static BOOL queryRawClientUniqueIdentifier(id<IMKTextInput> client, NSString **outID) {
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

static BOOL retractClientMark(id<IMKTextInput> client) {
    if (!client) return NO;
    @try {
        [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:kEmptyRange];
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

// Re-verifies generation, client ownership, and Secure Event Input immediately after every synchronous IMK RPC.
typedef struct {
    __unsafe_unretained Session *session;
    __unsafe_unretained id<IMKTextInput> client;
    NSUInteger startGen;
    BOOL startActive;
    BOOL turnedSecure;
} QPRPCGuard;

static inline QPRPCGuard qpMakeRPCGuard(Session *session, id<IMKTextInput> client, BOOL startActive) {
    return (QPRPCGuard){
        .session = session,
        .client = client,
        .startGen = session.clientGeneration,
        .startActive = startActive,
        .turnedSecure = NO,
    };
}

static inline BOOL qpRPCSessionChanged(const QPRPCGuard *g) {
    return g->session.clientGeneration != g->startGen ||
           g->session.clientActive != g->startActive ||
           (g->startActive && ![g->session matchesBoundClient:g->client]);
}

static inline BOOL qpRPCAborted(QPRPCGuard *g) {
    if (qpRPCSessionChanged(g)) return YES;
    if (QPIsSecureInputActive()) {
        g->turnedSecure = YES;
        return YES;
    }
    return NO;
}

static void qpCleanAbortedRPC(const QPRPCGuard *g, BOOL retractMark, BOOL clearUnresolved, BOOL purgeIdle) {
    Session *s = g->session;
    if (g->turnedSecure && !qpRPCSessionChanged(g)) {
        if (clearUnresolved) [s clearUnresolvedMark];
        [s discardPendingChoices];
        [s clear];
        [s resetClientState];
        if (purgeIdle) [s purgeIdleState];
        if (retractMark) retractClientMark(g->client);
    } else {
        cleanAfterAbort(s, g->client);
    }
}

static BOOL qpRPCReadMarkedRange(QPRPCGuard *g, NSRange *outRange, BOOL *outThrew) {
    NSRange r = kEmptyRange;
    BOOL threw = NO;
    @try {
        r = g->client.markedRange;
    } @catch (NSException *exception) {
        threw = YES;
        r = kEmptyRange;
    }
    if (outRange) *outRange = r;
    if (outThrew) *outThrew = threw;
    return !qpRPCAborted(g);
}

static BOOL qpRPCReadHasMarkedText(QPRPCGuard *g, BOOL *outSupported, BOOL *outHasMark, BOOL *outThrew) {
    BOOL supported = [(id)g->client respondsToSelector:@selector(hasMarkedText)];
    BOOL hasMark = NO;
    BOOL threw = NO;
    if (supported) {
        @try {
            hasMark = [(id)g->client hasMarkedText];
        } @catch (NSException *exception) {
            threw = YES;
        }
        if (qpRPCAborted(g)) return NO;
    }
    if (outSupported) *outSupported = supported;
    if (outHasMark) *outHasMark = hasMark;
    if (outThrew) *outThrew = threw;
    return YES;
}

static BOOL qpRPCReadSelection(QPRPCGuard *g, NSRange *outSel) {
    NSRange sel = queryRawSelection(g->client);
    if (outSel) *outSel = sel;
    return !qpRPCAborted(g);
}

static BOOL qpRPCReadClientID(QPRPCGuard *g, NSString **outID, BOOL *outOK) {
    BOOL ok = queryRawClientUniqueIdentifier(g->client, outID);
    if (outOK) *outOK = ok;
    return !qpRPCAborted(g);
}

typedef NS_ENUM(NSUInteger, QPEmptyMarkVerifyOutcome) {
    QPEmptyMarkVerifyAborted = 0,
    QPEmptyMarkVerifyUnknown,
    QPEmptyMarkVerifyBecameNonEmpty,
    QPEmptyMarkVerifyHasMarkedTextTrue,
    QPEmptyMarkVerifyConfirmedEmpty
};

// Re-queries markedRange once to filter out a single transient empty return on focus resume,
// then cross-checks hasMarkedText when supported by the client or proxy.
static QPEmptyMarkVerifyOutcome qpVerifyDoubleEmptyMark(QPRPCGuard *g, NSRange *outReloadedRange) {
    NSRange mr = kEmptyRange;
    BOOL threw = NO;
    if (!qpRPCReadMarkedRange(g, &mr, &threw)) return QPEmptyMarkVerifyAborted;
    if (threw || isUnavailableMarkedRange(mr)) return QPEmptyMarkVerifyUnknown;
    if (!isEmptyMarkedRange(mr)) {
        if (outReloadedRange) *outReloadedRange = mr;
        return QPEmptyMarkVerifyBecameNonEmpty;
    }
    BOOL supported = NO, hasMark = NO, hasMarkThrew = NO;
    if (!qpRPCReadHasMarkedText(g, &supported, &hasMark, &hasMarkThrew)) return QPEmptyMarkVerifyAborted;
    if (supported) {
        if (hasMarkThrew) return QPEmptyMarkVerifyUnknown;
        if (hasMark) return QPEmptyMarkVerifyHasMarkedTextTrue;
    }
    return QPEmptyMarkVerifyConfirmedEmpty;
}

typedef struct {
    __unsafe_unretained NSString *expectedText;
    NSUInteger expectedLoc;
    NSUInteger fallbackCursor;
    NSUInteger fallbackLen;
    BOOL rangeSupported;
    BOOL hadMarkOnClient;
    BOOL allowCaretOutsideAsGone;
} QPMarkExpectation;

typedef struct {
    QPMarkReconcileState state;
    NSUInteger resolvedLoc;
    BOOL shiftedOwnMark;
    BOOL foreignHostMark;
    BOOL unverifiedHostMark;
    NSRange foreignRange;
} QPMarkInspection;

// Inspects ONLY the client's active markedRange (never surrounding document text) to classify
// a deferred or unresolved mark into Intact, Gone, Unknown, or Aborted.
static QPMarkInspection inspectHostMarkInSession(QPRPCGuard *g,
                                                 const QPMarkExpectation *exp,
                                                 NSString **outForeignClientID) {
    QPMarkInspection res = {
        .state = QPMarkReconcileUnknown,
        .resolvedLoc = NSNotFound,
        .shiftedOwnMark = NO,
        .foreignHostMark = NO,
        .unverifiedHostMark = NO,
        .foreignRange = kEmptyRange,
    };
    if (outForeignClientID) *outForeignClientID = nil;
    if (!g->client) {
        res.state = QPMarkReconcileAborted;
        return res;
    }
    NSUInteger expectedLen = exp->expectedText.length;
    if (!exp->hadMarkOnClient || !expectedLen) return res;

    NSRange nowMarked = kEmptyRange;
    BOOL threw = NO;
    if (!qpRPCReadMarkedRange(g, &nowMarked, &threw)) {
        res.state = QPMarkReconcileAborted;
        return res;
    }
    if (threw || isUnavailableMarkedRange(nowMarked)) return res;

    if (isEmptyMarkedRange(nowMarked)) {
        if (!exp->rangeSupported) return res;
        QPEmptyMarkVerifyOutcome emptyCheck = qpVerifyDoubleEmptyMark(g, &nowMarked);
        if (emptyCheck == QPEmptyMarkVerifyAborted) {
            res.state = QPMarkReconcileAborted;
            return res;
        }
        if (emptyCheck == QPEmptyMarkVerifyUnknown || emptyCheck == QPEmptyMarkVerifyHasMarkedTextTrue) {
            return res;
        }
        if (emptyCheck == QPEmptyMarkVerifyConfirmedEmpty) {
            if (exp->allowCaretOutsideAsGone && exp->expectedLoc != NSNotFound) {
                NSRange sel = kEmptyRange;
                if (!qpRPCReadSelection(g, &sel)) {
                    res.state = QPMarkReconcileAborted;
                    return res;
                }
                if (sel.location != NSNotFound &&
                    (sel.location < exp->expectedLoc || NSMaxRange(sel) > exp->expectedLoc + expectedLen)) {
                    res.state = QPMarkReconcileGone;
                    return res;
                }
            }
            // Two synchronous queries inside the same event turn cannot prove the host cancelled
            // an active composition when the caret has not moved outside the expected span.
            return res;
        }
    }

    if (nowMarked.length != expectedLen) {
        NSString *fClientID = nil;
        if (!qpRPCReadClientID(g, &fClientID, NULL)) {
            res.state = QPMarkReconcileAborted;
            return res;
        }
        res.foreignHostMark = YES;
        res.foreignRange = nowMarked;
        if (outForeignClientID) *outForeignClientID = fClientID;
        res.state = QPMarkReconcileGone;
        return res;
    }

    if (![(id)g->client respondsToSelector:@selector(attributedSubstringFromRange:)]) {
        res.unverifiedHostMark = YES;
        return res;
    }
    NSAttributedString *sub = nil;
    BOOL subThrew = NO;
    @try {
        sub = [g->client attributedSubstringFromRange:nowMarked];
    } @catch (NSException *exception) {
        subThrew = YES;
        sub = nil;
    }
    if (qpRPCAborted(g)) {
        res.state = QPMarkReconcileAborted;
        return res;
    }
    if (subThrew || !sub || !sub.string) {
        res.unverifiedHostMark = YES;
        return res;
    }
    if (![sub.string isEqualToString:exp->expectedText]) {
        NSString *fClientID = nil;
        if (!qpRPCReadClientID(g, &fClientID, NULL)) {
            res.state = QPMarkReconcileAborted;
            return res;
        }
        // Active markedText belongs to another edit target under the same proxy: never retract or overwrite it.
        res.foreignHostMark = YES;
        res.foreignRange = nowMarked;
        if (outForeignClientID) *outForeignClientID = fClientID;
        res.state = QPMarkReconcileGone;
        return res;
    }

    BOOL locMatches = NO;
    if (exp->expectedLoc != NSNotFound) {
        locMatches = (nowMarked.location == exp->expectedLoc);
    } else if (exp->fallbackCursor != NSNotFound) {
        NSRange nowSel = kEmptyRange;
        if (!qpRPCReadSelection(g, &nowSel)) {
            res.state = QPMarkReconcileAborted;
            return res;
        }
        if (nowSel.location != NSNotFound && nowSel.location == nowMarked.location + nowMarked.length) {
            locMatches = (exp->fallbackLen == expectedLen && exp->fallbackCursor >= expectedLen &&
                          nowMarked.location + expectedLen == exp->fallbackCursor);
        } else if (nowSel.location != NSNotFound && nowSel.location == nowMarked.location) {
            locMatches = (nowMarked.location == exp->fallbackCursor);
        } else {
            locMatches = (nowMarked.location == exp->fallbackCursor) ||
                         (exp->fallbackLen == expectedLen && exp->fallbackCursor >= expectedLen &&
                          nowMarked.location + expectedLen == exp->fallbackCursor);
        }
    } else {
        locMatches = YES;
    }
    if (!locMatches) {
        res.shiftedOwnMark = YES;
        res.state = QPMarkReconcileGone;
        return res;
    }
    res.resolvedLoc = nowMarked.location;
    res.state = QPMarkReconcileIntact;
    return res;
}

static BOOL resolveMarkedLocationIfNeeded(QPRPCGuard *g, NSUInteger fullMarkedLen) {
    Session *session = g->session;
    if ((session.markedClientLocation != NSNotFound && session.markedClientRangeSupported) || session.terminal) {
        return YES;
    }
    NSRange mr = kEmptyRange;
    if (!qpRPCReadMarkedRange(g, &mr, NULL)) {
        qpCleanAbortedRPC(g, YES, NO, YES);
        return NO;
    }
    if (mr.length > 0 && mr.location != NSNotFound && !isUnavailableMarkedRange(mr)) {
        session.markedClientLocation = mr.location;
        session.markedClientRangeSupported = YES;
        return YES;
    }
    if (session.markedClientLocation != NSNotFound) return YES;

    NSRange sel = kEmptyRange;
    if (!qpRPCReadSelection(g, &sel)) {
        qpCleanAbortedRPC(g, YES, NO, YES);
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

static BOOL writeInlineMarkToClient(QPRPCGuard *g,
                                    NSString *prefix,
                                    NSString *pending,
                                    NSRange subSel,
                                    NSString **outFullMarked,
                                    NSRange *outFullSel) {
    NSString *fullMarked = prefix.length ? [prefix stringByAppendingString:pending] : pending;
    NSRange fullSel = NSMakeRange(prefix.length + subSel.location, subSel.length);
    if (outFullMarked) *outFullMarked = fullMarked;
    if (outFullSel) *outFullSel = fullSel;
    @try {
        [g->client setMarkedText:markedPreedit(prefix, pending, subSel)
                  selectionRange:fullSel
                replacementRange:kEmptyRange];
    } @catch (NSException *exception) {
        [g->session clear];
        [g->session resetClientState];
        return NO;
    }
    if (qpRPCAborted(g)) {
        qpCleanAbortedRPC(g, YES, NO, NO);
        return NO;
    }
    return YES;
}

static BOOL recordDeliveredMarkOnSession(QPRPCGuard *g, NSString *fullMarked, NSRange fullSel) {
    Session *s = g->session;
    s.clientMarked = YES;
    [s recordMarkOwner:g->client];
    s.markedClientText = fullMarked;
    s.markedClientSelection = fullSel;
    if ([s hasUnresolvedMarkForClient:g->client]) [s clearUnresolvedMark];
    return resolveMarkedLocationIfNeeded(g, fullMarked.length);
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
            retractClientMark(client);
        } @finally {
            self.deliveringClient = NO;
        }
    }
    return YES;
}

- (QPMarkReconcileResult)reconcileDeferredMarkInClient:(id<IMKTextInput>)client
                                       foreignClientID:(NSString **)outForeignClientID {
    QPMarkReconcileResult report = {
        .state = QPMarkReconcileAborted,
        .orphanHostMark = NO,
        .foreignHostMark = NO,
        .unverifiedHostMark = NO,
        .foreignMarkRange = kEmptyRange,
    };
    if (outForeignClientID) *outForeignClientID = nil;
    if (self.deliveringClient || !client || !self.clientActive || ![self matchesBoundClient:client]) {
        return report;
    }
    if (!self.hasActiveComposition || self.terminal) {
        report.state = QPMarkReconcileIntact;
        return report;
    }

    NSString *expectedText = [self.markedClientText copy];
    QPMarkExpectation exp = {
        .expectedText = expectedText,
        .expectedLoc = self.markedClientLocation,
        .fallbackCursor = self.markedClientFallbackCursor,
        .fallbackLen = self.markedClientFallbackLen,
        .rangeSupported = self.markedClientRangeSupported,
        .hadMarkOnClient = [self ownsMarkInClient:client],
        .allowCaretOutsideAsGone = YES,
    };
    QPRPCGuard guard = qpMakeRPCGuard(self, client, YES);
    QPMarkInspection ins;
    NSString *foreignClientID = nil;
    self.deliveringClient = YES;
    @try {
        ins = inspectHostMarkInSession(&guard, &exp, &foreignClientID);
        if (ins.state == QPMarkReconcileAborted) {
            qpCleanAbortedRPC(&guard, exp.hadMarkOnClient, YES, YES);
            return report;
        }
    } @finally {
        self.deliveringClient = NO;
    }

    report.state = ins.state;
    report.foreignHostMark = ins.foreignHostMark;
    report.foreignMarkRange = ins.foreignRange;
    report.unverifiedHostMark = ins.unverifiedHostMark;
    if (outForeignClientID) *outForeignClientID = foreignClientID;

    if (ins.state == QPMarkReconcileIntact) {
        self.markedClientRangeSupported = YES;
        if (self.markedClientLocation == NSNotFound && ins.resolvedLoc != NSNotFound) {
            self.markedClientLocation = ins.resolvedLoc;
        }
    } else if (ins.state == QPMarkReconcileGone) {
        report.orphanHostMark = ins.shiftedOwnMark;
        [self discardPendingChoices];
        [self clear];
        [self resetClientState];
        [self purgeIdleState];
    }
    return report;
}

- (QPMarkReconcileResult)reconcileUnresolvedMarkInClient:(id<IMKTextInput>)client
                                         foreignClientID:(NSString **)outForeignClientID {
    QPMarkReconcileResult report = {
        .state = QPMarkReconcileAborted,
        .orphanHostMark = NO,
        .foreignHostMark = NO,
        .unverifiedHostMark = NO,
        .foreignMarkRange = kEmptyRange,
    };
    if (outForeignClientID) *outForeignClientID = nil;
    if (self.deliveringClient || !client || !self.clientActive || ![self matchesBoundClient:client]) {
        return report;
    }
    if (![self hasUnresolvedMarkForClient:client]) {
        report.state = QPMarkReconcileGone;
        return report;
    }
    if (self.terminal) {
        [self clearUnresolvedMark];
        report.state = QPMarkReconcileGone;
        return report;
    }

    NSString *expectedText = [self.unresolvedMarkText copy];
    QPMarkExpectation exp = {
        .expectedText = expectedText,
        .expectedLoc = self.unresolvedMarkLocation,
        .fallbackCursor = self.unresolvedMarkFallbackCursor,
        .fallbackLen = self.unresolvedMarkFallbackLen,
        .rangeSupported = self.unresolvedMarkRangeSupported,
        .hadMarkOnClient = YES,
        .allowCaretOutsideAsGone = NO,
    };
    QPRPCGuard guard = qpMakeRPCGuard(self, client, YES);
    QPMarkInspection ins;
    NSString *foreignClientID = nil;
    self.deliveringClient = YES;
    @try {
        ins = inspectHostMarkInSession(&guard, &exp, &foreignClientID);
        if (ins.state == QPMarkReconcileAborted) {
            [self clearUnresolvedMark];
            qpCleanAbortedRPC(&guard, YES, NO, YES);
            return report;
        }
    } @finally {
        self.deliveringClient = NO;
    }

    // Only clear the unresolved-mark record once the host confirms the mark is gone (or foreign) and did not shift.
    if (ins.state == QPMarkReconcileGone && !ins.shiftedOwnMark) {
        [self clearUnresolvedMark];
    }
    report.state = ins.state;
    report.orphanHostMark = ins.shiftedOwnMark;
    report.foreignHostMark = ins.foreignHostMark;
    report.foreignMarkRange = ins.foreignRange;
    report.unverifiedHostMark = ins.unverifiedHostMark;
    if (outForeignClientID) *outForeignClientID = foreignClientID;
    return report;
}

- (QPMarkReconcileState)inspectForeignHostMarkInClient:(id<IMKTextInput>)client
                                             lastRange:(NSRange *)ioRange
                                  lastClientIdentifier:(NSString **)ioClientID {
    if (self.deliveringClient || !client || !self.clientActive || ![self matchesBoundClient:client]) {
        return QPMarkReconcileAborted;
    }
    QPRPCGuard guard = qpMakeRPCGuard(self, client, YES);
    self.deliveringClient = YES;
    @try {
        NSString *nowClientID = nil;
        BOOL idOK = YES;
        if (!qpRPCReadClientID(&guard, &nowClientID, &idOK)) {
            qpCleanAbortedRPC(&guard, NO, YES, YES);
            return QPMarkReconcileAborted;
        }
        BOOL switchedTarget = (idOK && nowClientID.length > 0 && ioClientID && (*ioClientID).length > 0 &&
                               ![nowClientID isEqualToString:*ioClientID]);

        NSRange mr = kEmptyRange;
        BOOL threw = NO;
        if (!qpRPCReadMarkedRange(&guard, &mr, &threw)) {
            qpCleanAbortedRPC(&guard, NO, YES, YES);
            return QPMarkReconcileAborted;
        }
        if (threw || !idOK) return QPMarkReconcileUnknown;

        if (isUnavailableMarkedRange(mr)) {
            if (!switchedTarget) return QPMarkReconcileUnknown;
            BOOL supported = NO, hasMark = NO, hasMarkThrew = NO;
            if (!qpRPCReadHasMarkedText(&guard, &supported, &hasMark, &hasMarkThrew)) {
                qpCleanAbortedRPC(&guard, NO, YES, YES);
                return QPMarkReconcileAborted;
            }
            if (supported) {
                if (hasMarkThrew) return QPMarkReconcileUnknown;
                if (hasMark) {
                    *ioClientID = nowClientID;
                    return QPMarkReconcileIntact;
                }
            }
            return QPMarkReconcileGone;
        }

        if (isEmptyMarkedRange(mr)) {
            QPEmptyMarkVerifyOutcome emptyCheck = qpVerifyDoubleEmptyMark(&guard, &mr);
            if (emptyCheck == QPEmptyMarkVerifyAborted) {
                qpCleanAbortedRPC(&guard, NO, YES, YES);
                return QPMarkReconcileAborted;
            }
            if (emptyCheck == QPEmptyMarkVerifyUnknown) return QPMarkReconcileUnknown;
            if (emptyCheck == QPEmptyMarkVerifyHasMarkedTextTrue) {
                if (switchedTarget) *ioClientID = nowClientID;
                return QPMarkReconcileIntact;
            }
            if (emptyCheck == QPEmptyMarkVerifyConfirmedEmpty) return QPMarkReconcileGone;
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
    QPRPCGuard guard = qpMakeRPCGuard(self, client, YES);
    self.deliveringClient = YES;
    BOOL ok = NO;
    @try {
        ok = retractClientMark(client);
        if (qpRPCSessionChanged(&guard)) {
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
    const BOOL hadMarkOnClient = [self ownsMarkInClient:client];
    QPRPCGuard guard = qpMakeRPCGuard(self, client, YES);
    self.deliveringClient = YES;
    NSRect caret = NSZeroRect;
    @try {
        @try {
            [client attributesForCharacterIndex:0 lineHeightRectangle:&caret];
        } @catch (NSException *exception) {
            caret = NSZeroRect;
        }
        if (qpRPCAborted(&guard)) {
            qpCleanAbortedRPC(&guard, hadMarkOnClient, NO, NO);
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
    QPRPCGuard guard = qpMakeRPCGuard(self, client, YES);
    self.deliveringClient = YES;
    NSRange cursor = kEmptyRange;
    @try {
        cursor = queryRawSelection(client);
    } @finally {
        self.deliveringClient = NO;
    }
    if (qpRPCSessionChanged(&guard)) {
        cleanAfterAbort(self, client);
        return;
    }
    if (cursor.length) [self resetContext];
    [self checkCursor:cursor.length ? NSNotFound : cursor.location];
}

- (BOOL)deliverTo:(id<IMKTextInput>)client {
    if (self.deliveringClient || !client || !self.clientActive || ![self matchesBoundClient:client]) return NO;
    QPRPCGuard guard = qpMakeRPCGuard(self, client, YES);
    self.deliveringClient = YES;
    @try {
        NSString *commit = self.commit;
        NSString *pending = self.preedit ?: @"";
        NSString *oldPrefix = self.inlinePrefix ?: @"";
        BOOL wasMarked = self.clientMarked;

        // Keep partial selections inside one continuous inline marked string so web
        // editors never receive insertText: and setMarkedText: on the same keystroke.
        if (commit.length && pending.length) {
            BOOL secure = QPIsSecureInputActive();
            BOOL learn = self.learning && !self.learning.paused && !secure;
            NSUInteger location = NSNotFound;
            if (wasMarked && learn) {
                NSRange marked = kEmptyRange;
                @try { marked = client.markedRange; }
                @catch (NSException *exception) {}
                if (marked.length && !isUnavailableMarkedRange(marked) && marked.location < NSNotFound - oldPrefix.length) {
                    location = marked.location + oldPrefix.length;
                }
            }
            if (qpRPCSessionChanged(&guard)) {
                cleanAfterAbort(self, client);
                return NO;
            }
            NSString *nextPrefix = [oldPrefix stringByAppendingString:commit];
            NSString *fullMarked = nil;
            NSRange fullSel = NSMakeRange(0, 0);
            if (!writeInlineMarkToClient(&guard, nextPrefix, pending, self.preeditSelection, &fullMarked, &fullSel)) {
                return NO;
            }
            // Partial preedit is not yet committed to the host document: keep `self.context`
            // strictly for committed Chinese text, while `inlinePrefix` ranks the remainder.
            if (!learn) [self breakPhrase];
            else [self stageConfirmedAt:location];
            self.inlinePrefix = nextPrefix;
            return recordDeliveredMarkOnSession(&guard, fullMarked, fullSel);
        }

        if (commit.length || (oldPrefix.length && !pending.length)) {
            if (self.commitPaused) return NO;
            NSString *fullCommit = commit.length ? [oldPrefix stringByAppendingString:commit] : oldPrefix;
            BOOL secure = QPIsSecureInputActive();
            BOOL flushLearn = self.learning && !self.learning.paused && !secure;
            BOOL learn = commit.length && flushLearn;
            BOOL smart = fullCommit.length && self.ranker.enabled && !secure;
            BOOL pureChineseCommit = smart && isPureChineseText(fullCommit);
            NSUInteger fullLocation = NSNotFound;
            NSUInteger segLocation = NSNotFound;
            if (wasMarked && (learn || (pureChineseCommit && !self.terminal))) {
                NSRange marked = kEmptyRange;
                @try { marked = client.markedRange; }
                @catch (NSException *exception) {}
                if (marked.length && !isUnavailableMarkedRange(marked) && marked.location < NSNotFound - oldPrefix.length) {
                    fullLocation = marked.location;
                    segLocation = marked.location + oldPrefix.length;
                }
            }
            if (qpRPCSessionChanged(&guard)) {
                cleanAfterAbort(self, client);
                return NO;
            }
            if (QPIsSecureInputActive()) secure = YES;
            @try {
                [client insertText:fullCommit replacementRange:kEmptyRange];
            } @catch (NSException *exception) {
                [self clear];
                [self resetClientState];
                return NO;
            }
            if (qpRPCSessionChanged(&guard)) {
                cleanAfterAbort(self, client);
                return NO;
            }
            if (QPIsSecureInputActive()) secure = YES;
            pureChineseCommit = !secure && fullCommit.length && self.ranker.enabled && isPureChineseText(fullCommit);
            // Query post-insertion cursor (when markedRange was unavailable) strictly OUTSIDE
            // SQLite transactions, and re-verify session generation and secure input upon return.
            NSRange postCursor = kEmptyRange;
            if (pureChineseCommit && (self.terminal || fullLocation == NSNotFound)) {
                postCursor = queryRawSelection(client);
                if (qpRPCSessionChanged(&guard)) {
                    cleanAfterAbort(self, client);
                    return NO;
                }
                if (QPIsSecureInputActive()) secure = YES;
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
            if (!writeInlineMarkToClient(&guard, oldPrefix, pending, subSel, NULL, NULL)) {
                return NO;
            }
            return recordDeliveredMarkOnSession(&guard, fullMarked, fullSel);
        }

        if (wasMarked) {
            @try {
                [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:kEmptyRange];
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
    [self finishIn:client secure:QPIsSecureInputActive() verifyMark:NO];
}

- (void)finishIn:(id<IMKTextInput>)client secure:(BOOL)secure {
    [self finishIn:client secure:secure verifyMark:NO];
}

- (void)finishIn:(id<IMKTextInput>)client secure:(BOOL)secure verifyMark:(BOOL)verifyMark {
    if (self.deliveringClient) return;
    QPRPCGuard guard = qpMakeRPCGuard(self, client, self.clientActive);
    BOOL ownsMark = [self ownsMarkInClient:client];
    BOOL ownsPending = client && (ownsMark || (!self.clientMarked && [self matchesBoundClient:client]));
    NSString *oldPrefix = self.inlinePrefix ?: @"";
    NSString *pending = self.preedit ?: @"";
    NSString *fullPending = oldPrefix.length ? [oldPrefix stringByAppendingString:pending] : pending;
    NSString *expectedText = [self.markedClientText copy];
    QPMarkExpectation exp = {
        .expectedText = expectedText,
        .expectedLoc = self.markedClientLocation,
        .fallbackCursor = self.markedClientFallbackCursor,
        .fallbackLen = self.markedClientFallbackLen,
        .rangeSupported = self.markedClientRangeSupported,
        .hadMarkOnClient = ownsMark,
        .allowCaretOutsideAsGone = YES,
    };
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
            if (ownsMark) [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:kEmptyRange];
        } else if (verifyMark && !isTerminal) {
            QPMarkInspection ins = inspectHostMarkInSession(&guard, &exp, NULL);
            if (ins.state == QPMarkReconcileAborted) {
                if (guard.turnedSecure && !qpRPCSessionChanged(&guard)) {
                    [self clearUnresolvedMark];
                    [self purgeIdleState];
                    if (ownsMark) retractClientMark(client);
                }
            } else if (ins.state == QPMarkReconcileIntact) {
                if (fullPending.length && ownsPending) {
                    [client insertText:fullPending replacementRange:kEmptyRange];
                } else if (ownsMark) {
                    retractClientMark(client);
                }
            } else if (ins.state == QPMarkReconcileGone) {
                [self purgeIdleState];
                if (ins.shiftedOwnMark && ownsMark && !ins.foreignHostMark) retractClientMark(client);
            } else {
                // QPMarkReconcileUnknown: neither blindly commit stale pending text nor blindly clear an unverified mark.
                [self purgeIdleState];
                if (ownsMark && expectedText.length) {
                    [self recordUnresolvedMarkForClient:client
                                                   text:expectedText
                                               location:exp.expectedLoc
                                         fallbackCursor:exp.fallbackCursor
                                            fallbackLen:exp.fallbackLen
                                         rangeSupported:exp.rangeSupported];
                }
            }
        } else if (fullPending.length && ownsPending) {
            [client insertText:fullPending replacementRange:kEmptyRange];
        } else if (ownsMark) {
            [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:kEmptyRange];
        }
    } @catch (NSException *exception) {
    } @finally {
        self.deliveringClient = NO;
    }
}

@end
