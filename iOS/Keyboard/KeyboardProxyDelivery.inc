NS_ASSUME_NONNULL_BEGIN

#pragma mark - Preedit & Commit Delivery

- (NSString *)formattedInlinePreedit {
    if (!_session.raw.length) return @"";
    NSString *tail = [self formattedPreeditTail];
    NSString *prefix = _session.inlinePrefix;
    return prefix.length ? [prefix stringByAppendingString:tail] : tail;
}

- (NSString *)formattedPreeditTail {
    if (_session.t9Mode || [_session.raw hasPrefix:@";"]) return _session.preedit;
    NSString *pre = _session.preedit;
    // Separate already-picked Hanzi prefix from remaining pinyin syllables with clean spaces.
    NSUInteger hanEnd = 0;
    while (hanEnd < pre.length) {
        unichar c = [pre characterAtIndex:hanEnd];
        if (c >= 0x4e00 && c <= 0x9fff) hanEnd++;
        else break;
    }
    NSString *hanPrefix = hanEnd ? [pre substringToIndex:hanEnd] : @"";
    NSString *rest = [pre substringFromIndex:hanEnd];
    if (!rest.length) return hanPrefix;
    NSArray<NSString *> *syls = [gSharedEngine syllables:rest.lowercaseString];
    if (syls.count > 1) {
        NSMutableString *joined = [NSMutableString string];
        for (NSUInteger i = 0; i < syls.count; ++i) {
            NSString *s = syls[i];
            BOOL hasExplicitApos = [s hasSuffix:@"'"];
            NSString *clean = hasExplicitApos ? [s substringToIndex:s.length - 1] : s;
            [joined appendString:clean];
            if (i + 1 < syls.count) {
                [joined appendString:hasExplicitApos ? @"'" : @" "];
            } else if (hasExplicitApos) {
                [joined appendString:@"'"];
            }
        }
        if (joined.length) return [hanPrefix stringByAppendingString:joined];
    }
    return pre;
}

- (QPProxyContinuityState)verifyActiveProxyContinuity:(nullable id<UITextDocumentProxy>)proxy {
    if (!proxy) return QPProxyContinuityUnverified;
    BOOL hasActiveTargetState = (_session.raw.length > 0 || _session.commit.length > 0 ||
                                 _hasMarkedText || _needsUnmarkBeforeNextEdit);
    NSUUID *curDoc = nil;
    BOOL docOK = QPQueryProxyDocumentID(proxy, &curDoc);
    if (!hasActiveTargetState) {
        if (docOK && curDoc && _lastDocumentID && ![_lastDocumentID isEqual:curDoc]) {
            _virtualCursor = 0;
            _lastSpaceTime = 0;
            _lastDocumentID = curDoc;
            [_session purgeIdleState];
        } else if (docOK && curDoc && !_lastDocumentID) {
            _lastDocumentID = curDoc;
        }
        return QPProxyContinuityIntact;
    }
    if (!docOK || (_lastDocumentID != nil && curDoc == nil)) {
        return QPProxyContinuityUnverified;
    }
    if (curDoc != nil && (_lastDocumentID == nil || ![_lastDocumentID isEqual:curDoc])) {
        BOOL sec = ([self queryLiveProxySecureStatus:proxy] != QPProxySecureConfirmedNonSecure);
        [self resetForSilentProxySwitchTo:curDoc secure:sec discardChoices:YES];
        return QPProxyContinuitySwitched;
    }
    if (_markedAnchor.valid) {
        BOOL hasPrefix = _session.inlinePrefix.length > 0;
        QPProxySecureStatus status = [self queryLiveProxySecureStatus:proxy];
        if (status == QPProxySecureConfirmedSecure || (hasPrefix && status != QPProxySecureConfirmedNonSecure)) {
            [self resetForSilentTargetTransitionTo:curDoc docSwitched:NO secure:YES discardChoices:YES];
            return QPProxyContinuitySwitched;
        }
    }
    return QPProxyContinuityIntact;
}

