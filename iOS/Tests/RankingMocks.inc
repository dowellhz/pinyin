@interface ControlledTestRankState : QPRankState
@property(nonatomic) uint64_t controlledTicket;
@end

@implementation ControlledTestRankState
- (void)cancelPending {
    [super cancelPending];
    _controlledTicket++;
}
@end

// Deterministic late-ranking controller wrapping the real 8M SmartRanker:
// separates Session/UI/proxy lateRanking state-machine verification from CI VM 60ms wall-clock jitter,
// while recording request ticket generation, cancellation, expiry, top-candidate delta, and callback count.
@interface ControlledLateTestRanker : NSObject
@property(nonatomic, strong, readonly) SmartRanker *inner;
@property(nonatomic) BOOL deferNext;
@property(nonatomic) BOOL forceNextExpired;
@property(nonatomic, readonly) uint64_t lastCapturedTicket;
@property(nonatomic, readonly) BOOL lastWasCancelled;
@property(nonatomic, readonly) BOOL lastWasExpired;
@property(nonatomic, readonly) BOOL lastTopCandidateChanged;
@property(nonatomic, readonly) NSUInteger lastPublishCallCount;
- (instancetype)initWithInnerRanker:(SmartRanker *)inner;
- (void)deliverDeferredLateRanking;
@end

@implementation ControlledLateTestRanker {
    __weak ControlledTestRankState *_pendingState;
    uint64_t _pendingTicket;
    void (^_pendingPublish)(NSArray<Candidate *> *, BOOL);
    NSArray<Candidate *> *_pendingItems;
    NSString *_pendingInput;
    NSString *_pendingContext;
    BOOL _pendingDisableCorrections;
    id _pendingLearnedPhrases;
    BOOL _hasPending;
}

- (instancetype)initWithInnerRanker:(SmartRanker *)inner {
    if ((self = [super init])) {
        _inner = inner;
    }
    return self;
}

- (BOOL)enabled { return _inner.enabled; }
- (void)setEnabled:(BOOL)enabled { _inner.enabled = enabled; }
- (NSUInteger)generation { return _inner.generation; }
- (BOOL)ready { return _inner.ready; }
- (BOOL)supportsVariants { return _inner.supportsVariants; }
- (void)warmUp { [_inner warmUp]; }
- (void)shutdown { [_inner shutdown]; }

- (QPRankState *)newCompositionState {
    return [ControlledTestRankState new];
}

- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items
                         input:(NSString *)input
                       context:(NSString *)context {
    return [_inner rank:items input:input context:context];
}

- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items
                         input:(NSString *)input
                       context:(NSString *)context
                         state:(QPRankState *)state {
    ControlledTestRankState *cState = [state isKindOfClass:ControlledTestRankState.class]
                                    ? (ControlledTestRankState *)state : nil;
    if (cState) {
        cState.controlledTicket++;
    }
    if (!_deferNext) {
        return [_inner rank:items input:input context:context state:state];
    }
    _deferNext = NO;
    uint64_t ticket = cState ? cState.controlledTicket : 1;
    _lastCapturedTicket = ticket;
    _lastWasCancelled = NO;
    _lastWasExpired = NO;
    _lastTopCandidateChanged = NO;
    _lastPublishCallCount = 0;
    _pendingState = cState;
    _pendingTicket = ticket;
    _pendingPublish = [state.lateRanking copy];
    _pendingItems = items;
    _pendingInput = [input copy];
    _pendingContext = [context copy];
    _pendingDisableCorrections = state ? state.disableCorrections : NO;
    SEL lpGetter = NSSelectorFromString(@"learnedPhrases");
    _pendingLearnedPhrases = (state && [state respondsToSelector:lpGetter]) ? [state valueForKey:@"learnedPhrases"] : nil;
    _hasPending = YES;
    return items;
}

- (void)deliverDeferredLateRanking {
    _lastWasCancelled = NO;
    _lastWasExpired = NO;
    _lastTopCandidateChanged = NO;
    _lastPublishCallCount = 0;
    if (!_hasPending) return;

    ControlledTestRankState *cState = _pendingState;
    uint64_t ticket = _pendingTicket;
    void (^publish)(NSArray<Candidate *> *, BOOL) = _pendingPublish;
    NSArray<Candidate *> *items = _pendingItems;
    NSString *input = _pendingInput;
    NSString *context = _pendingContext;
    BOOL disableCorr = _pendingDisableCorrections;
    id learned = _pendingLearnedPhrases;

    _hasPending = NO;
    _pendingState = nil;
    _pendingPublish = nil;
    _pendingItems = nil;
    _pendingInput = nil;
    _pendingContext = nil;
    _pendingLearnedPhrases = nil;

    if (!cState || cState.controlledTicket != ticket) {
        _lastWasCancelled = YES;
        return;
    }
    if (_forceNextExpired) {
        _forceNextExpired = NO;
        _lastWasExpired = YES;
        return;
    }

    QPRankState *computeState = [_inner newCompositionState];
    computeState.disableCorrections = disableCorr;
    SEL lpSetter = NSSelectorFromString(@"setLearnedPhrases:");
    if (learned && [computeState respondsToSelector:lpSetter]) {
        [computeState setValue:learned forKey:@"learnedPhrases"];
    }
    NSArray<Candidate *> *reranked = [_inner rank:items input:input context:context state:computeState];
    BOOL strong = computeState.strongContext;
    _lastTopCandidateChanged = (reranked.count > 0 && items.count > 0 &&
                                (![reranked.firstObject.text isEqualToString:items.firstObject.text] ||
                                 reranked.firstObject.consumed != items.firstObject.consumed));
    if (reranked != items && publish && cState.controlledTicket == ticket) {
        _lastPublishCallCount = 1;
        __block BOOL mainDelivered = NO;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (cState.controlledTicket == ticket) {
                publish(reranked, strong);
            } else {
                self->_lastWasCancelled = YES;
            }
            mainDelivered = YES;
        });
        NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:2.0];
        while (!mainDelivered && [limit timeIntervalSinceNow] > 0) {
            pumpRunLoop(0.002);
        }
        assert(mainDelivered);
    }
}
@end
