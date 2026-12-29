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

static BOOL qpRPCReadTargetID(QPRPCGuard *g, QPTargetIDStatus *outStatus, NSString **outTargetID) {
    if (outStatus) *outStatus = QPTargetIDNone;
    if (outTargetID) *outTargetID = nil;
    if (!g->client || ![(id)g->client respondsToSelector:@selector(uniqueClientIdentifierString)]) {
        return YES;
    }
    NSString *ident = nil;
    BOOL threw = NO;
    @try {
        ident = [g->client uniqueClientIdentifierString];
    } @catch (NSException *exception) {
        threw = YES;
        ident = nil;
    }
    if (qpRPCAborted(g)) {
        if (outStatus) *outStatus = QPTargetIDQueryFailed;
        return NO;
    }
    if (threw) {
        if (outStatus) *outStatus = QPTargetIDQueryFailed;
        return YES;
    }
    if (ident.length > 0) {
        if (outStatus) *outStatus = QPTargetIDValue;
        if (outTargetID) *outTargetID = [ident copy];
    }
    return YES;
}

typedef NS_ENUM(NSUInteger, QPHostMarkEvidence) {
    QPHostMarkEvidenceAborted = 0,
    QPHostMarkEvidencePresentRange,         // Non-empty markedRange {loc, len} observed
    QPHostMarkEvidencePresentFlagOnly,      // Range empty/unavailable, but hasMarkedText == YES
    QPHostMarkEvidenceConfirmedEmpty,       // Range returned empty twice AND hasMarkedText supported & returned NO
    QPHostMarkEvidenceUnavailableConfirmedEmpty, // Range returned {NSNotFound, NSNotFound} AND hasMarkedText == NO
    QPHostMarkEvidenceEmptyUnverified,      // Range returned empty, hasMarkedText unsupported
    QPHostMarkEvidenceQueryFailed           // markedRange or hasMarkedText threw, or range unavailable without hasMarkedText
};

// Single source of truth for probing a client's active mark state without reading document text.
// Filters a single transient empty markedRange via one re-query when retryTransientEmpty is YES,
// and requires secondary confirmation (`-hasMarkedText` == NO) before classifying an empty range as ConfirmedEmpty.
static QPHostMarkEvidence qpProbeHostMark(QPRPCGuard *g, BOOL retryTransientEmpty, NSRange *outRange) {
    if (outRange) *outRange = kEmptyRange;
    NSRange mr = kEmptyRange;
    BOOL threw = NO;
    if (!qpRPCReadMarkedRange(g, &mr, &threw)) return QPHostMarkEvidenceAborted;
    if (threw) return QPHostMarkEvidenceQueryFailed;

    if (isUnavailableMarkedRange(mr)) {
        BOOL supported = NO, hasMark = NO, hasMarkThrew = NO;
        if (!qpRPCReadHasMarkedText(g, &supported, &hasMark, &hasMarkThrew)) return QPHostMarkEvidenceAborted;
        if (!supported || hasMarkThrew) return QPHostMarkEvidenceQueryFailed;
        return hasMark ? QPHostMarkEvidencePresentFlagOnly : QPHostMarkEvidenceUnavailableConfirmedEmpty;
    }

    if (isEmptyMarkedRange(mr)) {
        if (!retryTransientEmpty) return QPHostMarkEvidenceEmptyUnverified;
        if (!qpRPCReadMarkedRange(g, &mr, &threw)) return QPHostMarkEvidenceAborted;
        if (threw || isUnavailableMarkedRange(mr)) return QPHostMarkEvidenceQueryFailed;
        if (!isEmptyMarkedRange(mr)) {
            if (outRange) *outRange = mr;
            return QPHostMarkEvidencePresentRange;
        }
        BOOL supported = NO, hasMark = NO, hasMarkThrew = NO;
        if (!qpRPCReadHasMarkedText(g, &supported, &hasMark, &hasMarkThrew)) return QPHostMarkEvidenceAborted;
        if (!supported) return QPHostMarkEvidenceEmptyUnverified;
        if (hasMarkThrew) return QPHostMarkEvidenceQueryFailed;
        return hasMark ? QPHostMarkEvidencePresentFlagOnly : QPHostMarkEvidenceConfirmedEmpty;
    }

    if (outRange) *outRange = mr;
    return QPHostMarkEvidencePresentRange;
}

typedef struct {
    __unsafe_unretained NSString *expectedText;
    NSUInteger expectedLoc;
    NSUInteger expectedSelLen;
    NSUInteger fallbackCursor;
    NSUInteger fallbackLen;
    BOOL rangeSupported;
    BOOL hadMarkOnClient;
    BOOL allowCaretOutsideAsGone;
} QPMarkExpectation;

static inline BOOL isIgnorableMarkSeparator(unichar c) {
    return c == ' ' || c == 0x00A0 || c == 0x200B || c == 0x200C || c == 0x200D || c == 0xFEFF;
}