- (BOOL)reconcilePendingUnmarkInProxy:(nullable id<UITextDocumentProxy>)proxy closeOrphanMark:(BOOL)closeOrphanMark {
    if (!proxy) return NO;
    BOOL needDeferredUnmark = (_needsUnmarkBeforeNextEdit || (closeOrphanMark && _hasMarkedText && !_session.raw.length));
    if (needDeferredUnmark && [self verifyActiveProxyContinuity:proxy] != QPProxyContinuityIntact) {
        return NO;
    }
    NSUUID *beforeDoc = nil;
    if (!QPQueryProxyDocumentID(proxy, &beforeDoc)) return NO;
    if (needDeferredUnmark && !QPProxyDocumentConfirmedSame(_lastDocumentID, beforeDoc)) {
        // Without positive non-nil document identity continuity, never send a deferred `unmarkText` across turns.
        _needsUnmarkBeforeNextEdit = NO;
        if (closeOrphanMark && !_session.raw.length) {
            _hasMarkedText = NO;
            _lastDeliveredRaw = nil;
            _lastDeliveredT9Filter = nil;
            [self clearMarkedAnchors];
        }
        return YES;
    }

    if (_needsUnmarkBeforeNextEdit) {
        BOOL retryFailed = NO;
        @try {
            [self markProxyEdited];
            [proxy unmarkText];
            _needsUnmarkBeforeNextEdit = NO;
        } @catch (NSException *e) {
            (void)e;
            retryFailed = YES;
        }
        NSUUID *afterDoc = nil;
        BOOL afterOK = QPQueryProxyDocumentID(proxy, &afterDoc);
        BOOL switched = afterOK && QPProxyDocumentSwitched(beforeDoc, afterDoc);
        if (switched || !afterOK || retryFailed) {
            [self applyPostRPCDocState:afterDoc docOK:afterOK switched:switched markMutated:YES];
            [self abortCompositionAndRefreshUIWithDiscard:NO secure:NO refreshTraits:NO];
            return NO;
        }
    }

    if (closeOrphanMark && _hasMarkedText && !_session.raw.length) {
        BOOL orphanUnmarkFailed = NO;
        @try {
            [self markProxyEdited];
            [proxy unmarkText];
            _hasMarkedText = NO;
        } @catch (NSException *e) {
            (void)e;
            _hasMarkedText = NO;
            _needsUnmarkBeforeNextEdit = YES;
            orphanUnmarkFailed = YES;
        }
        _lastDeliveredRaw = nil;
        _lastDeliveredT9Filter = nil;
        [self clearMarkedAnchors];
        NSUUID *afterDoc = nil;
        BOOL afterOK = QPQueryProxyDocumentID(proxy, &afterDoc);
        BOOL switched = afterOK && QPProxyDocumentSwitched(beforeDoc, afterDoc);
        if (switched || !afterOK || orphanUnmarkFailed) {
            if (switched) {
                [self applyPostRPCDocState:afterDoc docOK:afterOK switched:YES markMutated:NO];
            } else if (!afterOK && !orphanUnmarkFailed) {
                _hasMarkedText = NO;
            }
            [self abortCompositionAndRefreshUIWithDiscard:NO secure:NO refreshTraits:NO];
            return NO;
        }
    }
    return YES;
}

