#import "Client.h"
#import <Carbon/Carbon.h>
#import <objc/runtime.h>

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

typedef NS_ENUM(NSUInteger, QPTargetMatchState) {
    QPTargetMatchConfirmed = 0,
    QPTargetMatchSwitched,
    QPTargetMatchUnverified
};

// Classification of how a specific `IMKTextInput` client implements `-uniqueClientIdentifierString`:
// - Unprobed: no non-empty identifier observed yet.
// - Deterministic: confirmed via two consecutive identical non-empty reads (`a == b`); 1 RPC per read thereafter.
// - SuspectedNonce: one 3-sample read saw three pairwise-distinct values (`s1 != s2 != s3`); re-probed once
//   so multi-step mid-calibration target switches (`window-1 -> window-X -> window-A`) self-heal to Deterministic.
// - ConfirmedNonce: two separate probes produced 5 pairwise-distinct non-empty strings (per-call random nonce
//   generator such as `NSProcessInfo.globallyUniqueString`); 0 RPCs thereafter.
typedef NS_ENUM(NSUInteger, QPClientIDMode) {
    QPClientIDModeUnprobed = 0,
    QPClientIDModeDeterministic,
    QPClientIDModeSuspectedNonce,
    QPClientIDModeConfirmedNonce
};

typedef struct {
    BOOL present;
    NSUInteger generation;
    const void *clientPtr;
    QPTargetSnapshot target;
} QPTargetBinding;

static inline QPTargetBinding qpEmptyTargetBinding(void) {
    return (QPTargetBinding){
        .present = NO,
        .generation = 0,
        .clientPtr = NULL,
        .target = QPTargetSnapshotNone(),
    };
}

@interface QPMacTargetTracker : NSObject {
@public
    __weak id _calibratedClient;
    QPClientIDMode _idMode;
    QPTargetBinding _active;
    QPTargetBinding _unresolved;
    QPTargetBinding _context;
}
@end

@implementation QPMacTargetTracker
@end

static const char kQPTargetTrackerKey = 0;

static QPMacTargetTracker *qpTargetTracker(Session *session, BOOL create) {
    if (!session) return nil;
    QPMacTargetTracker *tr = objc_getAssociatedObject(session, &kQPTargetTrackerKey);
    if (!tr && create) {
        tr = [QPMacTargetTracker new];
        objc_setAssociatedObject(session, &kQPTargetTrackerKey, tr, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return tr;
}

// Apple's real macOS InputMethodKit client wrappers (`_IPMDServerClientWrapperLegacy` and
// `_IPMDServerClientWrapperModern`) forward `-uniqueClientIdentifierString` to `IMKInputSession`,
// which invokes `NSProcessInfo.globallyUniqueString` (or falls back to `bundleIdentifier` on DO).
static BOOL qpIsAppleEphemeralIMKClient(id<IMKTextInput> client) {
    if (!client) return NO;
    static Class sWrapperClass = Nil;
    static Class sWrapperModernClass = Nil;
    static Class sWrapperLegacyClass = Nil;
    static Class sSessionClass = Nil;
    static Class sSessionModernClass = Nil;
    static Class sSessionLegacyClass = Nil;
    static Class sInterposerModernClass = Nil;
    static Class sInterposerLegacyClass = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sWrapperClass = NSClassFromString(@"_IPMDServerClientWrapper");
        sWrapperModernClass = NSClassFromString(@"_IPMDServerClientWrapperModern");
        sWrapperLegacyClass = NSClassFromString(@"_IPMDServerClientWrapperLegacy");
        sSessionClass = NSClassFromString(@"IMKInputSession");
        sSessionModernClass = NSClassFromString(@"IMKInputSession_Modern");
        sSessionLegacyClass = NSClassFromString(@"IMKInputSession_Legacy");
        sInterposerModernClass = NSClassFromString(@"_IMKXPCCompatibilityDOProxyInterposerModern");
        sInterposerLegacyClass = NSClassFromString(@"_IMKXPCCompatibilityDOProxyInterposerLegacy");
    });
    id obj = (id)client;
    if ((sWrapperLegacyClass && [obj isKindOfClass:sWrapperLegacyClass]) ||
        (sWrapperModernClass && [obj isKindOfClass:sWrapperModernClass]) ||
        (sWrapperClass && [obj isKindOfClass:sWrapperClass]) ||
        (sSessionLegacyClass && [obj isKindOfClass:sSessionLegacyClass]) ||
        (sSessionModernClass && [obj isKindOfClass:sSessionModernClass]) ||
        (sSessionClass && [obj isKindOfClass:sSessionClass]) ||
        (sInterposerLegacyClass && [obj isKindOfClass:sInterposerLegacyClass]) ||
        (sInterposerModernClass && [obj isKindOfClass:sInterposerModernClass])) {
        return YES;
    }
    NSString *clsName = NSStringFromClass([obj class]);
    return [clsName hasPrefix:@"_IPMDServerClientWrapper"] ||
           [clsName hasPrefix:@"IMKInputSession"] ||
           [clsName hasPrefix:@"_IMKXPCCompatibilityDOProxyInterposer"];
}

