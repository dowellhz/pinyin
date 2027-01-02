#import "Client.h"
#import "LiveMark.h"
#import "QPCharUtils.h"
#import <Carbon/Carbon.h>
#import "InputProbe.h"
#import <objc/runtime.h>
#import <CommonCrypto/CommonHMAC.h>

#include "ClientIMKBridge.inc"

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
            if (!readMarkedString(&guard, mark, YES, &text) ||
                !qpRPCReadMarkedRange(&guard, &again, NULL)) ev = QPHostMarkEvidenceAborted;
            else if (!text.length || !NSEqualRanges(mark, again)) ev = QPHostMarkEvidenceQueryFailed;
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