// Confirm or clear an active IME composition via setMarkedText + unmarkText (W3C/WebKit compositionend),
// re-verifying documentIdentifier between the two RPCs so unmarkText is NEVER sent to a newly focused field B.
- (BOOL)setAndUnmarkText:(NSString *)text
                 inProxy:(id<UITextDocumentProxy>)proxy
             expectedDoc:(nullable NSUUID *)beforeDoc
       outSwitchedOrLost:(nullable BOOL *)outSwitchedOrLost {
    if (outSwitchedOrLost) *outSwitchedOrLost = NO;
    @try {
        [proxy setMarkedText:text selectedRange:NSMakeRange(text.length, 0)];
    } @catch (NSException *e) {
        (void)e;
        [self clearMarkedAnchors];
        NSUUID *errDoc = nil;
        BOOL errOK = QPQueryProxyDocumentID(proxy, &errDoc);
        if (errOK && QPProxyDocumentSwitched(beforeDoc, errDoc)) {
            [self applyPostRPCDocState:errDoc docOK:YES switched:YES markMutated:YES];
            _lastDeliveredRaw = nil;
            _lastDeliveredT9Filter = nil;
            if (outSwitchedOrLost) *outSwitchedOrLost = YES;
        } else if (!text.length) {
            _hasMarkedText = NO;
            _needsUnmarkBeforeNextEdit = YES;
        }
        return NO;
    }
    _lastDeliveredRaw = nil;
    _lastDeliveredT9Filter = nil;
    [self clearMarkedAnchors];

    NSUUID *midDoc = nil;
    BOOL midOK = QPQueryProxyDocumentID(proxy, &midDoc);
    BOOL midSwitched = midOK && QPProxyDocumentSwitched(beforeDoc, midDoc);
    if (!midOK || midSwitched) {
        [self applyPostRPCDocState:midDoc docOK:midOK switched:midSwitched markMutated:YES];
        if (outSwitchedOrLost) *outSwitchedOrLost = YES;
        return NO;
    }

    @try {
        [proxy unmarkText];
        _hasMarkedText = NO;
    } @catch (NSException *e) {
        (void)e;
        _hasMarkedText = NO;
        NSUUID *errDoc = nil;
        BOOL errOK = QPQueryProxyDocumentID(proxy, &errDoc);
        if (errOK && QPProxyDocumentSwitched(beforeDoc, errDoc)) {
            [self applyPostRPCDocState:errDoc docOK:YES switched:YES markMutated:YES];
            if (outSwitchedOrLost) *outSwitchedOrLost = YES;
        } else {
            _needsUnmarkBeforeNextEdit = YES;
        }
        return NO;
    }
    return YES;
}

- (BOOL)commitTextToProxy:(NSString *)text {
    if (!text.length) return NO;
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (!proxy) return NO;
    NSUUID *beforeDoc = nil;
    if (!QPQueryProxyDocumentID(proxy, &beforeDoc)) return NO;
    [self markProxyEdited];
    if (![self reconcilePendingUnmarkInProxy:proxy closeOrphanMark:NO]) return NO;

    if (_hasMarkedText) {
        if (![self setAndUnmarkText:text inProxy:proxy expectedDoc:beforeDoc outSwitchedOrLost:NULL]) {
            return NO;
        }
    } else {
        @try {
            [proxy insertText:text];
        } @catch (NSException *e) {
            (void)e;
            return NO;
        }
    }

    NSUUID *afterDoc = nil;
    BOOL afterOK = QPQueryProxyDocumentID(proxy, &afterDoc);
    if (QPProxyDocumentChangedOrLost(beforeDoc, afterOK, afterDoc)) {
        _hasMarkedText = NO;
        if (afterOK) {
            _needsUnmarkBeforeNextEdit = NO;
            _lastDocumentID = afterDoc;
        }
        _lastDeliveredRaw = nil;
        _lastDeliveredT9Filter = nil;
        return NO;
    }
    return YES;
}