// Strips syllable-separator whitespace and zero-width wrap markers that web/rich-text editors
// (WebKit, Chromium, ProseMirror) normalize inside an inline composition span at line wrap.
static NSString *qpCanonicalMarkString(NSString *s) {
    NSUInteger len = s.length;
    if (!len) return @"";
    unichar stackBuf[256];
    unichar *buf = (len <= 256) ? stackBuf : (unichar *)malloc(len * sizeof(unichar));
    if (!buf) return s;
    [s getCharacters:buf range:NSMakeRange(0, len)];
    NSUInteger outLen = 0;
    for (NSUInteger i = 0; i < len; ++i) {
        if (!isIgnorableMarkSeparator(buf[i])) {
            buf[outLen++] = buf[i];
        }
    }
    NSString *res = (outLen == len) ? s : [[NSString alloc] initWithCharacters:buf length:outLen];
    if (buf != stackBuf) free(buf);
    return res;
}

typedef struct {
    QPMarkReconcileState state;
    NSUInteger resolvedLoc;
    BOOL shiftedOwnMark;
    BOOL foreignHostMark;
    BOOL unverifiedHostMark;
} QPMarkInspection;

// Inspects ONLY the client's active markedRange (never surrounding document text) to classify
// a deferred or unresolved mark into Intact, Gone, Unknown, or Aborted.
static QPMarkInspection inspectHostMarkInSession(QPRPCGuard *g, const QPMarkExpectation *exp) {
    QPMarkInspection res = {
        .state = QPMarkReconcileUnknown,
        .resolvedLoc = NSNotFound,
        .shiftedOwnMark = NO,
        .foreignHostMark = NO,
        .unverifiedHostMark = NO,
    };
    if (!g->client) {
        res.state = QPMarkReconcileAborted;
        return res;
    }
    NSUInteger expectedLen = exp->expectedText.length;
    if (!exp->hadMarkOnClient || !expectedLen) return res;

    NSRange nowMarked = kEmptyRange;
    QPHostMarkEvidence ev = qpProbeHostMark(g, exp->rangeSupported, &nowMarked);
    if (ev == QPHostMarkEvidenceAborted) {
        res.state = QPMarkReconcileAborted;
        return res;
    }
    if (ev == QPHostMarkEvidenceQueryFailed ||
        ev == QPHostMarkEvidencePresentFlagOnly ||
        ev == QPHostMarkEvidenceUnavailableConfirmedEmpty) {
        return res;
    }
    if (ev == QPHostMarkEvidenceConfirmedEmpty || ev == QPHostMarkEvidenceEmptyUnverified) {
        if (exp->rangeSupported && exp->allowCaretOutsideAsGone && exp->expectedLoc != NSNotFound) {
            NSRange sel = kEmptyRange;
            if (!qpRPCReadSelection(g, &sel)) {
                res.state = QPMarkReconcileAborted;
                return res;
            }
            if (sel.location != NSNotFound &&
                (sel.location < exp->expectedLoc ||
                 NSMaxRange(sel) > exp->expectedLoc + expectedLen ||
                 sel.length > exp->expectedSelLen)) {
                res.state = QPMarkReconcileGone;
                return res;
            }
        }
        // Within a single event turn, do not discard our own active composition unless the caret
        // moved outside the expected span or the host converted the inline mark into a text selection.
        return res;
    }

    NSString *canonExpected = qpCanonicalMarkString(exp->expectedText);
    if (!canonExpected.length || nowMarked.length < canonExpected.length || nowMarked.length > expectedLen + 8) {
        res.foreignHostMark = YES;
        res.state = QPMarkReconcileGone;
        return res;
    }

    if (![(id)g->client respondsToSelector:@selector(attributedSubstringFromRange:)]) {
        if (nowMarked.length != expectedLen) {
            res.foreignHostMark = YES;
            res.state = QPMarkReconcileGone;
        } else {
            res.unverifiedHostMark = YES;
        }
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
        if (nowMarked.length != expectedLen) {
            res.foreignHostMark = YES;
            res.state = QPMarkReconcileGone;
        } else {
            res.unverifiedHostMark = YES;
        }
        return res;
    }
    if (![sub.string isEqualToString:exp->expectedText] &&
        ![qpCanonicalMarkString(sub.string) isEqualToString:canonExpected]) {
        // Active markedText belongs to another edit target under the same proxy: never retract or overwrite it.
        res.foreignHostMark = YES;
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

- (QPMarkReconcileResult)reconcileDeferredMarkInClient:(id<IMKTextInput>)client {
    QPMarkReconcileResult report = {
        .state = QPMarkReconcileAborted,
        .orphanHostMark = NO,
        .foreignHostMark = NO,
        .unverifiedHostMark = NO,
    };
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
        .expectedSelLen = self.markedClientSelection.length,
        .fallbackCursor = self.markedClientFallbackCursor,
        .fallbackLen = self.markedClientFallbackLen,
        .rangeSupported = self.markedClientRangeSupported,
        .hadMarkOnClient = [self ownsMarkInClient:client],
        .allowCaretOutsideAsGone = YES,
    };
    QPRPCGuard guard = qpMakeRPCGuard(self, client, YES);
    QPMarkInspection ins;
    self.deliveringClient = YES;
    @try {
        ins = inspectHostMarkInSession(&guard, &exp);
        if (ins.state == QPMarkReconcileAborted) {
            qpCleanAbortedRPC(&guard, exp.hadMarkOnClient, YES, YES);
            return report;
        }
    } @finally {
        self.deliveringClient = NO;
    }

    report.state = ins.state;
    report.foreignHostMark = ins.foreignHostMark;
    report.unverifiedHostMark = ins.unverifiedHostMark;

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

- (QPMarkReconcileResult)reconcileUnresolvedMarkInClient:(id<IMKTextInput>)client {
    QPMarkReconcileResult report = {
        .state = QPMarkReconcileAborted,
        .orphanHostMark = NO,
        .foreignHostMark = NO,
        .unverifiedHostMark = NO,
    };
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
        .expectedSelLen = 0,
        .fallbackCursor = self.unresolvedMarkFallbackCursor,
        .fallbackLen = self.unresolvedMarkFallbackLen,
        .rangeSupported = self.unresolvedMarkRangeSupported,
        .hadMarkOnClient = YES,
        .allowCaretOutsideAsGone = NO,
    };
    QPRPCGuard guard = qpMakeRPCGuard(self, client, YES);
    QPMarkInspection ins;
    self.deliveringClient = YES;
    @try {
        ins = inspectHostMarkInSession(&guard, &exp);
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
    report.unverifiedHostMark = ins.unverifiedHostMark;
    return report;
}

- (QPTargetIDStatus)queryTargetID:(NSString **)outTargetID inClient:(id<IMKTextInput>)client {
    if (outTargetID) *outTargetID = nil;
    if (self.deliveringClient || !client || ![self matchesBoundClient:client]) {
        return QPTargetIDQueryFailed;
    }
    QPRPCGuard guard = qpMakeRPCGuard(self, client, self.clientActive);
    QPTargetIDStatus status = QPTargetIDNone;
    NSString *ident = nil;
    self.deliveringClient = YES;
    @try {
        if (!qpRPCReadTargetID(&guard, &status, &ident)) {
            qpCleanAbortedRPC(&guard, NO, YES, YES);
            return QPTargetIDQueryFailed;
        }
    } @finally {
        self.deliveringClient = NO;
    }
    if (outTargetID) *outTargetID = ident;
    return status;
}

- (QPHostMarkProbeResult)probeHostMarkInClient:(id<IMKTextInput>)client
                           retryTransientEmpty:(BOOL)retryTransientEmpty
                                   outTargetID:(NSString **)outTargetID {
    QPHostMarkProbeResult res = {
        .state = QPHostMarkProbeAborted,
        .targetStatus = QPTargetIDQueryFailed,
        .targetChangedDuringProbe = NO,
    };
    if (outTargetID) *outTargetID = nil;
    if (self.deliveringClient || !client || ![self matchesBoundClient:client]) {
        return res;
    }
    QPRPCGuard guard = qpMakeRPCGuard(self, client, self.clientActive);
    QPTargetIDStatus preStatus = QPTargetIDNone;
    NSString *preID = nil;
    QPTargetIDStatus postStatus = QPTargetIDNone;
    NSString *postID = nil;
    self.deliveringClient = YES;
    @try {
        if (!qpRPCReadTargetID(&guard, &preStatus, &preID)) {
            qpCleanAbortedRPC(&guard, NO, YES, YES);
            return res;
        }
        QPHostMarkEvidence ev = qpProbeHostMark(&guard, retryTransientEmpty, NULL);
        if (ev == QPHostMarkEvidenceAborted) {
            qpCleanAbortedRPC(&guard, NO, YES, YES);
            return res;
        }
        // Re-verify target identity AFTER probing mark state so a mid-probe target switch is never missed.
        if (!qpRPCReadTargetID(&guard, &postStatus, &postID)) {
            qpCleanAbortedRPC(&guard, NO, YES, YES);
            return res;
        }
        res.targetChangedDuringProbe = (preStatus != postStatus) ||
                                       (preStatus == QPTargetIDValue && ![preID isEqualToString:postID]);
        if (preStatus == QPTargetIDQueryFailed || postStatus == QPTargetIDQueryFailed) {
            res.targetStatus = QPTargetIDQueryFailed;
        } else {
            res.targetStatus = postStatus;
            if (outTargetID) *outTargetID = postID;
        }
        switch (ev) {
            case QPHostMarkEvidenceAborted:
                res.state = QPHostMarkProbeAborted;
                break;
            case QPHostMarkEvidencePresentRange:
            case QPHostMarkEvidencePresentFlagOnly:
                res.state = QPHostMarkProbePresent;
                break;
            case QPHostMarkEvidenceConfirmedEmpty:
            case QPHostMarkEvidenceUnavailableConfirmedEmpty:
                res.state = QPHostMarkProbeConfirmedEmpty;
                break;
            case QPHostMarkEvidenceEmptyUnverified:
            case QPHostMarkEvidenceQueryFailed:
                res.state = QPHostMarkProbeUnverified;
                break;
        }
        return res;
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
        .expectedSelLen = self.markedClientSelection.length,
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
            QPMarkInspection ins = inspectHostMarkInSession(&guard, &exp);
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
