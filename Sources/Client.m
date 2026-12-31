#import "Client.h"
#import <Carbon/Carbon.h>
#import "InputProbe.h"
#import <objc/runtime.h>
#import <CommonCrypto/CommonHMAC.h>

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
    BOOL expectsBoundClient;
    BOOL turnedSecure;
    QPDeliveryFailure *failure;
} QPRPCGuard;

static inline QPRPCGuard qpMakeRPCGuard(Session *session, id<IMKTextInput> client, BOOL startActive) {
    return (QPRPCGuard){
        .session = session,
        .client = client,
        .startGen = session.clientGeneration,
        .startActive = startActive,
        .expectsBoundClient = YES,
        .turnedSecure = NO,
    };
}

static inline BOOL qpRPCSessionChanged(const QPRPCGuard *g) {
    return g->session.clientGeneration != g->startGen ||
           g->session.clientActive != g->startActive ||
           (g->startActive && [g->session matchesBoundClient:g->client] != g->expectsBoundClient);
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
// - Unprobed: no identifier has repeated yet and fewer than `QPNoncePromoteDistinctThreshold` pairwise-distinct
//   non-empty strings have been observed.
// - Deterministic: at least one non-empty identifier has repeated (`ident` already present in `_seenSet`),
//   proving identifiers denote stateful targets rather than per-call random nonces; 1 RPC per read thereafter.
// - NonceStream: `QPNoncePromoteDistinctThreshold`+ reads produced 100% pairwise-distinct non-empty strings
//   with zero repeats; 1 RPC per read thereafter, and immediately upgrades to Deterministic if any ID ever repeats.
typedef NS_ENUM(NSUInteger, QPClientIDMode) {
    QPClientIDModeUnprobed = 0,
    QPClientIDModeDeterministic,
    QPClientIDModeNonceStream
};

enum {
    QPSeenTargetIDCap = 32,
    QPNoncePromoteDistinctThreshold = 5,
    QPMaxRepeatSettleSamples = 6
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

// This history exists only for one anonymous IMK composition. Compare the
// write-time echoes without keeping the client's strings or a reusable hash.
@interface QPInlineHistory : NSObject
@property(nonatomic, readonly) NSUInteger previousLength;
@property(nonatomic, readonly) BOOL lagging;
@property(nonatomic) NSRange restartRange;
@property(nonatomic) NSUInteger restartGeneration;
- (void)advanceFrom:(NSString *)previous;
- (void)observe:(NSString *)echo expected:(NSString *)expected;
- (BOOL)matches:(NSString *)echo previous:(BOOL)previous;
@end

@implementation QPInlineHistory {
    uint8_t _key[32];
    NSData *_stale, *_previous, *_previousStale;
}
- (instancetype)init {
    if ((self = [super init])) arc4random_buf(_key, sizeof(_key));
    return self;
}
- (NSData *)tag:(NSString *)text {
    if (!text.length || text.length > 256) return nil;
    unichar bytes[256];
    [text getCharacters:bytes range:NSMakeRange(0, text.length)];
    uint8_t tag[32];
    CCHmac(kCCHmacAlgSHA256, _key, sizeof(_key), bytes, text.length * sizeof(unichar), tag);
    return [NSData dataWithBytes:tag length:sizeof(tag)];
}
- (void)advanceFrom:(NSString *)previous {
    _previousLength = previous.length;
    _previous = [self tag:previous];
    _previousStale = _stale;
    _stale = nil;
}
- (void)observe:(NSString *)echo expected:(NSString *)expected {
    if (echo.length <= expected.length && ![echo isEqualToString:expected]) {
        _stale = [self tag:echo];
    }
}
- (BOOL)lagging { return _stale != nil; }
- (BOOL)matches:(NSString *)echo previous:(BOOL)previous {
    NSData *tag = [self tag:echo];
    if (!tag) return NO;
    return previous ? ([_previous isEqual:tag] || [_previousStale isEqual:tag]) : [_stale isEqual:tag];
}
@end

@interface QPMacTargetTracker : NSObject {
@public
    __weak id _calibratedClient;
    QPClientIDMode _idMode;
    NSUInteger _distinctObservations;
    NSMutableArray<NSString *> *_seenRing;
    NSMutableSet<NSString *> *_seenSet;
    NSString *_lastObservedID;
    NSString *_activePostWriteObservedID;
    BOOL _activeWasUnconfirmedNonce;
    QPInlineHistory *_history;
    QPTargetBinding _active;
    QPTargetBinding _unresolved;
    QPTargetBinding _context;
    QPTargetBinding _orphan;
}
@end

@implementation QPMacTargetTracker
- (instancetype)init {
    if ((self = [super init])) {
        _seenRing = [NSMutableArray arrayWithCapacity:QPSeenTargetIDCap];
        _seenSet = [NSMutableSet setWithCapacity:QPSeenTargetIDCap];
    }
    return self;
}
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
           (tr->_idMode == QPClientIDModeNonceStream ||
            (tr->_idMode == QPClientIDModeUnprobed && tr->_distinctObservations >= 3));
}

// Records `ident` in `tr`'s recent-identifier set and returns YES if `ident` has already been seen on this client.
static BOOL qpNoteObservedTargetID(QPMacTargetTracker *tr, NSString *ident) {
    if (!tr || !ident.length) return NO;
    tr->_lastObservedID = [ident copy];
    if ([tr->_seenSet containsObject:ident]) {
        return YES;
    }
    NSString *stored = [ident copy];
    if (tr->_seenRing.count >= QPSeenTargetIDCap) {
        NSString *oldest = tr->_seenRing.firstObject;
        [tr->_seenRing removeObjectAtIndex:0];
        if (oldest) [tr->_seenSet removeObject:oldest];
    }
    [tr->_seenRing addObject:stored];
    [tr->_seenSet addObject:stored];
    ++tr->_distinctObservations;
    return NO;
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

static BOOL qpSettleRepeatingTargetID(QPMacTargetTracker *tr,
                                      id<IMKTextInput> client,
                                      QPRPCGuard *guardOrNull,
                                      NSString *prevIdent,
                                      NSUInteger usedSamples,
                                      BOOL hadSwitch,
                                      QPTargetSnapshot *outSnapshot) {
    NSString *prev = prevIdent;
    BOOL switched = hadSwitch;
    for (NSUInteger sample = usedSamples; sample < QPMaxRepeatSettleSamples; ++sample) {
        NSString *next = nil;
        BOOL threw = NO;
        if (!qpRawReadSingleTargetID(client, guardOrNull, &next, &threw)) {
            if (outSnapshot) *outSnapshot = QPTargetSnapshotFailed();
            return NO;
        }
        if (threw) {
            if (outSnapshot) *outSnapshot = QPTargetSnapshotFailed();
            return YES;
        }
        if (!next.length) {
            if (outSnapshot) {
                *outSnapshot = (QPTargetSnapshot){ .status = QPTargetIDNone, .identifier = nil, .switchedDuringRead = YES };
            }
            return YES;
        }
        qpNoteObservedTargetID(tr, next);
        if ([prev isEqualToString:next]) {
            if (outSnapshot) *outSnapshot = QPTargetSnapshotMakeValue(next, switched);
            return YES;
        }
        switched = YES;
        prev = next;
    }
    // Still actively oscillating after `QPMaxRepeatSettleSamples` reads: treat as unverified mid-switch.
    if (outSnapshot) {
        *outSnapshot = (QPTargetSnapshot){ .status = QPTargetIDQueryFailed, .identifier = nil, .switchedDuringRead = YES };
    }
    return YES;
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
        tr->_distinctObservations = 0;
        tr->_lastObservedID = nil;
        tr->_activeWasUnconfirmedNonce = NO;
        [tr->_seenRing removeAllObjects];
        [tr->_seenSet removeAllObjects];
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
        qpNoteObservedTargetID(tr, ident1);
        if (outSnapshot) *outSnapshot = QPTargetSnapshotMakeValue(ident1, NO);
        return YES;
    }

    BOOL repeated1 = qpNoteObservedTargetID(tr, ident1);
    if (repeated1) {
        if (tr) tr->_idMode = QPClientIDModeDeterministic;
        return qpSettleRepeatingTargetID(tr, client, guardOrNull, ident1, 1, NO, outSnapshot);
    }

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
        if (outSnapshot) {
            *outSnapshot = (QPTargetSnapshot){ .status = QPTargetIDNone, .identifier = nil, .switchedDuringRead = YES };
        }
        return YES;
    }
    BOOL repeated2 = qpNoteObservedTargetID(tr, ident2);
    if ([ident1 isEqualToString:ident2]) {
        if (tr) tr->_idMode = QPClientIDModeDeterministic;
        if (outSnapshot) *outSnapshot = QPTargetSnapshotMakeValue(ident1, NO);
        return YES;
    }
    if (repeated2) {
        if (tr) tr->_idMode = QPClientIDModeDeterministic;
        return qpSettleRepeatingTargetID(tr, client, guardOrNull, ident2, 2, YES, outSnapshot);
    }

    if (tr && (tr->_idMode == QPClientIDModeNonceStream ||
               tr->_distinctObservations >= QPNoncePromoteDistinctThreshold)) {
        // Already observed 5+ 100% pairwise-distinct non-empty strings and `ident1 != ident2` are two more
        // fresh unique values: stay in 2-sample NonceStream mode (self-heals immediately if `a == b` ever occurs).
        tr->_idMode = QPClientIDModeNonceStream;
        return YES;
    }

    // Take a 3rd sample immediately so `window-1 -> window-A == window-A` and `A -> B -> A` both classify
    // as Deterministic on the very first probe rather than ever being confused with a random nonce stream.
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
    BOOL repeated3 = qpNoteObservedTargetID(tr, ident3);
    if ([ident2 isEqualToString:ident3]) {
        if (tr) tr->_idMode = QPClientIDModeDeterministic;
        if (outSnapshot) *outSnapshot = QPTargetSnapshotMakeValue(ident2, YES);
        return YES;
    }
    if (repeated3) {
        // `A -> B -> A`: `ident3` repeated `ident1`, proving a finite multi-target set rather than random nonces!
        if (tr) tr->_idMode = QPClientIDModeDeterministic;
        return qpSettleRepeatingTargetID(tr, client, guardOrNull, ident3, 3, YES, outSnapshot);
    }

    if (tr && tr->_distinctObservations >= QPNoncePromoteDistinctThreshold) {
        tr->_idMode = QPClientIDModeNonceStream;
    }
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
    if (tr) {
        tr->_active = qpEmptyTargetBinding();
        tr->_history = nil;
        tr->_activeWasUnconfirmedNonce = NO;
        tr->_activePostWriteObservedID = nil;
    }
}