- (BOOL)deliverSessionToProxy {
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (!proxy) return NO;
    if ([self verifyActiveProxyContinuity:proxy] != QPProxyContinuityIntact) return NO;
    NSUUID *initialDoc = nil;
    if (!QPQueryProxyDocumentID(proxy, &initialDoc)) return NO;
    if (!_hasMarkedText && initialDoc) _lastDocumentID = initialDoc;
    // UIKit may process unmarkText after a subsequent setMarkedText. Keep a partial
    // selection and its remaining pinyin in one mark until the final commit.
    NSString *prefix = _session.inlinePrefix ?: @"";
    NSString *segment = _session.commit ?: @"";
    NSString *tail = _session.raw.length ? [self formattedPreeditTail] : @"";
    NSString *selected = prefix.length ? [prefix stringByAppendingString:segment] : segment;
    NSString *pending = tail.length && selected.length ? [selected stringByAppendingString:tail] : tail;
    NSString *commit = pending.length ? nil : selected;
    BOOL partial = pending.length && segment.length;
    BOOL secure = [self isSecureProxy];
    if ((prefix.length || partial) && secure) {
        [self resetForSilentTargetTransitionTo:initialDoc docSwitched:NO secure:YES discardChoices:YES];
        return NO;
    }

    [self markProxyEdited];
    if (![self reconcilePendingUnmarkInProxy:proxy closeOrphanMark:NO]) return NO;
    if (commit.length) {
        BOOL committed = [self commitTextToProxy:commit];
        NSUUID *afterCommitDoc = nil;
        BOOL afterCommitOK = QPQueryProxyDocumentID(proxy, &afterCommitDoc);
        BOOL afterCommitSec = ([self queryLiveProxySecureStatus:proxy] != QPProxySecureConfirmedNonSecure);
        BOOL switchedDuringCommit = afterCommitOK && QPProxyDocumentSwitched(initialDoc, afterCommitDoc);
        if (!committed || !afterCommitOK || switchedDuringCommit) {
            [self applyPostRPCDocState:afterCommitDoc docOK:afterCommitOK switched:switchedDuringCommit markMutated:NO];
            [self abortCompositionAndRefreshUIWithDiscard:YES
                                                   secure:afterCommitSec
                                            refreshTraits:switchedDuringCommit];
            return NO;
        }
        secure = secure || afterCommitSec;
        _lastDeliveredRaw = nil;
        _lastDeliveredT9Filter = nil;
        NSUInteger startLoc = _virtualCursor + prefix.length;
        _session.inlinePrefix = nil;
        _virtualCursor += commit.length;
        if (!secure && gSharedRanker.enabled) {
            [_session recordOutput:commit endingAt:_virtualCursor client:nil];
        } else {
            [_session resetContext];
        }
        if (!secure && _session.learning && !_session.learning.paused) {
            if ([_session hasPendingLearningForCommit:NO]) {
                Session *session = _session;
                BOOL saved = [session.learning performBatch:^{
                    [session flushPendingChoices];
                    if (segment.length) [session confirmedAt:startLoc];
                }];
                if (!saved) {
                    [session discardPendingChoices];
                    [session breakPhrase];
                }
            } else if (segment.length) {
                [_session confirmedAt:startLoc];
            }
        } else {
            [_session discardPendingChoices];
            [_session breakPhrase];
        }
        [_session scheduleIdleCleanupIfNeeded];
    }

    NSUUID *nowDoc = nil;
    BOOL nowDocOK = QPQueryProxyDocumentID(proxy, &nowDoc);
    BOOL nowSwitched = nowDocOK && QPProxyDocumentSwitched(initialDoc, nowDoc);
    if (!nowDocOK || nowSwitched) {
        BOOL nowSec = [self isSecureProxy];
        [self applyPostRPCDocState:nowDoc docOK:nowDocOK switched:nowSwitched markMutated:NO];
        [self abortCompositionAndRefreshUIWithDiscard:YES secure:nowSec refreshTraits:nowSwitched];
        return NO;
    }

    if (pending.length) {
        QPMarkedAnchorState savedAnchor __attribute__((cleanup(QPClearMarkedAnchor))) = _markedAnchor;
        BOOL savedReported = _proxyReportedMarkedPresence;
        if (!secure) {
            if (!_hasMarkedText) {
                NSString *nowBefore = @"";
                NSString *nowAfter = @"";
                NSUUID *postReadDoc = nil;
                QPProxyContextReadStatus ctxSt;
                @autoreleasepool {
                    ctxSt = QPProxyReadVerifiedSurroundingContext(proxy,
                                                                  initialDoc,
                                                                  YES,
                                                                  &nowBefore,
                                                                  &nowAfter,
                                                                  NULL,
                                                                  &postReadDoc);
                }
                if (ctxSt.docSwitched) {
                    BOOL postReadSec = (ctxSt.secureStatus != QPProxySecureConfirmedNonSecure);
                    if (postReadSec) [self purgeTransientPrivacyState:YES];
                    [self applyPostRPCDocState:postReadDoc docOK:YES switched:YES markMutated:NO];
                    [self abortCompositionAndRefreshUIWithDiscard:YES
                                                           secure:postReadSec
                                                    refreshTraits:YES];
                    return NO;
                }
                if (ctxSt.docOK && ctxSt.secureStatus != QPProxySecureConfirmedNonSecure) {
                    [self purgeTransientPrivacyState:NO];
                    secure = YES;
                    [self clearMarkedAnchors];
                } else if (!ctxSt.ok || !ctxSt.docOK) {
                    [self clearMarkedAnchors];
                    [_session clear];
                    _keyGrid.composing = NO;
                    [self collapseExpandedCandidates];
                    [self refreshCandidateUI];
                    return NO;
                } else {
                    QPCaptureMarkedAnchorOrigin(&_markedAnchor, nowBefore, nowAfter);
                    _proxyReportedMarkedPresence = NO;
                    QPUpdateMarkedAnchorPending(&_markedAnchor, pending);
                }
            } else {
                QPUpdateMarkedAnchorPending(&_markedAnchor, pending);
            }
        } else {
            [self clearMarkedAnchors];
        }

        [self markProxyEdited];
        @try {
            [proxy setMarkedText:pending selectedRange:NSMakeRange(pending.length, 0)];
            NSUUID *postSetDoc = nil;
            BOOL postSetOK = QPQueryProxyDocumentID(proxy, &postSetDoc);
            BOOL postSetSec = ([self queryLiveProxySecureStatus:proxy] != QPProxySecureConfirmedNonSecure);
            BOOL postSetSwitched = postSetOK && QPProxyDocumentSwitched(initialDoc, postSetDoc);
            if (!postSetOK || postSetSwitched) {
                [self applyPostRPCDocState:postSetDoc docOK:postSetOK switched:postSetSwitched markMutated:YES];
                _lastSpaceTime = 0;
                [self abortCompositionAndRefreshUIWithDiscard:YES secure:postSetSec refreshTraits:postSetSwitched];
                return NO;
            }
            if (postSetSec) {
                [self clearMarkedAnchors];
            }
            _hasMarkedText = YES;
            if (initialDoc) _lastDocumentID = initialDoc;
            _lastDeliveredRaw = [_session.raw copy];
            _lastDeliveredT9Filter = [_session.t9FilterSyllable copy];
            if (!postSetSec) {
                BOOL hasAny = NO;
                NSUUID *obsDoc = nil;
                QPProxyContextReadStatus presSt = QPProxyReadVerifiedHasTextOrSelection(proxy,
                                                                                        initialDoc,
                                                                                        YES,
                                                                                        &hasAny,
                                                                                        &obsDoc);
                if (presSt.docSwitched) {
                    BOOL obsSec = (presSt.secureStatus != QPProxySecureConfirmedNonSecure);
                    [self applyPostRPCDocState:obsDoc docOK:YES switched:YES markMutated:YES];
                    _lastSpaceTime = 0;
                    [self abortCompositionAndRefreshUIWithDiscard:YES secure:obsSec refreshTraits:YES];
                    return NO;
                }
                if (presSt.secureStatus != QPProxySecureConfirmedNonSecure) {
                    [self purgeTransientPrivacyState:NO];
                    [self clearMarkedAnchors];
                } else if (presSt.ok && hasAny) {
                    _proxyReportedMarkedPresence = YES;
                }
            }
            if (partial) {
                if (postSetSec || !_markedAnchor.valid) {
                    [self resetForSilentTargetTransitionTo:postSetDoc docSwitched:NO secure:YES discardChoices:YES];
                    return NO;
                }
                [_session stageInlineCommitAt:_virtualCursor + prefix.length];
            }
        } @catch (NSException *e) {
            (void)e;
            NSUUID *errDoc = nil;
            BOOL errOK = QPQueryProxyDocumentID(proxy, &errDoc);
            if (errOK && QPProxyDocumentSwitched(initialDoc, errDoc)) {
                BOOL errSec = [self isSecureProxy];
                [self applyPostRPCDocState:errDoc docOK:YES switched:YES markMutated:YES];
                [self abortCompositionAndRefreshUIWithDiscard:YES secure:errSec refreshTraits:YES];
                return NO;
            }
            if (partial) {
                [self abortCompositionAndRefreshUIWithDiscard:YES secure:[self isSecureProxy] refreshTraits:NO];
                return NO;
            }
            if (_hasMarkedText) {
                _markedAnchor = savedAnchor;
                _proxyReportedMarkedPresence = savedReported;
            } else {
                [self clearMarkedAnchors];
            }
            BOOL canRestoreDelivered = (_hasMarkedText && _lastDeliveredRaw.length);
            NSString *delivered = canRestoreDelivered ? _lastDeliveredRaw : @"";
            NSString *deliveredFilter = canRestoreDelivered ? _lastDeliveredT9Filter : nil;
            [_session restoreRaw:delivered t9Filter:deliveredFilter];
            _keyGrid.composing = (_session.raw.length > 0);
            if (!_session.raw.length) [self collapseExpandedCandidates];
            [self refreshCandidateUI];
            return NO;
        }
    } else if (_hasMarkedText) {
        BOOL switchedOrLost = NO;
        if (![self setAndUnmarkText:@"" inProxy:proxy expectedDoc:initialDoc outSwitchedOrLost:&switchedOrLost] &&
            switchedOrLost) {
            _lastSpaceTime = 0;
            [self abortCompositionAndRefreshUIWithDiscard:YES secure:[self isSecureProxy] refreshTraits:YES];
            return NO;
        }
    } else {
        _lastDeliveredRaw = nil;
        _lastDeliveredT9Filter = nil;
    }

    _keyGrid.composing = (_session.raw.length > 0);
    if (!_session.raw.length) {
        if (_hardwarePinyinOverride) {
            _hardwarePinyinOverride = NO;
            [self applyLayoutModePreference];
        }
        [self collapseExpandedCandidates];
    }
    [self refreshCandidateUI];
    return YES;
}

