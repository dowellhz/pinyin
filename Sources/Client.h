#import <InputMethodKit/InputMethodKit.h>
#import "Session.h"

#ifdef QINGPIN_TESTING
extern BOOL (*QPTestSecureInputHook)(void);
#endif

BOOL QPIsSecureInputActive(void);

typedef NS_ENUM(NSUInteger, QPMarkReconcileState) {
    QPMarkReconcileIntact = 0,
    QPMarkReconcileGone,
    QPMarkReconcileRetryActive,
    QPMarkReconcileUnknown,
    QPMarkReconcileAborted
};

typedef NS_ENUM(NSUInteger, QPTargetIDStatus) {
    QPTargetIDNone = 0,
    QPTargetIDValue,
    QPTargetIDQueryFailed
};

typedef struct {
    QPTargetIDStatus status;
    NSString *identifier;
    BOOL switchedDuringRead;
} QPTargetSnapshot;

static inline QPTargetSnapshot QPTargetSnapshotNone(void) {
    return (QPTargetSnapshot){ .status = QPTargetIDNone, .identifier = nil, .switchedDuringRead = NO };
}

static inline QPTargetSnapshot QPTargetSnapshotFailed(void) {
    return (QPTargetSnapshot){ .status = QPTargetIDQueryFailed, .identifier = nil, .switchedDuringRead = NO };
}

static inline QPTargetSnapshot QPTargetSnapshotMakeValue(NSString *identifier, BOOL switchedDuringRead) {
    return (QPTargetSnapshot){
        .status = QPTargetIDValue,
        .identifier = [identifier copy],
        .switchedDuringRead = switchedDuringRead,
    };
}

// Positive target identity match: missing, throwing, or mid-read-switching `uniqueClientIdentifierString`
// NEVER proves two snapshots belong to the same input field on a multi-target proxy.
static inline BOOL QPTargetSnapshotConfirmsSame(QPTargetSnapshot a, QPTargetSnapshot b) {
    return !a.switchedDuringRead && !b.switchedDuringRead &&
           a.status == QPTargetIDValue && b.status == QPTargetIDValue &&
           a.identifier.length > 0 && b.identifier.length > 0 &&
           [a.identifier isEqualToString:b.identifier];
}

static inline BOOL QPTargetSnapshotChangedBetweenReads(QPTargetSnapshot pre, QPTargetSnapshot post) {
    return pre.switchedDuringRead || post.switchedDuringRead ||
           pre.status != post.status ||
           (pre.status == QPTargetIDValue && ![pre.identifier isEqualToString:post.identifier]);
}

typedef NS_ENUM(NSUInteger, QPHostMarkProbeState) {
    QPHostMarkProbeAborted = 0,
    QPHostMarkProbePresent,
    QPHostMarkProbeRestartable,
    QPHostMarkProbeConfirmedEmpty,
    QPHostMarkProbeUnverified
};

typedef struct {
    QPHostMarkProbeState state;
    QPTargetSnapshot target;
    BOOL targetChangedDuringProbe;
} QPHostMarkProbeResult;

typedef struct {
    QPMarkReconcileState state;
    BOOL orphanHostMark;
    BOOL foreignHostMark;
    BOOL unverifiedHostMark;
} QPMarkReconcileResult;

typedef NS_ENUM(NSUInteger, QPDeliveryFailure) {
    QPDeliveryInterrupted,
    QPDeliveryTargetChanged,
    QPDeliveryForeignMark,
    QPDeliveryWriteUncertain
};

@class QPInlineHistory;

// The client owns its document. Only touch the current marked range.
@interface Session (Client)
- (void)clearActiveTargetOwnership;
- (void)calibrateTargetIDForClient:(id<IMKTextInput>)client;
- (BOOL)clearIfSecure:(BOOL)secure inClient:(id<IMKTextInput>)client;
- (QPMarkReconcileResult)verifyActiveTargetInClient:(id<IMKTextInput>)client uninterrupted:(BOOL)uninterrupted;
- (QPMarkReconcileResult)reconcileDeferredMarkInClient:(id<IMKTextInput>)client;
- (QPMarkReconcileResult)reconcileUnresolvedMarkInClient:(id<IMKTextInput>)client;
- (QPTargetSnapshot)queryTargetSnapshotInClient:(id<IMKTextInput>)client;
- (BOOL)canStartInUnboundClient:(id<IMKTextInput>)client;
- (QPInlineHistory *)detachInlineHistoryForClient:(id<IMKTextInput>)client;
- (QPHostMarkProbeResult)probeHostMarkInClient:(id<IMKTextInput>)client
                               restartingWith:(QPInlineHistory *)history;
- (BOOL)retractOrphanMarkInClient:(id<IMKTextInput>)client;
- (BOOL)queryCaretRect:(NSRect *)outRect inClient:(id<IMKTextInput>)client;
- (BOOL)shouldLocateBeforeMarkInClient:(id<IMKTextInput>)client;
- (BOOL)needsClickGuardInClient:(id<IMKTextInput>)client;
- (void)prepareContextIn:(id<IMKTextInput>)client;
- (BOOL)deliverTo:(id<IMKTextInput>)client;
- (BOOL)deliverTo:(id<IMKTextInput>)client failure:(QPDeliveryFailure *)failure;
- (void)finishIn:(id<IMKTextInput>)client;
- (void)finishIn:(id<IMKTextInput>)client secure:(BOOL)secure;
- (void)finishIn:(id<IMKTextInput>)client secure:(BOOL)secure verifyMark:(BOOL)verifyMark;
@end
