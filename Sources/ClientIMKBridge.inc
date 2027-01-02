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

static inline BOOL isPureChineseText(NSString *text) {
    return QPStringIsHan(text, 0);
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
@property(nonatomic, readonly) BOOL everLagged;
@property(nonatomic) NSRange restartRange;
@property(nonatomic) NSUInteger restartGeneration;
- (void)advanceFrom:(NSString *)previous;
- (void)observe:(NSString *)echo expected:(NSString *)expected;
- (BOOL)matches:(NSString *)echo previous:(BOOL)previous;
- (BOOL)matchesPreviousWrite:(NSString *)echo;
@end

@implementation QPInlineHistory {
    uint8_t _key[32];
    NSData *_stale, *_previous, *_previousStale;
    BOOL _everLagged;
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
        // An absent echo predicts lag, but never matches a nonempty mark.
        _stale = echo.length ? [self tag:echo] : [NSData data];
        _everLagged = YES;
    }
}
- (BOOL)lagging { return _stale != nil; }
- (BOOL)everLagged { return _everLagged; }
- (BOOL)matchesPreviousWrite:(NSString *)echo {
    // A stale substring observed in the host is not proof of what we wrote.
    return echo.length == _previousLength && [_previous isEqual:[self tag:echo]];
}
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

// The client can provide a valid range but no text. Distinguish that
// response from a failed read, which must never authorize a write.
static BOOL readMarkEcho(QPRPCGuard *g, NSRange mark, NSString **outText) {
    *outText = nil;
    @try {
        NSAttributedString *sub = [g->client attributedSubstringFromRange:mark];
        *outText = sub.string ?: @"";
    } @catch (NSException *exception) {
        QP_COUNT(echoException);
    }
    return !qpRPCAborted(g);
}

// Strict readers (blur, restart and cleanup) cannot use geometry alone.
static BOOL readMarkedString(QPRPCGuard *g, NSRange mark, BOOL retry, NSString **outText) {
    if (!readMarkEcho(g, mark, outText)) return NO;
    if (!*outText || !retry || (*outText).length >= mark.length) return YES;
    NSRange again;
    if (!qpRPCReadMarkedRange(g, &again, NULL)) return NO;
    *outText = nil;
    return !NSEqualRanges(again, mark) || readMarkEcho(g, mark, outText);
}

static QPMarkInspection inspectLiveMark(QPRPCGuard *g, const QPMarkExpectation *exp,
                                        NSRange mark, NSString *canonical) {
    const QPMarkInspection interrupted = { .state = QPMarkReconcileAborted };
    const QPMarkInspection unavailable = { .state = QPMarkReconcileRetryActive };
    const QPMarkInspection conflict = { .state = QPMarkReconcileUnknown, .unverifiedHostMark = YES };
    NSRange expected = NSMakeRange(exp->expectedLoc, exp->expectedText.length);
    if (mark.location >= NSNotFound || mark.length > NSNotFound - mark.location) return conflict;
    NSRange relative = g->session.markedClientSelection;
    BOOL anchored = exp->rangeSupported && NSEqualRanges(mark, expected);
    NSString *text = nil;
    // Exact echoes normally need no selection query. For known lag or a
    // shorter range, read the text only once, after checking the selection.
    if ((anchored || !exp->rangeSupported) && mark.length == expected.length && !exp->history.lagging) {
        if (!readMarkEcho(g, mark, &text)) return interrupted;
        if (!text) return unavailable;
        if (anchored && text.length == mark.length && [qpCanonicalMarkString(text) isEqualToString:canonical])
            return (QPMarkInspection){ .state = QPMarkReconcileIntact, .resolvedLoc = mark.location };
    }

    NSRange selection, again;
    BOOL threw = NO;
    if (!qpRPCReadSelection(g, &selection) || !qpRPCReadMarkedRange(g, &again, &threw)) return interrupted;
    if (threw || isUnavailableMarkedRange(again)) return unavailable;
    if (!NSEqualRanges(again, mark)) {
        if (!exp->rangeSupported || !NSEqualRanges(again, expected)) return conflict;
        mark = again;
    }
    if (NSEqualRanges(selection, kEmptyRange)) return unavailable;
    if (!QPSelectionFitsLiveMark(selection, mark, relative)) return conflict;
    BOOL priorConflict = text.length && ![exp->expectedText hasPrefix:text];
    if (!readMarkEcho(g, mark, &text)) return interrupted;
    if (!text) return unavailable;

    BOOL sameStart = exp->rangeSupported && mark.location == expected.location;
    BOOL previous = sameStart && mark.length == exp->history.previousLength;
    BOOL follows = selection.location >= mark.location && selection.location - mark.location == relative.location &&
                   selection.length == relative.length;
    if (mark.length > expected.length) {
        // The browser may report the new range and then return the old one.
        // Prefer continuity on an empty echo only for the exact preceding
        // span and a compatible selection. A failed read returned above.
        if (!previous || (!follows && !QPSelectionAtOldMark(selection, mark))) return conflict;
        if (text.length && ![text isEqual:exp->expectedText] && ![exp->history matchesPreviousWrite:text])
            return conflict;
        if (!text.length) QP_COUNT(stablePartial);
        return (QPMarkInspection){ .state = QPMarkReconcileIntact, .resolvedLoc = mark.location };
    }
    NSString *echo = qpCanonicalMarkString(text);
    BOOL accepted = text.length == mark.length && [echo isEqualToString:canonical];
    if (!accepted && mark.length == expected.length && (sameStart || follows)) {
        accepted = [exp->history matches:text previous:NO];
        if (!accepted && previous && (follows || QPSelectionAtOldMark(selection, mark)))
            accepted = [exp->history matchesPreviousWrite:text];
    } else if (!accepted && previous) {
        accepted = [exp->history matches:text previous:YES];
    }
    if (!accepted) {
        BOOL prefix = !text.length || (echo.length && text.length <= mark.length &&
                                      echo.length < canonical.length && [canonical hasPrefix:echo]);
        if (priorConflict || !prefix ||
            !QPLiveMarkFitsAnchor(mark, selection, relative, expected, exp->rangeSupported, exp->fallbackCursor)) {
            QP_COUNT(echoConflict);
            return conflict;
        }
        QP_COUNT(stablePartial);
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
    BOOL precedingRange = exp->rangeSupported && nowMarked.location == exp->expectedLoc &&
                          nowMarked.length == exp->history.previousLength;
    if (exp->history && readable && canonExpected.length && (nowMarked.length <= expectedLen + 8 || precedingRange)) {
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
    if (!readMarkedString(g, nowMarked, retry, &sub)) {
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
    if (located && (!history || (!history.everLagged && history.previousLength >= 2))) return YES;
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
            if (!readMarkedString(g, mr, NO, &echo)) {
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