- (NSString *)fallbackLiteralForSession {
    if (!_session.raw.length) return @"";
    NSString *literal = (_session.t9Mode && ![_session.raw hasPrefix:@";"])
                      ? [_session.preedit stringByReplacingOccurrencesOfString:@" " withString:@""]
                      : ([_session.raw hasPrefix:@";xm"] ? [_session.raw substringFromIndex:3] : _session.raw);
    if (!literal.length) literal = _session.preedit;
    return literal ?: @"";
}

- (BOOL)commitRawPreedit {
    if (!_session.raw.length) return YES;
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (!proxy) return NO;
    if ([self verifyActiveProxyContinuity:proxy] != QPProxyContinuityIntact) return NO;
    if ([_session key:kVK_Return characters:@"\r" flags:0]) {
        return [self deliverSessionToProxy];
    }
    NSString *raw = [self fallbackLiteralForSession];
    [_session clear];
    NSUUID *beforeDoc = nil;
    if (!QPQueryProxyDocumentID(proxy, &beforeDoc)) {
        [_session purgeIdleState];
        _keyGrid.composing = NO;
        [self collapseExpandedCandidates];
        [self refreshCandidateUI];
        return NO;
    }
    [self markProxyEdited];
    BOOL ok = YES;
    if (raw.length) {
        ok = [self commitTextToProxy:raw];
        if (ok) [_session scheduleIdleCleanupIfNeeded];
        else [_session purgeIdleState];
    } else if (_hasMarkedText) {
        BOOL switchedOrLost = NO;
        ok = [self setAndUnmarkText:@"" inProxy:proxy expectedDoc:beforeDoc outSwitchedOrLost:&switchedOrLost];
        if (switchedOrLost) _lastSpaceTime = 0;
        [_session purgeIdleState];
    }
    _lastDeliveredRaw = nil;
    _lastDeliveredT9Filter = nil;
    NSUUID *afterDoc = nil;
    BOOL afterOK = QPQueryProxyDocumentID(proxy, &afterDoc);
    if (QPProxyDocumentChangedOrLost(beforeDoc, afterOK, afterDoc)) {
        _hasMarkedText = NO;
        if (afterOK) {
            _needsUnmarkBeforeNextEdit = NO;
            _lastDocumentID = afterDoc;
        }
        _lastSpaceTime = 0;
        ok = NO;
    }
    _keyGrid.composing = NO;
    if (_hardwarePinyinOverride) {
        _hardwarePinyinOverride = NO;
        [self applyLayoutModePreference];
    }
    [self collapseExpandedCandidates];
    [self refreshCandidateUI];
    return ok;
}

NS_ASSUME_NONNULL_END