static BOOL qpIsEphemeralIMKSessionClient(Session *session, id<IMKTextInput> client) {
    if (!client) return NO;
    if (qpIsAppleEphemeralIMKClient(client)) return YES;
    QPMacTargetTracker *tr = qpTargetTracker(session, NO);
    return tr && tr->_calibratedClient == (id)client &&
           (tr->_idMode == QPClientIDModeSuspectedNonce || tr->_idMode == QPClientIDModeConfirmedNonce);
}

static BOOL qpRawReadSingleTargetID(id<IMKTextInput> client,
                                    QPRPCGuard *guardOrNull,
                                    NSString **outIdent,
                                    BOOL *outThrew) {
    NSString *ident = nil;
    BOOL threw = NO;
    @try {
        ident = [client uniqueClientIdentifierString];
    } @catch (NSException *exception) {
        threw = YES;
        ident = nil;
    }
    if (outIdent) *outIdent = ident;
    if (outThrew) *outThrew = threw;
    return !(guardOrNull && qpRPCAborted(guardOrNull));
}

static BOOL qpReadClientTarget(Session *session,
                               id<IMKTextInput> client,
                               QPRPCGuard *guardOrNull,
                               QPTargetSnapshot *outSnapshot) {
    if (outSnapshot) *outSnapshot = QPTargetSnapshotNone();
    if (!client || ![(id)client respondsToSelector:@selector(uniqueClientIdentifierString)] ||
        qpIsAppleEphemeralIMKClient(client)) {
        return YES;
    }
    QPMacTargetTracker *tr = qpTargetTracker(session, YES);
    if (tr && tr->_calibratedClient != (id)client) {
        tr->_calibratedClient = (id)client;
        tr->_idMode = QPClientIDModeUnprobed;
    }
    if (tr && tr->_idMode == QPClientIDModeConfirmedNonce) {
        return YES;
    }

    NSString *ident1 = nil;
    BOOL threw1 = NO;
    if (!qpRawReadSingleTargetID(client, guardOrNull, &ident1, &threw1)) {
        if (outSnapshot) *outSnapshot = QPTargetSnapshotFailed();
        return NO;
    }
    if (threw1) {
        if (outSnapshot) *outSnapshot = QPTargetSnapshotFailed();
        return YES;
    }
    if (!ident1.length) {
        return YES;
    }
    if (tr && tr->_idMode == QPClientIDModeDeterministic) {
        if (outSnapshot) *outSnapshot = QPTargetSnapshotMakeValue(ident1, NO);
        return YES;
    }

    // Unprobed or SuspectedNonce: verify stability without permanently disabling target IDs on a genuine switch.
    NSString *ident2 = nil;
    BOOL threw2 = NO;
    if (!qpRawReadSingleTargetID(client, guardOrNull, &ident2, &threw2)) {
        if (outSnapshot) *outSnapshot = QPTargetSnapshotFailed();
        return NO;
    }
    if (threw2) {
        if (outSnapshot) *outSnapshot = QPTargetSnapshotFailed();
        return YES;
    }
    if (!ident2.length) {
        // Non-empty `ident1` followed immediately by nil/empty `ident2` is a mid-read switch to an unlabelled
        // target, never a random-nonce generator (`globallyUniqueString` is always non-empty).
        if (outSnapshot) {
            *outSnapshot = (QPTargetSnapshot){ .status = QPTargetIDNone, .identifier = nil, .switchedDuringRead = YES };
        }
        return YES;
    }
    if ([ident1 isEqualToString:ident2]) {
        if (tr) tr->_idMode = QPClientIDModeDeterministic;
        if (outSnapshot) *outSnapshot = QPTargetSnapshotMakeValue(ident1, NO);
        return YES;
    }

    if (tr && tr->_idMode == QPClientIDModeSuspectedNonce) {
        // Second independent probe also produced non-idempotent strings (`s4 != s5` after `s1 != s2 != s3`):
        // confirmed per-call random-nonce proxy.
        tr->_idMode = QPClientIDModeConfirmedNonce;
        return YES;
    }

    // First probe saw `ident1 != ident2` (e.g. `window-1 -> window-A` vs `nonce-1 -> nonce-2`):
    // take a 3rd sample immediately. If `ident2 == ident3`, a real switch to deterministic `ident2` just occurred!
    NSString *ident3 = nil;
    BOOL threw3 = NO;
    if (!qpRawReadSingleTargetID(client, guardOrNull, &ident3, &threw3)) {
        if (outSnapshot) *outSnapshot = QPTargetSnapshotFailed();
        return NO;
    }
    if (threw3) {
        if (outSnapshot) *outSnapshot = QPTargetSnapshotFailed();
        return YES;
    }
    if (!ident3.length) {
        if (outSnapshot) {
            *outSnapshot = (QPTargetSnapshot){ .status = QPTargetIDNone, .identifier = nil, .switchedDuringRead = YES };
        }
        return YES;
    }
    if ([ident2 isEqualToString:ident3]) {
        if (tr) tr->_idMode = QPClientIDModeDeterministic;
        if (outSnapshot) *outSnapshot = QPTargetSnapshotMakeValue(ident2, YES);
        return YES;
    }

    // Three pairwise-distinct strings (`ident1 != ident2 && ident2 != ident3`) in one synchronous read:
    // mark as SuspectedNonce so a second check confirms whether this is a true nonce generator or multi-step churn.
    if (tr) tr->_idMode = QPClientIDModeSuspectedNonce;
    return YES;
}