static void qpRecordOrphanTarget(Session *session, id<IMKTextInput> client, QPTargetSnapshot snap) {
    if (!session || !client) return;
    QPMacTargetTracker *tr = qpTargetTracker(session, YES);
    qpBindTarget(&tr->_orphan, session.clientGeneration, client, snap);
}

static void qpClearOrphanTarget(Session *session) {
    QPMacTargetTracker *tr = qpTargetTracker(session, NO);
    if (tr) tr->_orphan = qpEmptyTargetBinding();
}

static BOOL qpReadTrackedOrphanTarget(Session *session, id<IMKTextInput> client, QPTargetSnapshot *outSnap) {
    if (outSnap) *outSnap = QPTargetSnapshotNone();
    QPMacTargetTracker *tr = qpTargetTracker(session, NO);
    if (!tr || !tr->_orphan.present || tr->_orphan.generation != session.clientGeneration ||
        tr->_orphan.clientPtr != (__bridge const void *)client) {
        return NO;
    }
    if (outSnap) *outSnap = tr->_orphan.target;
    return YES;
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
    BOOL continuous;
    __unsafe_unretained QPInlineHistory *history;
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

// With a matching echo, a cached insertion point may even be outside the mark.
// A partial nonempty selection still needs the normal text check.
static BOOL selectionCompatibleWithLiveMark(NSRange selection, NSRange mark, NSRange relative) {
    if (selection.location >= NSNotFound || selection.length > NSNotFound - selection.location) return NO;
    if (!selection.length) return YES;
    NSRange expected = NSMakeRange(mark.location + relative.location, relative.length);
    return NSEqualRanges(selection, expected) || NSEqualRanges(selection, mark) ||
           NSMaxRange(selection) <= mark.location || selection.location >= NSMaxRange(mark);
}

// A read is retried at most once and only against the same active range.
static BOOL readMarkedString(QPRPCGuard *g, NSRange mark, BOOL retry,
                             NSString *expected, NSString **outText, NSRange *stableSelection) {
    *outText = nil;
    NSRange selection = kEmptyRange;
    if (stableSelection) *stableSelection = kEmptyRange;
    for (int attempt = 0; attempt < 2; ++attempt) {
        NSAttributedString *sub;
        @try { sub = [g->client attributedSubstringFromRange:mark]; }
        @catch (NSException *exception) {
            QP_COUNT(echoException);
            return !qpRPCAborted(g);
        }
        if (qpRPCAborted(g)) return NO;
        BOOL conflict = expected && sub.length == mark.length && ![sub.string isEqualToString:expected];
        if (!retry || attempt || (sub.length >= mark.length && !conflict)) {
            *outText = sub.string;
            if (stableSelection) *stableSelection = selection;
            return YES;
        }
        // A missing substring is common during an asynchronous edit. Get the
        // caret between two matching ranges, then re-read the text in case
        // the host changed fields during the caret query.
        if (stableSelection && sub.length < mark.length &&
            (!sub.length || [expected hasPrefix:sub.string]) &&
            !qpRPCReadSelection(g, &selection)) return NO;
        NSRange again;
        if (!qpRPCReadMarkedRange(g, &again, NULL)) return NO;
        if (!NSEqualRanges(again, mark)) {
            QP_COUNT(echoRangeChanged);
            return YES;
        }
    }
    return YES;
}

// Only the live writer can recognize its previous update. A defocus, close,
// secure transition or different generation always uses strict reconciliation.
static QPMarkInspection inspectLiveMark(QPRPCGuard *g, const QPMarkExpectation *exp,
                                        NSRange mark, NSString *canonical) {
    QPMarkInspection retry = { .state = QPMarkReconcileUnknown, .unverifiedHostMark = YES };
    QPMarkInspection aborted = { .state = QPMarkReconcileAborted };
    NSRange expected = NSMakeRange(exp->expectedLoc, exp->expectedText.length);
    if (mark.location >= NSNotFound || mark.length > NSNotFound - mark.location) return retry;
    BOOL shifted = !exp->rangeSupported || mark.location != expected.location;
    BOOL previous = !shifted && mark.length == exp->history.previousLength && mark.length < expected.length;
    BOOL compatible = NO, aligned = NO;
    if (previous || shifted || mark.length < canonical.length || exp->history.lagging) {
        NSRange selection, again;
        if (!qpRPCReadSelection(g, &selection) || !qpRPCReadMarkedRange(g, &again, NULL)) return aborted;
        if (!NSEqualRanges(again, mark)) {
            if (!NSEqualRanges(again, expected)) return retry;
            mark = again;
            previous = shifted = NO;
        }
        NSRange relative = g->session.markedClientSelection;
        compatible = selectionCompatibleWithLiveMark(selection, mark, relative);
        aligned = selection.location >= mark.location &&
                  selection.location - mark.location == relative.location &&
                  selection.length == relative.length;
    }
    if (mark.length < canonical.length && !previous) {
        QP_COUNT(shortRange);
        return retry;
    }

    NSString *text;
    NSString *verify = exp->history.lagging ? nil : exp->expectedText;
    BOOL anchored = NSEqualRanges(mark, expected) && exp->rangeSupported;
    NSRange stableSelection = kEmptyRange;
    if (!readMarkedString(g, mark, mark.length == expected.length, verify, &text,
                          anchored ? &stableSelection : NULL)) return aborted;
    BOOL exact = text.length == mark.length && [qpCanonicalMarkString(text) isEqualToString:canonical];
    // A cached echo alone cannot establish a new anchor. When the editor
    // relocates the mark, require its selection to move with the mark too.
    BOOL knownEcho = !exact && compatible && (!shifted || aligned) &&
                     (previous || mark.length == expected.length) &&
                     [exp->history matches:text previous:previous];
    // Only a live, uninterrupted writer can use geometry instead of text.
    // A different nonempty composition, exception or changed range stays
    // unverified, regardless of how many times the user has tried.
    BOOL partial = anchored && text.length < mark.length &&
        (!text.length || [exp->expectedText hasPrefix:text]) &&
        selectionCompatibleWithLiveMark(stableSelection, mark, g->session.markedClientSelection);
    if (partial) QP_COUNT(stablePartial);
    if (!knownEcho && !partial && !(exact && (!shifted || compatible))) {
        if (!text.length) QP_COUNT(missingEcho);
        else if (exact) QP_COUNT(selectionMismatch);
        else if (text.length < mark.length) QP_COUNT(partialConflict);
        else if (text.length > mark.length) QP_COUNT(oversizedEcho);
        else QP_COUNT(otherEcho);
        if (!anchored) QP_COUNT(noAnchor);
        return retry;
    }
    return (QPMarkInspection){ .state = QPMarkReconcileIntact, .resolvedLoc = mark.location };
}

static BOOL checkFallbackSelection(QPRPCGuard *guard, QPTargetMatchState *match);

// Inspect only the active markedRange, never the surrounding document.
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
    if (exp->history && !exp->rangeSupported && ev == QPHostMarkEvidenceEmptyUnverified) {
        // Check the caret between range reads. If a range appears while
        // reading the caret, its text takes precedence over the geometry.
        QPTargetMatchState match = QPTargetMatchUnverified;
        if (exp->fallbackCursor != NSNotFound) {
            match = QPTargetMatchConfirmed;
            if (!checkFallbackSelection(g, &match)) {
                res.state = QPMarkReconcileAborted;
                return res;
            }
        }
        ev = qpProbeHostMark(g, match == QPTargetMatchSwitched, &nowMarked);
        if (ev == QPHostMarkEvidenceEmptyUnverified && match == QPTargetMatchConfirmed) {
            res.state = QPMarkReconcileIntact;
            return res;
        }
        if (ev == QPHostMarkEvidenceConfirmedEmpty && match == QPTargetMatchSwitched) {
            res.state = QPMarkReconcileGone;
            return res;
        }
    }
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
        // A client that previously exposed this mark now positively reports it gone.
        // Never infer this from a single empty range or a failed IPC call.
        if (exp->continuous && exp->rangeSupported && ev == QPHostMarkEvidenceConfirmedEmpty) {
            res.state = QPMarkReconcileGone;
            return res;
        }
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
    BOOL readable = [(id)g->client respondsToSelector:@selector(attributedSubstringFromRange:)];
    if (exp->history && readable && canonExpected.length && nowMarked.length <= expectedLen + 8) {
        return inspectLiveMark(g, exp, nowMarked, canonExpected);
    }
    if (!canonExpected.length || nowMarked.length < canonExpected.length || nowMarked.length > expectedLen + 8) {
        res.foreignHostMark = YES;
        res.state = QPMarkReconcileGone;
        return res;
    }

    if (!readable) {
        if (nowMarked.length != expectedLen) {
            res.foreignHostMark = YES;
            res.state = QPMarkReconcileGone;
        } else if (exp->continuous && nowMarked.location == exp->expectedLoc) {
            res.state = QPMarkReconcileIntact;
            res.resolvedLoc = nowMarked.location;
        } else {
            res.unverifiedHostMark = YES;
        }
        return res;
    }
    NSString *sub;
    BOOL retry = exp->continuous && nowMarked.location == exp->expectedLoc && nowMarked.length == expectedLen;
    if (!readMarkedString(g, nowMarked, retry, nil, &sub, NULL)) {
        res.state = QPMarkReconcileAborted;
        return res;
    }
    if (sub && sub.length < nowMarked.length) {
        // A partial response proves neither ownership nor a different editor.
        res.unverifiedHostMark = YES;
        return res;
    }
    if (!sub) {
        if (nowMarked.length != expectedLen) {
            res.foreignHostMark = YES;
            res.state = QPMarkReconcileGone;
        } else {
            res.unverifiedHostMark = YES;
        }
        return res;
    }
    if (![sub isEqualToString:exp->expectedText] &&
        ![qpCanonicalMarkString(sub) isEqualToString:canonExpected]) {
        // An inconsistent snapshot on an uninterrupted key is not proof of
        // another editor. Retain the composition and recheck on the next key.
        if (retry) {
            res.unverifiedHostMark = YES;
            return res;
        }
        // Do not overwrite or retract another editor's marked text.
        res.foreignHostMark = YES;
        res.state = QPMarkReconcileGone;
        return res;
    }

    BOOL locMatches = NO;
    if (exp->expectedLoc != NSNotFound) {
        locMatches = nowMarked.location == exp->expectedLoc;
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
    if (session.terminal) return YES;
    QPMacTargetTracker *tracker = qpTargetTracker(session, NO);
    QPInlineHistory *history = tracker ? tracker->_history : nil;
    BOOL located = session.markedClientLocation != NSNotFound && session.markedClientRangeSupported;
    if (located && !history) return YES;
    NSRange mr = kEmptyRange;
    BOOL threw = NO;
    if (!qpRPCReadMarkedRange(g, &mr, &threw) ||
        (history && !history.previousLength && !located && !threw &&
         isEmptyMarkedRange(mr) && !qpRPCReadMarkedRange(g, &mr, NULL))) {
        qpCleanAbortedRPC(g, YES, NO, YES);
        return NO;
    }
    if (mr.length > 0 && mr.location != NSNotFound && !isUnavailableMarkedRange(mr)) {
        if (located && session.markedClientLocation != mr.location) return YES;
        session.markedClientLocation = mr.location;
        session.markedClientRangeSupported = YES;
        if (history && mr.length == fullMarkedLen) {
            NSString *echo;
            if (!readMarkedString(g, mr, NO, nil, &echo, NULL)) {
                qpCleanAbortedRPC(g, YES, NO, YES);
                return NO;
            }
            [history observe:echo expected:session.markedClientText];
        }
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

// Some IMK clients report only a selection. resolveMarkedLocationIfNeeded
// distinguishes a caret pinned to the start from one advancing with the mark.
static BOOL selectionFitsMark(Session *s, NSRange selection) {
    if (selection.location == NSNotFound || selection.length > s.markedClientSelection.length) return NO;
    NSUInteger start = s.markedClientLocation;
    if (start == NSNotFound || start == s.markedClientFallbackCursor)
        return selection.location == s.markedClientFallbackCursor;
    return selection.location == start + s.markedClientText.length ||
           selection.location == start + s.markedClientSelection.location;
}

static BOOL checkFallbackSelection(QPRPCGuard *guard, QPTargetMatchState *match) {
    NSRange first, second;
    if (!qpRPCReadSelection(guard, &first)) return NO;
    if (selectionFitsMark(guard->session, first)) return YES;
    // A web process can lag one keystroke. Only a stable, readable change
    // establishes movement. An IPC failure never authorizes a replacement.
    if (!qpRPCReadSelection(guard, &second)) return NO;
    if (!selectionFitsMark(guard->session, second))
        *match = second.location != NSNotFound && NSEqualRanges(first, second)
            ? QPTargetMatchSwitched : QPTargetMatchUnverified;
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

// Only a first, reversible preedit can be attempted again. An insert may
// already have reached the document even when its reply never arrived.
static BOOL canRetryInitialMark(QPRPCGuard *g, QPTargetSnapshot original) {
    Session *s = g->session;
    if (s.clientMarked || s.inlinePrefix.length || s.commit.length || s.raw.length != 1 ||
        ![s isBoundToClient:g->client] || qpRPCAborted(g)) return NO;
    if (qpProbeHostMark(g, YES, NULL) != QPHostMarkEvidenceConfirmedEmpty) return NO;
    NSRange selection = kEmptyRange;
    if (!qpRPCReadSelection(g, &selection) || selection.location == NSNotFound || selection.length) return NO;
    QPTargetSnapshot current = QPTargetSnapshotNone();
    if (!qpRPCReadTarget(g, &current) || qpRPCAborted(g)) return NO;
    return QPTargetSnapshotConfirmsSame(original, current) ||
           (original.status == QPTargetIDNone && current.status == QPTargetIDNone &&
            !original.switchedDuringRead && !current.switchedDuringRead &&
            qpIsEphemeralIMKSessionClient(s, g->client));
}

static BOOL writeInlineMarkToClient(QPRPCGuard *g,
                                    QPTargetSnapshot target,
                                    NSString *prefix,
                                    NSString *pending,
                                    NSRange subSel,
                                    NSString **outFullMarked,
                                    NSRange *outFullSel) {
    NSString *fullMarked = prefix.length ? [prefix stringByAppendingString:pending] : pending;
    NSRange fullSel = NSMakeRange(prefix.length + subSel.location, subSel.length);
    if (outFullMarked) *outFullMarked = fullMarked;
    if (outFullSel) *outFullSel = fullSel;
    NSAttributedString *mark = markedPreedit(prefix, pending, subSel);
    for (int attempt = 0; attempt < 2; ++attempt) {
        @try {
            [g->client setMarkedText:mark selectionRange:fullSel replacementRange:kEmptyRange];
            QP_COUNT(markReturned);
            break;
        } @catch (NSException *exception) {
            if (!attempt && canRetryInitialMark(g,target)) continue;
            if (g->failure) *g->failure = QPDeliveryWriteUncertain;
            cleanAfterAbort(g->session,g->client);
            return NO;
        }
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

static BOOL qpAbortDeliveryOnTargetSwitch(QPRPCGuard *g) {
    Session *s = g->session;
    QPHostMarkEvidence ev = qpProbeHostMark(g, YES, NULL);
    qpClearActiveTarget(s);
    if (ev == QPHostMarkEvidenceAborted) {
        qpCleanAbortedRPC(g, NO, YES, YES);
        return NO;
    }
    if (g->failure) *g->failure = qpEvidenceConfirmsNoForeignMark(ev)
        ? QPDeliveryTargetChanged : QPDeliveryForeignMark;
    [s discardPendingChoices];
    [s clear];
    [s resetClientState];
    [s purgeIdleState];
    return NO;
}

static void qpRetractMarkIfSameTarget(Session *session,
                                      id<IMKTextInput> client,
                                      BOOL hasExpTarget,
                                      QPTargetSnapshot expTarget) {
    if (!client) return;
    if (hasExpTarget && !session.terminal &&
        [(id)client respondsToSelector:@selector(uniqueClientIdentifierString)]) {
        QPTargetSnapshot nowTarget = QPTargetSnapshotNone();
        qpReadClientTarget(session, client, NULL, &nowTarget);
        if (qpCompareTargetOwnership(YES, expTarget, nowTarget) != QPTargetMatchConfirmed) {
            return;
        }
    }
    retractClientMark(client);
}

// Mandatory gate executed immediately before any `insertText:` or `setMarkedText:` whenever an intermediate
// read RPC (such as `markedRange`) ran after `deliverTo:`'s initial target check. Guarantees zero intervening
// host RPCs between target ownership confirmation and document mutation.
static BOOL qpVerifyPreMutationTarget(QPRPCGuard *g,
                                      BOOL allowCommitUnderSecure,
                                      BOOL wasMarked,
                                      BOOL hasExpTarget,
                                      QPTargetSnapshot expTarget,
                                      QPTargetSnapshot turnTarget,
                                      QPTargetSnapshot *outVerifiedTarget) {
    Session *s = g->session;
    if (qpRPCSessionChanged(g)) {
        qpClearActiveTarget(s);
        cleanAfterAbort(s, g->client);
        return NO;
    }
    if (s.terminal) {
        if (outVerifiedTarget) *outVerifiedTarget = turnTarget;
        return YES;
    }
    QPTargetSnapshot postQueryTarget = QPTargetSnapshotNone();
    qpReadClientTarget(s, g->client, NULL, &postQueryTarget);
    if (qpRPCSessionChanged(g)) {
        qpClearActiveTarget(s);
        cleanAfterAbort(s, g->client);
        return NO;
    }
    if (!allowCommitUnderSecure && QPIsSecureInputActive()) {
        g->turnedSecure = YES;
        qpClearActiveTarget(s);
        [s clearUnresolvedMark];
        qpClearUnresolvedTarget(s);
        qpClearContextTarget(s);
        [s discardPendingChoices];
        [s clear];
        [s resetClientState];
        [s purgeIdleState];
        if (wasMarked) qpRetractMarkIfSameTarget(s, g->client, hasExpTarget, expTarget);
        return NO;
    }
    QPTargetSnapshot baseline = qpNormalizedTrackedSnapshot(turnTarget);
    BOOL changedVsTurn = QPTargetSnapshotChangedBetweenReads(baseline, postQueryTarget);
    BOOL mismatchVsExp = hasExpTarget &&
                         (qpCompareTargetOwnership(YES, expTarget, postQueryTarget) != QPTargetMatchConfirmed);
    if (changedVsTurn || mismatchVsExp) {
        return qpAbortDeliveryOnTargetSwitch(g);
    }
    if (outVerifiedTarget) *outVerifiedTarget = postQueryTarget;
    return YES;
}

// Evaluates target ownership against `expTarget`, and cleanly promotes an unconfirmed-nonce active binding
// once the client self-heals to a deterministic target ID on the same target holding our intact inline mark.
static BOOL qpMatchOrPromoteActiveTarget(QPRPCGuard *g,
                                         QPTargetSnapshot expTarget,
                                         QPTargetSnapshot nowTarget,
                                         QPTargetMatchState *outMatch,
                                         QPTargetSnapshot *outResolvedTarget) {
    Session *s = g->session;
    if (outResolvedTarget) *outResolvedTarget = nowTarget;
    QPMacTargetTracker *tr = qpTargetTracker(s, NO);
    if (tr && tr->_activeWasUnconfirmedNonce && !nowTarget.switchedDuringRead &&
        nowTarget.status == QPTargetIDValue && nowTarget.identifier.length > 0 &&
        tr->_activePostWriteObservedID.length > 0 &&
        [nowTarget.identifier isEqualToString:tr->_activePostWriteObservedID]) {
        NSString *expectedText = [s.markedClientText copy];
        QPMarkExpectation exp = {
            .expectedText = expectedText,
            .expectedLoc = s.markedClientLocation,
            .expectedSelLen = s.markedClientSelection.length,
            .fallbackCursor = s.markedClientFallbackCursor,
            .fallbackLen = s.markedClientFallbackLen,
            .rangeSupported = s.markedClientRangeSupported,
            .hadMarkOnClient = [s ownsMarkInClient:g->client],
            .allowCaretOutsideAsGone = YES,
        };
        QPMarkInspection ins = inspectHostMarkInSession(g, &exp);
        if (ins.state == QPMarkReconcileAborted) {
            return NO;
        }
        QPTargetSnapshot postTarget = QPTargetSnapshotNone();
        if (!qpRPCReadTarget(g, &postTarget)) {
            return NO;
        }
        if (ins.state == QPMarkReconcileIntact && QPTargetSnapshotConfirmsSame(nowTarget, postTarget)) {
            qpRecordActiveTarget(s, g->client, postTarget);
            tr->_activeWasUnconfirmedNonce = NO;
            if (outResolvedTarget) *outResolvedTarget = postTarget;
            if (outMatch) *outMatch = QPTargetMatchConfirmed;
            return YES;
        }
        if (outMatch) *outMatch = QPTargetMatchSwitched;
        return YES;
    }
    if (outMatch) *outMatch = qpCompareTargetOwnership(YES, expTarget, nowTarget);
    return YES;
}

static BOOL recordDeliveredMarkOnSession(QPRPCGuard *g,
                                         NSString *fullMarked,
                                         NSRange fullSel,
                                         QPTargetSnapshot targetSnap) {
    Session *s = g->session;
    BOOL hadTrackedTarget = qpReadTrackedActiveTarget(s, g->client, NULL);
    QPMacTargetTracker *tr = qpTargetTracker(s, YES);
    if (!hadTrackedTarget && tr->_calibratedClient == (id)g->client &&
        targetSnap.status == QPTargetIDNone && tr->_distinctObservations > 0 &&
        tr->_idMode != QPClientIDModeDeterministic) {
        // Capture one post-write sample on Key 1 so multi-step initial target switches (even 5+ distinct IDs)
        // record the exact post-write target identifier while true nonce streams stay O(1) on Keys 2..N.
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
    if (!hadTrackedTarget) {
        BOOL anonymous = targetSnap.status == QPTargetIDNone && qpIsAppleEphemeralIMKClient(g->client) &&
                         [(id)g->client respondsToSelector:@selector(attributedSubstringFromRange:)];
        tr->_history = anonymous ? [QPInlineHistory new] : nil;
    } else {
        [tr->_history advanceFrom:s.markedClientText];
    }
    s.clientMarked = YES;
    [s recordMarkOwner:g->client];
    s.markedClientText = fullMarked;
    s.markedClientSelection = fullSel;
    if (!hadTrackedTarget) {
        qpRecordActiveTarget(s, g->client, targetSnap);
        BOOL unconfirmed = targetSnap.status == QPTargetIDNone && tr->_calibratedClient == (id)g->client &&
                           tr->_distinctObservations > 0 && tr->_idMode != QPClientIDModeDeterministic;
        tr->_activeWasUnconfirmedNonce = unconfirmed;
        tr->_activePostWriteObservedID = unconfirmed ? [tr->_lastObservedID copy] : nil;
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
    qpClearOrphanTarget(self);
}

- (void)calibrateTargetIDForClient:(id<IMKTextInput>)client {
    if (self.deliveringClient || !client || QPIsSecureInputActive() ||
        ![(id)client respondsToSelector:@selector(uniqueClientIdentifierString)] ||
        qpIsAppleEphemeralIMKClient(client)) {
        return;
    }
    QPMacTargetTracker *tr = qpTargetTracker(self, YES);
    if (tr->_calibratedClient == (id)client &&
        (tr->_idMode == QPClientIDModeDeterministic || tr->_idMode == QPClientIDModeNonceStream)) {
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

- (QPMarkReconcileResult)verifyActiveTargetInClient:(id<IMKTextInput>)client uninterrupted:(BOOL)uninterrupted {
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
    if (expTarget.status == QPTargetIDNone &&
        qpIsEphemeralIMKSessionClient(self, client)) {
        QPMacTargetTracker *tracker = qpTargetTracker(self, NO);
        QPInlineHistory *history = uninterrupted && tracker && tracker->_active.generation == self.clientGeneration
            ? tracker->_history : nil;
        if (self.markedClientRangeSupported || history)
            return [self reconcileMarkInClient:client continuous:YES history:history];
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
        if (!qpMatchOrPromoteActiveTarget(&guard, expTarget, nowTarget, &match, &nowTarget)) {
            qpClearActiveTarget(self);
            qpCleanAbortedRPC(&guard, [self ownsMarkInClient:client], YES, YES);
            return report;
        }
        if (match == QPTargetMatchConfirmed && expTarget.status == QPTargetIDNone &&
            !self.markedClientRangeSupported && self.markedClientFallbackCursor != NSNotFound &&
            qpIsEphemeralIMKSessionClient(self, client)) {
            if (!checkFallbackSelection(&guard, &match)) {
                qpCleanAbortedRPC(&guard, YES, YES, YES);
                return report;
            }
            if (match == QPTargetMatchUnverified) {
                report.state = QPMarkReconcileRetryActive;
                return report;
            }
        }
        if (match == QPTargetMatchSwitched) {
            QP_COUNT(targetSwitched);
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
    return [self reconcileMarkInClient:client continuous:NO history:nil];
}

- (QPMarkReconcileResult)reconcileMarkInClient:(id<IMKTextInput>)client continuous:(BOOL)continuous
                              history:(QPInlineHistory *)history {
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
        .continuous = continuous,
        .history = history,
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
        QPTargetMatchState preMatch = QPTargetMatchConfirmed;
        if (hasExpTarget) {
            if (!qpMatchOrPromoteActiveTarget(&guard, expTarget, preTarget, &preMatch, &preTarget)) {
                qpClearActiveTarget(self);
                qpCleanAbortedRPC(&guard, exp.hadMarkOnClient, YES, YES);
                return report;
            }
            qpReadTrackedActiveTarget(self, client, &expTarget);
        }
        if (preMatch == QPTargetMatchUnverified) {
            report.state = QPMarkReconcileUnknown;
            report.unverifiedHostMark = YES;
            return report;
        }
        if (preMatch == QPTargetMatchSwitched) {
            QP_COUNT(targetSwitched);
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
            QP_COUNT(targetSwitched);
            qpSettleSwitchedTargetForActiveSession(&guard, &report);
            return report;
        }
    } @finally {
        self.deliveringClient = NO;
    }

    // Both target reads agreed. A failed mark probe during continuous input
    // must not enter post-blur recovery, which can start a new composition.
    report.state = continuous && ins.state == QPMarkReconcileUnknown
        ? QPMarkReconcileRetryActive : ins.state;
    report.foreignHostMark = ins.foreignHostMark;
    report.unverifiedHostMark = ins.unverifiedHostMark;

    if (ins.state == QPMarkReconcileIntact) {
        if (ins.resolvedLoc != NSNotFound) self.markedClientRangeSupported = YES;
        if ((history || self.markedClientLocation == NSNotFound) && ins.resolvedLoc != NSNotFound) {
            self.markedClientLocation = ins.resolvedLoc;
        }
        if ((!hasExpTarget || expTarget.status == QPTargetIDQueryFailed) && postTarget.status != QPTargetIDQueryFailed) {
            qpRecordActiveTarget(self, client, postTarget);
        }
    } else if (ins.state == QPMarkReconcileGone) {
        if (ins.shiftedOwnMark) {
            qpRecordOrphanTarget(self, client, postTarget);
        } else {
            qpClearOrphanTarget(self);
        }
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
        QPTargetMatchState preMatch = QPTargetMatchConfirmed;
        if (hasExpTarget) {
            if (!qpMatchOrPromoteActiveTarget(&guard, expTarget, preTarget, &preMatch, &preTarget)) {
                qpClearActiveTarget(self);
                qpCleanAbortedRPC(&guard, exp.hadMarkOnClient, YES, YES);
                return report;
            }
            qpReadTrackedActiveTarget(self, client, &expTarget);
        }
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
        qpClearOrphanTarget(self);
    } else if (ins.shiftedOwnMark && hasExpTarget) {
        qpRecordOrphanTarget(self, client, expTarget);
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

// An unsolicited key from another client is not an activation. Check
// emptiness without retiring the writer or changing its target calibration.
- (BOOL)canStartInUnboundClient:(id<IMKTextInput>)client {
    if (!client || self.deliveringClient || [self matchesBoundClient:client] ||
        self.hasActiveComposition || self.unresolvedMarkText.length || QPIsSecureInputActive()) return NO;
    QPRPCGuard guard = qpMakeRPCGuard(self, client, self.clientActive);
    guard.expectsBoundClient = NO;
    self.deliveringClient = YES;
    @try {
        QPHostMarkEvidence evidence = qpProbeHostMark(&guard, YES, NULL);
        return evidence == QPHostMarkEvidenceConfirmedEmpty ||
               evidence == QPHostMarkEvidenceUnavailableConfirmedEmpty;
    } @finally {
        self.deliveringClient = NO;
    }
}

// A click invalidates candidates and context immediately. Keep only proof
// of the last write for the next fresh letter, never for a commit or delete.
- (QPInlineHistory *)detachInlineHistoryForClient:(id<IMKTextInput>)client {
    QPMacTargetTracker *tracker = qpTargetTracker(self, NO);
    if (!tracker || !tracker->_history || tracker->_active.generation != self.clientGeneration ||
        ![self isBoundToClient:client] || ![self ownsMarkInClient:client] ||
        !self.markedClientRangeSupported || self.markedClientLocation == NSNotFound) return nil;
    QPInlineHistory *history = tracker->_history;
    tracker->_history = nil;
    history.restartRange = NSMakeRange(self.markedClientLocation, self.markedClientText.length);
    history.restartGeneration = self.clientGeneration;
    [history advanceFrom:self.markedClientText];
    return history;
}

- (QPHostMarkProbeResult)probeHostMarkInClient:(id<IMKTextInput>)client
                               restartingWith:(QPInlineHistory *)history {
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
        NSRange mark;
        QPHostMarkEvidence ev = qpProbeHostMark(&guard, YES, &mark);
        BOOL restartable = NO;
        if (history && history.restartGeneration == self.clientGeneration &&
            ev == QPHostMarkEvidencePresentRange && NSEqualRanges(history.restartRange, mark)) {
            NSString *text;
            NSRange again;
            if (!readMarkedString(&guard, mark, YES, nil, &text, NULL) ||
                !qpRPCReadMarkedRange(&guard, &again, NULL)) ev = QPHostMarkEvidenceAborted;
            else if (!text || !NSEqualRanges(mark, again)) ev = QPHostMarkEvidenceQueryFailed;
            else restartable = [history matches:text previous:YES];
        }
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
                res.state = restartable ? QPHostMarkProbeRestartable : QPHostMarkProbePresent;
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
    QPTargetSnapshot expOrphanTarget = QPTargetSnapshotNone();
    BOOL hasExpOrphan = qpReadTrackedOrphanTarget(self, client, &expOrphanTarget);
    if (!hasExpOrphan && [self hasUnresolvedMarkForClient:client]) {
        hasExpOrphan = qpReadTrackedUnresolvedTarget(self, client, &expOrphanTarget);
    }
    QPRPCGuard guard = qpMakeRPCGuard(self, client, YES);
    self.deliveringClient = YES;
    BOOL ok = NO;
    @try {
        if (hasExpOrphan && !self.terminal) {
            QPTargetSnapshot nowTarget = QPTargetSnapshotNone();
            if (!qpRPCReadTarget(&guard, &nowTarget)) {
                qpClearOrphanTarget(self);
                cleanAfterAbort(self, client);
                return NO;
            }
            if (qpCompareTargetOwnership(YES, expOrphanTarget, nowTarget) != QPTargetMatchConfirmed) {
                qpClearOrphanTarget(self);
                return NO;
            }
        }
        ok = retractClientMark(client);
        if (qpRPCSessionChanged(&guard)) {
            qpClearOrphanTarget(self);
            cleanAfterAbort(self, client);
            return NO;
        }
    } @finally {
        self.deliveringClient = NO;
    }
    qpClearOrphanTarget(self);
    if (ok && [self hasUnresolvedMarkForClient:client]) {
        [self clearUnresolvedMark];
        qpClearUnresolvedTarget(self);
    }
    return ok;
}

- (BOOL)shouldLocateBeforeMarkInClient:(id<IMKTextInput>)client {
    // Some IMK clients end the inline session while calculating its geometry.
    // At index zero with no mark, IMK returns the current selection instead.
    return !self.terminal && !self.clientMarked && !self.commit.length && self.items.count &&
           self.preedit.length && qpIsAppleEphemeralIMKClient(client);
}

- (BOOL)needsClickGuardInClient:(id<IMKTextInput>)client {
    if (self.terminal || ![self ownsMarkInClient:client]) return NO;
    QPTargetSnapshot target;
    if (!qpReadTrackedActiveTarget(self, client, &target) || target.status != QPTargetIDNone) return NO;
    QPMacTargetTracker *tracker = qpTargetTracker(self, NO);
    return !self.markedClientRangeSupported || (tracker && tracker->_history != nil);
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
    BOOL hasCtxTarget = (self.context.length > 0 || self.predicting || self.spacingClass) &&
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
    return [self deliverTo:client failure:NULL];
}

- (BOOL)deliverTo:(id<IMKTextInput>)client failure:(QPDeliveryFailure *)failure {
    if (failure) *failure = QPDeliveryInterrupted;
    if (self.deliveringClient || !client || !self.clientActive || ![self matchesBoundClient:client]) return NO;
    QPRPCGuard guard = qpMakeRPCGuard(self, client, YES);
    guard.failure = failure;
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
                if (guard.turnedSecure && !qpRPCSessionChanged(&guard)) {
                    [self clearUnresolvedMark];
                    qpClearUnresolvedTarget(self);
                    qpClearContextTarget(self);
                    [self discardPendingChoices];
                    [self clear];
                    [self resetClientState];
                    [self purgeIdleState];
                    if (wasMarked) qpRetractMarkIfSameTarget(self, client, hasExpTarget, expTarget);
                } else {
                    cleanAfterAbort(self, client);
                }
                return NO;
            }
            if (!hasExpTarget && turnTarget.status == QPTargetIDQueryFailed && turnTarget.switchedDuringRead) {
                [self discardPendingChoices];
                [self clear];
                [self resetClientState];
                return NO;
            }
            if (hasExpTarget) {
                QPTargetMatchState turnMatch = QPTargetMatchConfirmed;
                if (!qpMatchOrPromoteActiveTarget(&guard, expTarget, turnTarget, &turnMatch, &turnTarget)) {
                    qpClearActiveTarget(self);
                    qpCleanAbortedRPC(&guard, wasMarked, NO, NO);
                    return NO;
                }
                qpReadTrackedActiveTarget(self, client, &expTarget);
                if (turnMatch != QPTargetMatchConfirmed) {
                    return qpAbortDeliveryOnTargetSwitch(&guard);
                }
            }
        }

        // Keep partial selections inside one continuous inline marked string so web
        // editors never receive insertText: and setMarkedText: on the same keystroke.
        if (commit.length && pending.length) {
            BOOL secure = QPIsSecureInputActive();
            BOOL learn = self.learning && !self.learning.paused && !secure;
            NSUInteger location = NSNotFound;
            BOOL didQueryMarkedRange = (wasMarked && learn);
            if (didQueryMarkedRange) {
                NSRange marked = kEmptyRange;
                @try { marked = client.markedRange; }
                @catch (NSException *exception) {}
                if (marked.length && !isUnavailableMarkedRange(marked) && marked.location < NSNotFound - oldPrefix.length) {
                    location = marked.location + oldPrefix.length;
                }
            }
            if (didQueryMarkedRange) {
                if (!qpVerifyPreMutationTarget(&guard, NO, wasMarked, hasExpTarget, expTarget, turnTarget, &turnTarget)) {
                    return NO;
                }
            } else if (qpRPCSessionChanged(&guard)) {
                cleanAfterAbort(self, client);
                return NO;
            }
            if (QPIsSecureInputActive()) {
                qpClearActiveTarget(self);
                [self clearUnresolvedMark];
                qpClearUnresolvedTarget(self);
                qpClearContextTarget(self);
                [self discardPendingChoices];
                [self clear];
                [self resetClientState];
                [self purgeIdleState];
                if (wasMarked) qpRetractMarkIfSameTarget(self, client, hasExpTarget, expTarget);
                return NO;
            }
            NSString *nextPrefix = [oldPrefix stringByAppendingString:commit];
            NSString *fullMarked = nil;
            NSRange fullSel = NSMakeRange(0, 0);
            if (!writeInlineMarkToClient(&guard, turnTarget, nextPrefix, pending, self.preeditSelection, &fullMarked, &fullSel)) {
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
            NSInteger spacing = secure ? 0 : [self spacingForText:fullCommit];
            BOOL didQueryMarkedRange = (wasMarked && (learn || spacing || (pureChineseCommit && !self.terminal)));
            if (didQueryMarkedRange) {
                NSRange marked = kEmptyRange;
                @try { marked = client.markedRange; }
                @catch (NSException *exception) {}
                if (marked.length && !isUnavailableMarkedRange(marked) && marked.location < NSNotFound - oldPrefix.length) {
                    fullLocation = marked.location;
                    segLocation = marked.location + oldPrefix.length;
                }
            }
            if (didQueryMarkedRange) {
                if (!qpVerifyPreMutationTarget(&guard, YES, wasMarked, hasExpTarget, expTarget, turnTarget, &turnTarget)) {
                    return NO;
                }
            } else if (qpRPCSessionChanged(&guard)) {
                cleanAfterAbort(self, client);
                return NO;
            }
            if (QPIsSecureInputActive()) secure = YES;
            if (!secure && spacing && self.spacingClass && spacing != self.spacingClass &&
                fullLocation != NSNotFound) {
                [self checkCursor:fullLocation];
                if (self.spacingClass) {
                    fullCommit = [@" " stringByAppendingString:fullCommit];
                    if (segLocation < NSNotFound) ++segLocation;
                }
            }
            @try {
                [client insertText:fullCommit replacementRange:kEmptyRange];
                QP_COUNT(insertReturned);
            } @catch (NSException *exception) {
                if (failure) *failure = QPDeliveryWriteUncertain;
                qpClearActiveTarget(self);
                cleanAfterAbort(self,client);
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
            // SQLite transactions, and re-verify session generation, target identity, and secure input upon return.
            NSRange postCursor = kEmptyRange;
            BOOL postTargetValid = YES;
            if (pureChineseCommit && (self.terminal || fullLocation == NSNotFound)) {
                postCursor = queryRawSelection(client);
                if (qpRPCSessionChanged(&guard)) {
                    qpClearActiveTarget(self);
                    cleanAfterAbort(self, client);
                    return NO;
                }
                if (QPIsSecureInputActive()) secure = YES;
                if (!secure && !self.terminal) {
                    QPTargetSnapshot postInsertTarget = QPTargetSnapshotNone();
                    qpReadClientTarget(self, client, NULL, &postInsertTarget);
                    if (qpRPCSessionChanged(&guard)) {
                        qpClearActiveTarget(self);
                        cleanAfterAbort(self, client);
                        return NO;
                    }
                    if (QPIsSecureInputActive()) secure = YES;
                    QPTargetSnapshot commitOwner = qpNormalizedTrackedSnapshot(hasExpTarget ? expTarget : turnTarget);
                    if (QPTargetSnapshotChangedBetweenReads(commitOwner, postInsertTarget)) {
                        postTargetValid = NO;
                    }
                }
            }
            flushLearn = self.learning && !self.learning.paused && !secure;
            learn = commit.length && flushLearn;
            smart = fullCommit.length && self.ranker.enabled && !secure && postTargetValid;
            applyCommittedContext(self, client, fullCommit, fullLocation, postCursor, smart);
            if (!secure && postTargetValid && spacing && fullLocation < NSNotFound - fullCommit.length)
                [self recordSpacing:spacing endingAt:fullLocation+fullCommit.length];
            if ((self.context.length > 0 || self.spacingClass) && !self.terminal && postTargetValid) {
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
            if (!writeInlineMarkToClient(&guard, turnTarget, oldPrefix, pending, subSel, NULL, NULL)) {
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
    BOOL anonymous = hasExpTarget && expTarget.status == QPTargetIDNone && ownsMark && !self.terminal &&
                     (qpIsEphemeralIMKSessionClient(self, client) ||
                      (!self.markedClientRangeSupported && self.markedClientFallbackCursor == NSNotFound));
    BOOL continuous = !verifyMark && anonymous && self.markedClientRangeSupported;
    if (anonymous) verifyMark = YES;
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
        .continuous = continuous,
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
        if (!isTerminal && (hasExpTarget || verifyMark)) {
            if (secure) {
                if ([(id)client respondsToSelector:@selector(uniqueClientIdentifierString)]) {
                    qpReadClientTarget(self, client, NULL, &preTarget);
                    if (hasExpTarget) {
                        targetMatch = qpCompareTargetOwnership(YES, expTarget, preTarget);
                    }
                }
            } else {
                if (!qpRPCReadTarget(&guard, &preTarget)) {
                    if (guard.turnedSecure && !qpRPCSessionChanged(&guard)) {
                        [self clearUnresolvedMark];
                        qpClearUnresolvedTarget(self);
                        qpClearContextTarget(self);
                        [self purgeIdleState];
                        if (ownsMark) qpRetractMarkIfSameTarget(self, client, hasExpTarget, expTarget);
                    }
                    return;
                }
                if (hasExpTarget) {
                    targetMatch = qpCompareTargetOwnership(YES, expTarget, preTarget);
                }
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
                    if (ownsMark) qpRetractMarkIfSameTarget(self, client, hasExpTarget, expTarget);
                }
                return;
            }
            QPTargetSnapshot postTarget = QPTargetSnapshotNone();
            if (!qpRPCReadTarget(&guard, &postTarget)) {
                if (guard.turnedSecure && !qpRPCSessionChanged(&guard)) {
                    [self clearUnresolvedMark];
                    qpClearUnresolvedTarget(self);
                    qpClearContextTarget(self);
                    [self purgeIdleState];
                    if (ownsMark) qpRetractMarkIfSameTarget(self, client, hasExpTarget, expTarget);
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
                    if (hasExpTarget) qpRecordUnresolvedTarget(self, client, expTarget);
                }
                return;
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