static BOOL qpRPCReadTarget(QPRPCGuard *g, QPTargetSnapshot *outSnapshot) {
    return qpReadClientTarget(g->session, g->client, g, outSnapshot);
}

static QPTargetSnapshot qpNormalizedTrackedSnapshot(QPTargetSnapshot snap) {
    snap.switchedDuringRead = NO;
    return snap;
}

static void qpBindTarget(QPTargetBinding *slot, NSUInteger gen, id<IMKTextInput> client, QPTargetSnapshot snap) {
    if (!slot || !client) return;
    slot->present = YES;
    slot->generation = gen;
    slot->clientPtr = (__bridge const void *)client;
    slot->target = qpNormalizedTrackedSnapshot(snap);
}

static void qpRecordActiveTarget(Session *session, id<IMKTextInput> client, QPTargetSnapshot snap) {
    if (!session || !client) return;
    QPMacTargetTracker *tr = qpTargetTracker(session, YES);
    qpBindTarget(&tr->_active, session.clientGeneration, client, snap);
}

static void qpClearActiveTarget(Session *session) {
    QPMacTargetTracker *tr = qpTargetTracker(session, NO);
    if (tr) tr->_active = qpEmptyTargetBinding();
}

static void qpRecordUnresolvedTarget(Session *session, id<IMKTextInput> client, QPTargetSnapshot snap) {
    if (!session || !client) return;
    QPMacTargetTracker *tr = qpTargetTracker(session, YES);
    qpBindTarget(&tr->_unresolved, 0, client, snap);
}

static void qpClearUnresolvedTarget(Session *session) {
    QPMacTargetTracker *tr = qpTargetTracker(session, NO);
    if (tr) tr->_unresolved = qpEmptyTargetBinding();
}

static void qpRecordContextTarget(Session *session, id<IMKTextInput> client, QPTargetSnapshot snap) {
    if (!session || !client) return;
    QPMacTargetTracker *tr = qpTargetTracker(session, YES);
    qpBindTarget(&tr->_context, session.clientGeneration, client, snap);
}

static void qpClearContextTarget(Session *session) {
    QPMacTargetTracker *tr = qpTargetTracker(session, NO);
    if (tr) tr->_context = qpEmptyTargetBinding();
}

static BOOL qpReadTrackedActiveTarget(Session *session, id<IMKTextInput> client, QPTargetSnapshot *outSnap) {
    if (outSnap) *outSnap = QPTargetSnapshotNone();
    QPMacTargetTracker *tr = qpTargetTracker(session, NO);
    if (!tr || !tr->_active.present ||
        tr->_active.clientPtr != (__bridge const void *)client ||
        (tr->_active.generation != session.clientGeneration && ![session ownsMarkInClient:client])) {
        return NO;
    }
    if (outSnap) *outSnap = tr->_active.target;
    return YES;
}

static BOOL qpReadTrackedUnresolvedTarget(Session *session, id<IMKTextInput> client, QPTargetSnapshot *outSnap) {
    if (outSnap) *outSnap = QPTargetSnapshotNone();
    QPMacTargetTracker *tr = qpTargetTracker(session, NO);
    if (!tr || !tr->_unresolved.present || tr->_unresolved.clientPtr != (__bridge const void *)client) {
        return NO;
    }
    if (outSnap) *outSnap = tr->_unresolved.target;
    return YES;
}

static BOOL qpReadTrackedContextTarget(Session *session, id<IMKTextInput> client, QPTargetSnapshot *outSnap) {
    if (outSnap) *outSnap = QPTargetSnapshotNone();
    QPMacTargetTracker *tr = qpTargetTracker(session, NO);
    if (!tr || !tr->_context.present || tr->_context.generation != session.clientGeneration ||
        tr->_context.clientPtr != (__bridge const void *)client) {
        return NO;
    }
    if (outSnap) *outSnap = tr->_context.target;
    return YES;
}

static QPTargetMatchState qpCompareTargetOwnership(BOOL hasExpected, QPTargetSnapshot exp, QPTargetSnapshot now) {
    if (!hasExpected || exp.status == QPTargetIDQueryFailed) {
        return now.switchedDuringRead ? QPTargetMatchSwitched : QPTargetMatchConfirmed;
    }
    if (now.switchedDuringRead) {
        return (now.status == QPTargetIDQueryFailed) ? QPTargetMatchUnverified : QPTargetMatchSwitched;
    }
    if (exp.status == QPTargetIDValue) {
        if (now.status == QPTargetIDQueryFailed) return QPTargetMatchUnverified;
        if (now.status == QPTargetIDValue && exp.identifier.length > 0 &&
            [exp.identifier isEqualToString:now.identifier]) {
            return QPTargetMatchConfirmed;
        }
        return QPTargetMatchSwitched;
    }
    if (now.status == QPTargetIDValue) {
        return QPTargetMatchSwitched;
    }
    return QPTargetMatchConfirmed;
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
        if (!supported) {
            // Real macOS IMKInputSession proxies do not expose `-hasMarkedText`, map 1-to-1 per NSTextInputContext,
            // and return `{NSNotFound, NSNotFound}` on XPC failure vs `{NSNotFound, 0}` when the inline session is empty.
            return qpIsEphemeralIMKSessionClient(g->session, g->client)
                       ? QPHostMarkEvidenceConfirmedEmpty
                       : QPHostMarkEvidenceEmptyUnverified;
        }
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

static BOOL qpEvidenceConfirmsNoForeignMark(QPHostMarkEvidence ev) {
    return ev == QPHostMarkEvidenceConfirmedEmpty || ev == QPHostMarkEvidenceUnavailableConfirmedEmpty;
}

static BOOL qpSettleSwitchedTargetForActiveSession(QPRPCGuard *g, QPMarkReconcileResult *outReport) {
    QPHostMarkEvidence ev = qpProbeHostMark(g, YES, NULL);
    qpClearActiveTarget(g->session);
    if (ev == QPHostMarkEvidenceAborted) {
        qpCleanAbortedRPC(g, NO, YES, YES);
        return NO;
    }
    [g->session discardPendingChoices];
    [g->session clear];
    [g->session resetClientState];
    [g->session purgeIdleState];
    outReport->state = QPMarkReconcileGone;
    outReport->foreignHostMark = !qpEvidenceConfirmsNoForeignMark(ev);
    return YES;
}

static BOOL qpSettleSwitchedTargetForUnresolvedMark(QPRPCGuard *g, QPMarkReconcileResult *outReport) {
    QPHostMarkEvidence ev = qpProbeHostMark(g, YES, NULL);
    [g->session clearUnresolvedMark];
    qpClearUnresolvedTarget(g->session);
    if (ev == QPHostMarkEvidenceAborted) {
        qpCleanAbortedRPC(g, NO, NO, YES);
        return NO;
    }
    outReport->state = QPMarkReconcileGone;
    outReport->foreignHostMark = !qpEvidenceConfirmsNoForeignMark(ev);
    return YES;
}

static BOOL recordDeliveredMarkOnSession(QPRPCGuard *g,
                                         NSString *fullMarked,
                                         NSRange fullSel,
                                         QPTargetSnapshot targetSnap) {
    Session *s = g->session;
    QPMacTargetTracker *tr = qpTargetTracker(s, NO);
    if (tr && tr->_calibratedClient == (id)g->client && tr->_idMode == QPClientIDModeSuspectedNonce) {
        // Resolve a single-turn 3-way target churn (`window-1 -> window-X -> window-A`) vs a true random-nonce
        // proxy right after delivering the inline mark, so even a 1-character composition locks onto `window-A`
        // while a true nonce proxy reaches `ConfirmedNonce` on Key 1 (`0` target-ID RPCs on subsequent keys).
        QPTargetSnapshot settled = QPTargetSnapshotNone();
        if (!qpRPCReadTarget(g, &settled)) {
            qpClearActiveTarget(s);
            qpCleanAbortedRPC(g, YES, NO, NO);
            return NO;
        }
        if (settled.status != QPTargetIDQueryFailed) {
            targetSnap = settled;
        }
    }
    BOOL hadTrackedTarget = qpReadTrackedActiveTarget(s, g->client, NULL);
    s.clientMarked = YES;
    [s recordMarkOwner:g->client];
    s.markedClientText = fullMarked;
    s.markedClientSelection = fullSel;
    if (!hadTrackedTarget) {
        qpRecordActiveTarget(s, g->client, targetSnap);
    }
    if ([s hasUnresolvedMarkForClient:g->client]) {
        [s clearUnresolvedMark];
        qpClearUnresolvedTarget(s);
    }
    return resolveMarkedLocationIfNeeded(g, fullMarked.length);
}

@implementation Session (Client)

- (void)clearActiveTargetOwnership {
    qpClearActiveTarget(self);
}

- (void)calibrateTargetIDForClient:(id<IMKTextInput>)client {
    if (self.deliveringClient || !client || QPIsSecureInputActive() ||
        ![(id)client respondsToSelector:@selector(uniqueClientIdentifierString)] ||
        qpIsAppleEphemeralIMKClient(client)) {
        return;
    }
    QPMacTargetTracker *tr = qpTargetTracker(self, YES);
    if (tr->_calibratedClient == (id)client &&
        (tr->_idMode == QPClientIDModeDeterministic || tr->_idMode == QPClientIDModeConfirmedNonce)) {
        return;
    }
    QPRPCGuard guard = qpMakeRPCGuard(self, client, self.clientActive);
    self.deliveringClient = YES;
    @try {
        QPTargetSnapshot snap = QPTargetSnapshotNone();
        if (!qpReadClientTarget(self, client, &guard, &snap)) {
            qpCleanAbortedRPC(&guard, NO, YES, YES);
        }
    } @finally {
        self.deliveringClient = NO;
    }
}

- (BOOL)clearIfSecure:(BOOL)secure inClient:(id<IMKTextInput>)client {
    if (!secure) return NO;
    BOOL ownsActive = [self ownsMarkInClient:client] && [self matchesBoundClient:client];
    BOOL ownsUnresolved = [self hasUnresolvedMarkForClient:client];
    BOOL clearHostMark = !self.deliveringClient && (ownsActive || ownsUnresolved);
    QPTargetSnapshot expTarget = QPTargetSnapshotNone();
    BOOL hasExpTarget = NO;
    if (ownsActive) {
        hasExpTarget = qpReadTrackedActiveTarget(self, client, &expTarget);
    } else if (ownsUnresolved) {
        hasExpTarget = qpReadTrackedUnresolvedTarget(self, client, &expTarget);
    }
    qpClearActiveTarget(self);
    qpClearUnresolvedTarget(self);
    qpClearContextTarget(self);
    [self clearUnresolvedMark];
    [self discardPendingChoices];
    [self clear];
    [self resetClientState];
    [self purgeIdleState];
    if (clearHostMark) {
        self.deliveringClient = YES;
        @try {
            BOOL sameTarget = YES;
            if (hasExpTarget && [(id)client respondsToSelector:@selector(uniqueClientIdentifierString)]) {
                QPTargetSnapshot nowTarget = QPTargetSnapshotNone();
                qpReadClientTarget(self, client, NULL, &nowTarget);
                sameTarget = (qpCompareTargetOwnership(YES, expTarget, nowTarget) == QPTargetMatchConfirmed);
            }
            if (sameTarget) retractClientMark(client);
        } @finally {
            self.deliveringClient = NO;
        }
    }
    return YES;
}

- (QPMarkReconcileResult)verifyActiveTargetInClient:(id<IMKTextInput>)client {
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
    QPTargetSnapshot expTarget = QPTargetSnapshotNone();
    BOOL hasExpTarget = qpReadTrackedActiveTarget(self, client, &expTarget);
    if (!hasExpTarget) {
        report.state = QPMarkReconcileIntact;
        return report;
    }
    QPRPCGuard guard = qpMakeRPCGuard(self, client, YES);
    QPTargetSnapshot nowTarget = QPTargetSnapshotNone();
    QPTargetMatchState match = QPTargetMatchConfirmed;
    self.deliveringClient = YES;
    @try {
        if (!qpRPCReadTarget(&guard, &nowTarget)) {
            qpClearActiveTarget(self);
            qpCleanAbortedRPC(&guard, [self ownsMarkInClient:client], YES, YES);
            return report;
        }
        match = qpCompareTargetOwnership(YES, expTarget, nowTarget);
        if (match == QPTargetMatchSwitched) {
            qpSettleSwitchedTargetForActiveSession(&guard, &report);
            return report;
        }
    } @finally {
        self.deliveringClient = NO;
    }

    if (match == QPTargetMatchConfirmed) {
        if (expTarget.status == QPTargetIDQueryFailed && nowTarget.status != QPTargetIDQueryFailed) {
            qpRecordActiveTarget(self, client, nowTarget);
        }
        report.state = QPMarkReconcileIntact;
        return report;
    }
    report.state = QPMarkReconcileUnknown;
    report.unverifiedHostMark = YES;
    return report;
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

    QPTargetSnapshot expTarget = QPTargetSnapshotNone();
    BOOL hasExpTarget = qpReadTrackedActiveTarget(self, client, &expTarget);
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
    QPTargetSnapshot postTarget = QPTargetSnapshotNone();
    self.deliveringClient = YES;
    @try {
        QPTargetSnapshot preTarget = QPTargetSnapshotNone();
        if (!qpRPCReadTarget(&guard, &preTarget)) {
            qpClearActiveTarget(self);
            qpCleanAbortedRPC(&guard, exp.hadMarkOnClient, YES, YES);
            return report;
        }
        QPTargetMatchState preMatch = qpCompareTargetOwnership(hasExpTarget, expTarget, preTarget);
        if (preMatch == QPTargetMatchUnverified) {
            report.state = QPMarkReconcileUnknown;
            report.unverifiedHostMark = YES;
            return report;
        }
        if (preMatch == QPTargetMatchSwitched) {
            qpSettleSwitchedTargetForActiveSession(&guard, &report);
            return report;
        }

        ins = inspectHostMarkInSession(&guard, &exp);
        if (ins.state == QPMarkReconcileAborted) {
            qpClearActiveTarget(self);
            qpCleanAbortedRPC(&guard, exp.hadMarkOnClient, YES, YES);
            return report;
        }

        if (!qpRPCReadTarget(&guard, &postTarget)) {
            qpClearActiveTarget(self);
            qpCleanAbortedRPC(&guard, exp.hadMarkOnClient, YES, YES);
            return report;
        }
        if (QPTargetSnapshotChangedBetweenReads(preTarget, postTarget)) {
            if (postTarget.status == QPTargetIDQueryFailed) {
                report.state = QPMarkReconcileUnknown;
                report.unverifiedHostMark = YES;
                return report;
            }
            qpSettleSwitchedTargetForActiveSession(&guard, &report);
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
        if ((!hasExpTarget || expTarget.status == QPTargetIDQueryFailed) && postTarget.status != QPTargetIDQueryFailed) {
            qpRecordActiveTarget(self, client, postTarget);
        }
    } else if (ins.state == QPMarkReconcileGone) {
        qpClearActiveTarget(self);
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
        qpClearUnresolvedTarget(self);
        report.state = QPMarkReconcileGone;
        return report;
    }
    if (self.terminal) {
        [self clearUnresolvedMark];
        qpClearUnresolvedTarget(self);
        report.state = QPMarkReconcileGone;
        return report;
    }

    QPTargetSnapshot expTarget = QPTargetSnapshotNone();
    BOOL hasExpTarget = qpReadTrackedUnresolvedTarget(self, client, &expTarget);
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
        QPTargetSnapshot preTarget = QPTargetSnapshotNone();
        if (!qpRPCReadTarget(&guard, &preTarget)) {
            [self clearUnresolvedMark];
            qpClearUnresolvedTarget(self);
            qpCleanAbortedRPC(&guard, YES, NO, YES);
            return report;
        }
        QPTargetMatchState preMatch = qpCompareTargetOwnership(hasExpTarget, expTarget, preTarget);
        if (preMatch == QPTargetMatchUnverified) {
            report.state = QPMarkReconcileUnknown;
            report.unverifiedHostMark = YES;
            return report;
        }
        if (preMatch == QPTargetMatchSwitched) {
            qpSettleSwitchedTargetForUnresolvedMark(&guard, &report);
            return report;
        }

        ins = inspectHostMarkInSession(&guard, &exp);
        if (ins.state == QPMarkReconcileAborted) {
            [self clearUnresolvedMark];
            qpClearUnresolvedTarget(self);
            qpCleanAbortedRPC(&guard, YES, NO, YES);
            return report;
        }

        QPTargetSnapshot postTarget = QPTargetSnapshotNone();
        if (!qpRPCReadTarget(&guard, &postTarget)) {
            [self clearUnresolvedMark];
            qpClearUnresolvedTarget(self);
            qpCleanAbortedRPC(&guard, YES, NO, YES);
            return report;
        }
        if (QPTargetSnapshotChangedBetweenReads(preTarget, postTarget)) {
            if (postTarget.status == QPTargetIDQueryFailed) {
                report.state = QPMarkReconcileUnknown;
                report.unverifiedHostMark = YES;
                return report;
            }
            qpSettleSwitchedTargetForUnresolvedMark(&guard, &report);
            return report;
        }
    } @finally {
        self.deliveringClient = NO;
    }

    // Only clear the unresolved-mark record once the host confirms the mark is gone (or foreign) and did not shift.
    if (ins.state == QPMarkReconcileGone && !ins.shiftedOwnMark) {
        [self clearUnresolvedMark];
        qpClearUnresolvedTarget(self);
    }
    report.state = ins.state;
    report.orphanHostMark = ins.shiftedOwnMark;
    report.foreignHostMark = ins.foreignHostMark;
    report.unverifiedHostMark = ins.unverifiedHostMark;
    return report;
}

- (QPTargetSnapshot)queryTargetSnapshotInClient:(id<IMKTextInput>)client {
    if (self.deliveringClient || !client || ![self matchesBoundClient:client]) {
        return QPTargetSnapshotFailed();
    }
    QPRPCGuard guard = qpMakeRPCGuard(self, client, self.clientActive);
    QPTargetSnapshot snap = QPTargetSnapshotNone();
    self.deliveringClient = YES;
    @try {
        if (!qpRPCReadTarget(&guard, &snap)) {
            qpCleanAbortedRPC(&guard, NO, YES, YES);
            return QPTargetSnapshotFailed();
        }
    } @finally {
        self.deliveringClient = NO;
    }
    return snap;
}

- (QPHostMarkProbeResult)probeHostMarkInClient:(id<IMKTextInput>)client
                           retryTransientEmpty:(BOOL)retryTransientEmpty {
    QPHostMarkProbeResult res = {
        .state = QPHostMarkProbeAborted,
        .target = QPTargetSnapshotFailed(),
        .targetChangedDuringProbe = NO,
    };
    if (self.deliveringClient || !client || ![self matchesBoundClient:client]) {
        return res;
    }
    QPRPCGuard guard = qpMakeRPCGuard(self, client, self.clientActive);
    QPTargetSnapshot preTarget = QPTargetSnapshotNone();
    QPTargetSnapshot postTarget = QPTargetSnapshotNone();
    self.deliveringClient = YES;
    @try {
        if (!qpRPCReadTarget(&guard, &preTarget)) {
            qpCleanAbortedRPC(&guard, NO, YES, YES);
            return res;
        }
        QPHostMarkEvidence ev = qpProbeHostMark(&guard, retryTransientEmpty, NULL);
        if (ev == QPHostMarkEvidenceAborted) {
            qpCleanAbortedRPC(&guard, NO, YES, YES);
            return res;
        }
        // Re-verify target identity AFTER probing mark state so a mid-probe target switch is never missed.
        if (!qpRPCReadTarget(&guard, &postTarget)) {
            qpCleanAbortedRPC(&guard, NO, YES, YES);
            return res;
        }
        res.targetChangedDuringProbe = QPTargetSnapshotChangedBetweenReads(preTarget, postTarget);
        if (preTarget.status == QPTargetIDQueryFailed || postTarget.status == QPTargetIDQueryFailed) {
            res.target = QPTargetSnapshotFailed();
        } else {
            res.target = qpNormalizedTrackedSnapshot(postTarget);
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
        qpClearUnresolvedTarget(self);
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
    if (self.deliveringClient || !client || !self.clientActive || ![self matchesBoundClient:client]) return;
    QPTargetSnapshot expCtxTarget = QPTargetSnapshotNone();
    BOOL hasCtxTarget = (self.context.length > 0 || self.predicting) &&
                        qpReadTrackedContextTarget(self, client, &expCtxTarget);
    BOOL needCursor = [self needsCursorCheckIn:client];
    if (!hasCtxTarget && !needCursor) return;

    QPRPCGuard guard = qpMakeRPCGuard(self, client, YES);
    self.deliveringClient = YES;
    NSRange cursor = kEmptyRange;
    BOOL targetMismatch = NO;
    @try {
        if (hasCtxTarget) {
            QPTargetSnapshot preTarget = QPTargetSnapshotNone();
            if (!qpRPCReadTarget(&guard, &preTarget)) {
                qpClearContextTarget(self);
                cleanAfterAbort(self, client);
                return;
            }
            if (qpCompareTargetOwnership(YES, expCtxTarget, preTarget) != QPTargetMatchConfirmed) {
                targetMismatch = YES;
            }
        }
        if (!targetMismatch && needCursor) {
            cursor = queryRawSelection(client);
            if (!qpRPCSessionChanged(&guard) && hasCtxTarget) {
                QPTargetSnapshot postTarget = QPTargetSnapshotNone();
                if (!qpRPCReadTarget(&guard, &postTarget)) {
                    qpClearContextTarget(self);
                    cleanAfterAbort(self, client);
                    return;
                }
                if (qpCompareTargetOwnership(YES, expCtxTarget, postTarget) != QPTargetMatchConfirmed) {
                    targetMismatch = YES;
                }
            }
        }
    } @finally {
        self.deliveringClient = NO;
    }
    if (qpRPCSessionChanged(&guard)) {
        qpClearContextTarget(self);
        cleanAfterAbort(self, client);
        return;
    }
    if (targetMismatch) {
        qpClearContextTarget(self);
        [self dismissPrediction];
        [self resetContext];
        return;
    }
    if (!needCursor) return;
    if (cursor.length) {
        qpClearContextTarget(self);
        [self resetContext];
    }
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
        QPTargetSnapshot expTarget = QPTargetSnapshotNone();
        BOOL hasExpTarget = wasMarked && qpReadTrackedActiveTarget(self, client, &expTarget);
        QPTargetSnapshot turnTarget = QPTargetSnapshotNone();
        if (!self.terminal) {
            if (!qpRPCReadTarget(&guard, &turnTarget)) {
                qpClearActiveTarget(self);
                qpCleanAbortedRPC(&guard, wasMarked, NO, NO);
                return NO;
            }
            if (hasExpTarget &&
                qpCompareTargetOwnership(YES, expTarget, turnTarget) != QPTargetMatchConfirmed) {
                qpClearActiveTarget(self);
                [self discardPendingChoices];
                [self clear];
                [self resetClientState];
                return NO;
            }
        }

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
            return recordDeliveredMarkOnSession(&guard, fullMarked, fullSel, turnTarget);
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
                qpClearActiveTarget(self);
                [self clear];
                [self resetClientState];
                return NO;
            }
            if (qpRPCSessionChanged(&guard)) {
                qpClearActiveTarget(self);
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
                    qpClearActiveTarget(self);
                    cleanAfterAbort(self, client);
                    return NO;
                }
                if (QPIsSecureInputActive()) secure = YES;
            }
            flushLearn = self.learning && !self.learning.paused && !secure;
            learn = commit.length && flushLearn;
            smart = fullCommit.length && self.ranker.enabled && !secure;
            applyCommittedContext(self, client, fullCommit, fullLocation, postCursor, smart);
            if (self.context.length > 0 && !self.terminal) {
                qpRecordContextTarget(self, client, hasExpTarget ? expTarget : turnTarget);
            } else {
                qpClearContextTarget(self);
            }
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
            if ([self hasUnresolvedMarkForClient:client]) {
                [self clearUnresolvedMark];
                qpClearUnresolvedTarget(self);
            }
            qpClearActiveTarget(self);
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
                qpClearActiveTarget(self);
                return NO;
            }
            return recordDeliveredMarkOnSession(&guard, fullMarked, fullSel, turnTarget);
        }

        if (wasMarked) {
            @try {
                [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:kEmptyRange];
            } @catch (NSException *exception) {
                qpClearActiveTarget(self);
                [self clear];
                [self resetClientState];
                return NO;
            }
            if ([self hasUnresolvedMarkForClient:client]) {
                [self clearUnresolvedMark];
                qpClearUnresolvedTarget(self);
            }
            qpClearActiveTarget(self);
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
    QPTargetSnapshot expTarget = QPTargetSnapshotNone();
    BOOL hasExpTarget = client && qpReadTrackedActiveTarget(self, client, &expTarget);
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
    qpClearActiveTarget(self);
    [self discardPendingChoices];
    [self clear];
    [self resetClientState];
    if (secure) {
        [self clearUnresolvedMark];
        qpClearUnresolvedTarget(self);
        qpClearContextTarget(self);
        [self purgeIdleState];
    }
    if (!client) return;
    if ([self hasUnresolvedMarkForClient:client]) {
        [self clearUnresolvedMark];
        qpClearUnresolvedTarget(self);
    }
    self.deliveringClient = YES;
    @try {
        QPTargetMatchState targetMatch = QPTargetMatchConfirmed;
        QPTargetSnapshot preTarget = QPTargetSnapshotNone();
        if (hasExpTarget && !isTerminal) {
            if (secure) {
                if ([(id)client respondsToSelector:@selector(uniqueClientIdentifierString)]) {
                    qpReadClientTarget(self, client, NULL, &preTarget);
                    targetMatch = qpCompareTargetOwnership(YES, expTarget, preTarget);
                }
            } else {
                if (!qpRPCReadTarget(&guard, &preTarget)) {
                    if (guard.turnedSecure && !qpRPCSessionChanged(&guard)) {
                        [self clearUnresolvedMark];
                        qpClearUnresolvedTarget(self);
                        qpClearContextTarget(self);
                        [self purgeIdleState];
                        if (ownsMark) retractClientMark(client);
                    }
                    return;
                }
                targetMatch = qpCompareTargetOwnership(YES, expTarget, preTarget);
            }
        }
        if (targetMatch == QPTargetMatchSwitched) {
            qpClearContextTarget(self);
            [self purgeIdleState];
            return;
        }
        if (targetMatch == QPTargetMatchUnverified) {
            [self purgeIdleState];
            if (!secure && ownsMark && expectedText.length) {
                [self recordUnresolvedMarkForClient:client
                                               text:expectedText
                                           location:exp.expectedLoc
                                     fallbackCursor:exp.fallbackCursor
                                        fallbackLen:exp.fallbackLen
                                     rangeSupported:exp.rangeSupported];
                qpRecordUnresolvedTarget(self, client, expTarget);
            }
            return;
        }

        if (secure) {
            if (ownsMark) [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:kEmptyRange];
        } else if (verifyMark && !isTerminal) {
            QPMarkInspection ins = inspectHostMarkInSession(&guard, &exp);
            if (ins.state == QPMarkReconcileAborted) {
                if (guard.turnedSecure && !qpRPCSessionChanged(&guard)) {
                    [self clearUnresolvedMark];
                    qpClearUnresolvedTarget(self);
                    qpClearContextTarget(self);
                    [self purgeIdleState];
                    if (ownsMark) retractClientMark(client);
                }
                return;
            }
            if (hasExpTarget) {
                QPTargetSnapshot postTarget = QPTargetSnapshotNone();
                if (!qpRPCReadTarget(&guard, &postTarget)) {
                    if (guard.turnedSecure && !qpRPCSessionChanged(&guard)) {
                        [self clearUnresolvedMark];
                        qpClearUnresolvedTarget(self);
                        qpClearContextTarget(self);
                        [self purgeIdleState];
                        if (ownsMark) retractClientMark(client);
                    }
                    return;
                }
                if (QPTargetSnapshotChangedBetweenReads(preTarget, postTarget)) {
                    [self purgeIdleState];
                    if (postTarget.status == QPTargetIDQueryFailed && ownsMark && expectedText.length) {
                        [self recordUnresolvedMarkForClient:client
                                                       text:expectedText
                                                   location:exp.expectedLoc
                                             fallbackCursor:exp.fallbackCursor
                                                fallbackLen:exp.fallbackLen
                                             rangeSupported:exp.rangeSupported];
                        qpRecordUnresolvedTarget(self, client, expTarget);
                    }
                    return;
                }
            }
            if (ins.state == QPMarkReconcileIntact) {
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
                    if (hasExpTarget) {
                        qpRecordUnresolvedTarget(self, client, expTarget);
                    }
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
