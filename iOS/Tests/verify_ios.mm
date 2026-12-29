#import <UIKit/UIKit.h>
#import <mach/mach.h>
#import "Engine.h"
#import "Session.h"
#import "SmartRanker.h"
#import "Learning.h"
#import "QPSharedConfig.h"
#import "QPKeyboardTheme.h"
#import "QPKeyGridView.h"
#import "QPCandidateBarView.h"
#import "QPExpandedCandidatesView.h"
#import "KeyboardViewController.h"
#import "HomeViewController.h"

#import <objc/runtime.h>

// Exit cleanly with code 1 on assertion failure instead of raising SIGABRT,
// avoiding macOS Problem Reporter modal crash dialogs on Simulator test runs.
#undef assert
#define assert(cond) do { \
    if (!(cond)) { \
        fprintf(stderr, "Assertion failed: (%s), function %s, file %s, line %d.\n", \
                #cond, __func__, __FILE__, __LINE__); \
        fflush(stderr); \
        _Exit(1); \
    } \
} while (0)

// Match Tests/SmartTests.m: production keeps strict 6ms sync / 60ms late budgets,
// while deterministic Simulator correctness assertions avoid flaky CPU-load timeouts.
@interface KeyboardViewController (TestPrivate)
- (BOOL)isSecureProxy;
- (void)refreshCandidateUI;
- (void)keyGrid:(QPKeyGridView *)grid didTapSwipeUpText:(NSString *)text;
- (void)candidateBar:(QPCandidateBarView *)bar
  didSelectCandidate:(nullable Candidate *)candidate
             atIndex:(NSUInteger)index;
- (void)candidateBar:(QPCandidateBarView *)bar
didLongPressCandidate:(nullable Candidate *)candidate
             atIndex:(NSUInteger)index
          sourceView:(UIView *)view;
@end

static dispatch_time_t testSimulatorRankingDeadline(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC);
}

static void pumpRunLoop(NSTimeInterval seconds);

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

static double footprintMiB(void) {
    struct task_vm_info info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return info.phys_footprint / 1048576.0;
    }
    return -1.0;
}

#pragma mark - Faithful Stateful iOS UITextDocumentProxy Implementation

@interface MockDocumentProxy : NSObject <UITextDocumentProxy>
@property(nonatomic, strong) NSMutableString *storage;
@property(nonatomic) NSUInteger cursor;
@property(nonatomic) NSRange markedRange;
@property(nonatomic) UIKeyboardType keyboardType;
@property(nonatomic) UIKeyboardAppearance keyboardAppearance;
@property(nonatomic) UIReturnKeyType returnKeyType;
@property(nonatomic, getter=isSecureTextEntry) BOOL secureTextEntry;
@property(nonatomic) BOOL enablesReturnKeyAutomatically;
@property(nonatomic) UITextAutocapitalizationType autocapitalizationType;
@property(nonatomic) UITextAutocorrectionType autocorrectionType;
@property(nonatomic) UITextSpellCheckingType spellCheckingType;
@property(nonatomic) UITextSmartQuotesType smartQuotesType;
@property(nonatomic) UITextSmartDashesType smartDashesType;
@property(nonatomic) UITextSmartInsertDeleteType smartInsertDeleteType;
@property(nonatomic, copy) UITextContentType textContentType;
@property(nonatomic, copy) NSUUID *documentIdentifier;
@property(nonatomic) NSUInteger contextReadCount;
@property(nonatomic) NSUInteger beforeContextReadCount;
@property(nonatomic) NSUInteger afterContextReadCount;
@property(nonatomic) NSUInteger hasTextReadCount;
@property(nonatomic) NSUInteger selectedTextReadCount;
@property(nonatomic) NSUInteger setMarkedCallCount;
@property(nonatomic) NSUInteger documentIDFaultTriggerCount;
@property(nonatomic) NSUInteger secureQueryFaultTriggerCount;
@property(nonatomic) BOOL failNextDocumentID;
@property(nonatomic) BOOL failNextSecureQuery;
@property(nonatomic) NSUInteger failSecureQueryCount;
@property(nonatomic) BOOL failNextSetMarked;
@property(nonatomic) NSUInteger failSetMarkedCount;
@property(nonatomic) BOOL failAfterMutatingSetMarked;
@property(nonatomic) BOOL includeMarkedInContextBefore;
@property(nonatomic) BOOL failNextContextBefore;
@property(nonatomic) BOOL failNextContextAfter;
@property(nonatomic) BOOL switchDocOnNextContextBefore;
@property(nonatomic) BOOL switchToSecureOnNextContextBefore;
@property(nonatomic, copy) NSString *overrideContextBeforeOnce;
@property(nonatomic) BOOL failNextHasText;
@property(nonatomic) BOOL overrideHasTextFalse;
@property(nonatomic) BOOL switchDocOnNextHasText;
@property(nonatomic) BOOL switchToSecureOnNextHasText;
@property(nonatomic) BOOL failNextInsert;
@property(nonatomic) BOOL switchDocOnNextDeleteBackward;
@property(nonatomic, copy) void (^onUnmarkText)(void);
@property(nonatomic, copy) void (^onInsertText)(void);
@property(nonatomic) BOOL switchDocOnNextSetMarked;
@property(nonatomic) BOOL switchToSecureOnNextSetMarked;
@property(nonatomic) BOOL silentSwitchDocOnNextSetMarked;
@property(nonatomic) BOOL silentSwitchToNilDocID;
@property(nonatomic, copy) NSUUID *silentSwitchTargetDocID;
@property(nonatomic, copy) NSString *silentSwitchTargetPreedit;
@property(nonatomic) NSUInteger unmarkCallCount;
@property(nonatomic) BOOL failNextUnmark;
@property(nonatomic) BOOL failNextUnmarkBeforeEffect;
@property(nonatomic) NSUInteger failUnmarkBeforeEffectCount;
@property(nonatomic) BOOL switchDocOnNextUnmark;
@property(nonatomic) NSUInteger maxContextWindow;
- (void)reset;
- (NSUUID *)peekDocumentIdentifier;
- (NSString *)markedSubstring;
@end

@implementation MockDocumentProxy
@synthesize documentIdentifier = _documentIdentifier;

- (instancetype)init {
    if ((self = [super init])) {
        _storage = [NSMutableString string];
        _markedRange = NSMakeRange(NSNotFound, 0);
        _documentIdentifier = [NSUUID UUID];
    }
    return self;
}

- (NSUUID *)peekDocumentIdentifier {
    return _documentIdentifier;
}

- (NSUUID *)documentIdentifier {
    if (_failNextDocumentID) {
        _failNextDocumentID = NO;
        _documentIDFaultTriggerCount++;
        [NSException raise:@"SimulatedProxyError" format:@"documentIdentifier failed"];
    }
    return _documentIdentifier;
}

- (BOOL)isSecureTextEntry {
    if (_failSecureQueryCount > 0) {
        _failSecureQueryCount--;
        _secureQueryFaultTriggerCount++;
        [NSException raise:@"SimulatedProxyError" format:@"secureTextEntry counted failure"];
    }
    if (_failNextSecureQuery) {
        _failNextSecureQuery = NO;
        _secureQueryFaultTriggerCount++;
        [NSException raise:@"SimulatedProxyError" format:@"secureTextEntry failed"];
    }
    return _secureTextEntry;
}

- (void)reset {
    _setMarkedCallCount = 0;
    _unmarkCallCount = 0;
    _documentIDFaultTriggerCount = 0;
    _secureQueryFaultTriggerCount = 0;
    _failNextDocumentID = NO;
    _failNextSecureQuery = NO;
    _failSecureQueryCount = 0;
    _failNextSetMarked = NO;
    _failSetMarkedCount = 0;
    _failAfterMutatingSetMarked = NO;
    _includeMarkedInContextBefore = NO;
    _failNextContextBefore = NO;
    _failNextContextAfter = NO;
    _overrideContextBeforeOnce = nil;
    _failNextHasText = NO;
    _failNextInsert = NO;
    _switchDocOnNextDeleteBackward = NO;
    _switchDocOnNextSetMarked = NO;
    _switchToSecureOnNextSetMarked = NO;
    _failNextUnmark = NO;
    _failNextUnmarkBeforeEffect = NO;
    _failUnmarkBeforeEffectCount = 0;
    _switchDocOnNextUnmark = NO;
    _contextReadCount = 0;
    _beforeContextReadCount = 0;
    _afterContextReadCount = 0;
    _hasTextReadCount = 0;
    _selectedTextReadCount = 0;
    _overrideHasTextFalse = NO;
    _switchDocOnNextHasText = NO;
    _switchToSecureOnNextHasText = NO;
    _switchDocOnNextContextBefore = NO;
    _switchToSecureOnNextContextBefore = NO;
    _silentSwitchDocOnNextSetMarked = NO;
    _silentSwitchToNilDocID = NO;
    _silentSwitchTargetDocID = nil;
    _silentSwitchTargetPreedit = nil;
    _onUnmarkText = nil;
    _onInsertText = nil;
    [_storage setString:@""];
    _cursor = 0;
    _markedRange = NSMakeRange(NSNotFound, 0);
    if (!_documentIdentifier) _documentIdentifier = [NSUUID UUID];
}

- (BOOL)hasText {
    _hasTextReadCount++;
    if (_switchDocOnNextHasText || _switchToSecureOnNextHasText) {
        if (_switchDocOnNextHasText) {
            _switchDocOnNextHasText = NO;
            _documentIdentifier = _silentSwitchToNilDocID ? nil : (_silentSwitchTargetDocID ?: [NSUUID UUID]);
            _silentSwitchToNilDocID = NO;
            NSString *bPre = _silentSwitchTargetPreedit ?: @"";
            [_storage setString:[@"B:" stringByAppendingString:bPre]];
            _markedRange = bPre.length ? NSMakeRange(2, bPre.length) : NSMakeRange(NSNotFound, 0);
            _cursor = _storage.length;
        }
        if (_switchToSecureOnNextHasText) {
            _switchToSecureOnNextHasText = NO;
            _secureTextEntry = YES;
        }
    }
    if (_failNextHasText) {
        _failNextHasText = NO;
        [NSException raise:@"SimulatedProxyError" format:@"hasText failed"];
    }
    if (_overrideHasTextFalse) return NO;
    return _storage.length > 0;
}

- (NSString *)documentContextBeforeInput {
    _contextReadCount++;
    _beforeContextReadCount++;
    if (_switchDocOnNextContextBefore || _switchToSecureOnNextContextBefore) {
        if (_switchDocOnNextContextBefore) {
            _switchDocOnNextContextBefore = NO;
            _documentIdentifier = _silentSwitchToNilDocID ? nil : (_silentSwitchTargetDocID ?: [NSUUID UUID]);
            _silentSwitchToNilDocID = NO;
            NSString *bPre = _silentSwitchTargetPreedit ?: @"";
            [_storage setString:[@"B:" stringByAppendingString:bPre]];
            _markedRange = bPre.length ? NSMakeRange(2, bPre.length) : NSMakeRange(NSNotFound, 0);
            _cursor = _storage.length;
            _silentSwitchTargetDocID = nil;
            _silentSwitchTargetPreedit = nil;
        }
        if (_switchToSecureOnNextContextBefore) {
            _switchToSecureOnNextContextBefore = NO;
            _secureTextEntry = YES;
        }
    }
    if (_failNextContextBefore) {
        _failNextContextBefore = NO;
        [NSException raise:@"SimulatedProxyError" format:@"documentContextBeforeInput failed"];
    }
    if (_overrideContextBeforeOnce != nil) {
        NSString *ov = _overrideContextBeforeOnce;
        _overrideContextBeforeOnce = nil;
        return ov;
    }
    NSUInteger pos = (!_includeMarkedInContextBefore && _markedRange.location != NSNotFound) ? _markedRange.location : _cursor;
    NSString *full = pos ? [_storage substringToIndex:pos] : @"";
    if (_maxContextWindow > 0 && full.length > _maxContextWindow) {
        return [full substringFromIndex:full.length - _maxContextWindow];
    }
    return full;
}

- (NSString *)documentContextAfterInput {
    _contextReadCount++;
    _afterContextReadCount++;
    if (_failNextContextAfter) {
        _failNextContextAfter = NO;
        [NSException raise:@"SimulatedProxyError" format:@"documentContextAfterInput failed"];
    }
    NSUInteger pos = (_markedRange.location != NSNotFound) ? NSMaxRange(_markedRange) : _cursor;
    NSString *full = pos < _storage.length ? [_storage substringFromIndex:pos] : @"";
    if (_maxContextWindow > 0 && full.length > _maxContextWindow) {
        return [full substringToIndex:_maxContextWindow];
    }
    return full;
}

- (NSString *)selectedText {
    _selectedTextReadCount++;
    return nil;
}
- (UITextInputMode *)documentInputMode { return nil; }

- (NSString *)markedSubstring {
    if (_markedRange.location == NSNotFound) return @"";
    return [_storage substringWithRange:_markedRange];
}

// Authentic UIKit semantics: setMarkedText replaces any existing marked range (or inserts at cursor).
- (void)setMarkedText:(NSString *)markedText selectedRange:(NSRange)selectedRange {
    (void)selectedRange;
    _setMarkedCallCount++;
    if (_failSetMarkedCount > 0) {
        _failSetMarkedCount--;
        [NSException raise:@"SimulatedProxyError" format:@"setMarkedText failed (counted)"];
    }
    if (_failNextSetMarked) {
        _failNextSetMarked = NO;
        [NSException raise:@"SimulatedProxyError" format:@"setMarkedText failed"];
    }
    NSString *s = markedText ?: @"";
    if (_markedRange.location != NSNotFound) {
        [_storage replaceCharactersInRange:_markedRange withString:s];
        if (s.length) {
            _markedRange = NSMakeRange(_markedRange.location, s.length);
            _cursor = NSMaxRange(_markedRange);
        } else {
            _cursor = _markedRange.location;
            _markedRange = NSMakeRange(NSNotFound, 0);
        }
    } else if (s.length) {
        [_storage insertString:s atIndex:_cursor];
        _markedRange = NSMakeRange(_cursor, s.length);
        _cursor = NSMaxRange(_markedRange);
    }
    if (_silentSwitchDocOnNextSetMarked) {
        _silentSwitchDocOnNextSetMarked = NO;
        _documentIdentifier = _silentSwitchTargetDocID;
        NSString *bPre = _silentSwitchTargetPreedit ?: @"";
        [_storage setString:[@"B:" stringByAppendingString:bPre]];
        _markedRange = bPre.length ? NSMakeRange(2, bPre.length) : NSMakeRange(NSNotFound, 0);
        _cursor = _storage.length;
        return;
    }
    if (_switchDocOnNextSetMarked) {
        _switchDocOnNextSetMarked = NO;
        _documentIdentifier = [NSUUID UUID];
        [_storage setString:@"B:"];
        _cursor = _storage.length;
        _markedRange = NSMakeRange(NSNotFound, 0);
        if (_switchToSecureOnNextSetMarked) {
            _switchToSecureOnNextSetMarked = NO;
            _secureTextEntry = YES;
        }
        [NSException raise:@"SimulatedProxyError" format:@"setMarkedText switched document and threw"];
    }
    if (_failAfterMutatingSetMarked) {
        _failAfterMutatingSetMarked = NO;
        [NSException raise:@"SimulatedProxyError" format:@"setMarkedText threw after mutating host"];
    }
}

// Authentic UIKit semantics: unmarkText KEEPS the marked text in storage and clears only the mark!
- (void)unmarkText {
    _unmarkCallCount++;
    if (_failUnmarkBeforeEffectCount > 0) {
        _failUnmarkBeforeEffectCount--;
        [NSException raise:@"SimulatedProxyError" format:@"unmarkText threw before clearing mark (counted)"];
    }
    if (_failNextUnmarkBeforeEffect) {
        _failNextUnmarkBeforeEffect = NO;
        [NSException raise:@"SimulatedProxyError" format:@"unmarkText threw before clearing mark"];
    }
    if (_markedRange.location != NSNotFound) {
        _cursor = NSMaxRange(_markedRange);
        _markedRange = NSMakeRange(NSNotFound, 0);
    }
    if (_switchDocOnNextUnmark) {
        _switchDocOnNextUnmark = NO;
        _documentIdentifier = [NSUUID UUID];
        [_storage setString:@"新框"];
        _cursor = _storage.length;
    }
    if (_onUnmarkText) {
        void (^hook)(void) = _onUnmarkText;
        _onUnmarkText = nil;
        hook();
    }
    if (_failNextUnmark) {
        _failNextUnmark = NO;
        [NSException raise:@"SimulatedProxyError" format:@"unmarkText threw after commit"];
    }
}

- (void)insertText:(NSString *)text {
    if (!text.length) return;
    if (_failNextInsert) {
        _failNextInsert = NO;
        [NSException raise:@"SimulatedProxyError" format:@"insertText failed"];
    }
    // Strict W3C / WKWebView ProseMirror invariant: insertText must NEVER fire while an IME composition is unclosed!
    assert(_markedRange.location == NSNotFound);
    if (_markedRange.location != NSNotFound) {
        [_storage replaceCharactersInRange:_markedRange withString:text];
        _cursor = _markedRange.location + text.length;
        _markedRange = NSMakeRange(NSNotFound, 0);
    } else {
        [_storage insertString:text atIndex:_cursor];
        _cursor += text.length;
    }
    if (_onInsertText) {
        void (^hook)(void) = _onInsertText;
        _onInsertText = nil;
        hook();
    }
}

- (void)deleteBackward {
    if (_markedRange.location != NSNotFound) {
        if (_markedRange.length > 0) {
            [_storage deleteCharactersInRange:NSMakeRange(NSMaxRange(_markedRange) - 1, 1)];
            _markedRange.length -= 1;
            _cursor = NSMaxRange(_markedRange);
            if (_markedRange.length == 0) _markedRange = NSMakeRange(NSNotFound, 0);
        }
        return;
    }
    if (_cursor > 0) {
        [_storage deleteCharactersInRange:NSMakeRange(_cursor - 1, 1)];
        _cursor -= 1;
    }
    if (_switchDocOnNextDeleteBackward) {
        _switchDocOnNextDeleteBackward = NO;
        _documentIdentifier = [NSUUID UUID];
        [_storage setString:@"B:abc"];
        _cursor = _storage.length;
        _markedRange = NSMakeRange(NSNotFound, 0);
    }
}

- (void)adjustTextPositionByCharacterOffset:(NSInteger)offset {
    NSInteger next = (NSInteger)_cursor + offset;
    if (next < 0) next = 0;
    if (next > (NSInteger)_storage.length) next = (NSInteger)_storage.length;
    _cursor = (NSUInteger)next;
}
@end

// Proxy wrapper omitting optional UITextInputTraits `-isSecureTextEntry` selector to verify fail-closed privacy handling.
@interface NoSecureSelectorProxy : NSObject
@property(nonatomic, strong) MockDocumentProxy *target;
@end
@implementation NoSecureSelectorProxy
- (BOOL)respondsToSelector:(SEL)aSelector {
    if (aSelector == @selector(isSecureTextEntry)) return NO;
    return [super respondsToSelector:aSelector] || [_target respondsToSelector:aSelector];
}
- (id)forwardingTargetForSelector:(SEL)aSelector {
    if (aSelector == @selector(isSecureTextEntry)) return nil;
    return _target;
}
@end

#pragma mark - Testable KeyboardViewController Subclass

@interface TestableKeyboardVC : KeyboardViewController
@property(nonatomic, strong) MockDocumentProxy *mockProxy;
@property(nonatomic) BOOL mockNeedsGlobe;
@property(nonatomic) NSUInteger advanceInputModeCount;
@end

@implementation TestableKeyboardVC
- (id<UITextDocumentProxy>)textDocumentProxy { return _mockProxy; }
- (BOOL)needsInputModeSwitchKey { return _mockNeedsGlobe; }
- (void)advanceToNextInputMode { _advanceInputModeCount++; }
- (void)handleInputModeListFromView:(UIView *)view withEvent:(UIEvent *)event {
    (void)view; (void)event;
    _advanceInputModeCount++;
}
@end

#pragma mark - Touch & Button Driving Helpers

@interface FakeTouch : UITouch {
@public
    CGPoint _pt;
    UIView *_targetView;
    UITouchPhase _customPhase;
}
@end

@implementation FakeTouch
- (CGPoint)locationInView:(UIView *)view {
    if (!view || view == _targetView) return _pt;
    return [_targetView convertPoint:_pt toView:view];
}
- (UITouchPhase)phase { return _customPhase; }
@end

static UIView *findByClass(UIView *root, Class cls) {
    if ([root isKindOfClass:cls]) return root;
    for (UIView *sub in root.subviews) {
        UIView *hit = findByClass(sub, cls);
        if (hit) return hit;
    }
    return nil;
}

static UIView *findByID(UIView *root, NSString *ident) {
    if ([root.accessibilityIdentifier isEqualToString:ident]) return root;
    for (UIView *sub in root.subviews) {
        UIView *hit = findByID(sub, ident);
        if (hit) return hit;
    }
    return nil;
}

static CGRect keyFrameInGrid(QPKeyGridView *grid, NSString *ident) {
    for (id el in grid.accessibilityElements) {
        if ([el isKindOfClass:UIAccessibilityElement.class]) {
            UIAccessibilityElement *ae = (UIAccessibilityElement *)el;
            if ([ae.accessibilityIdentifier isEqualToString:ident]) {
                return ae.accessibilityFrameInContainerSpace;
            }
        }
    }
    return CGRectZero;
}

static void tapGridPoint(QPKeyGridView *grid, CGPoint pt) {
    FakeTouch *t = [FakeTouch new];
    t->_pt = pt;
    t->_targetView = grid;
    NSSet *set = [NSSet setWithObject:t];
    t->_customPhase = UITouchPhaseBegan;
    [grid touchesBegan:set withEvent:nil];
    t->_customPhase = UITouchPhaseEnded;
    [grid touchesEnded:set withEvent:nil];
}

static void tapGridKey(QPKeyGridView *grid, NSString *ident) {
    CGRect f = keyFrameInGrid(grid, ident);
    if (CGRectIsEmpty(f)) {
        fprintf(stderr, "FATAL: Missing key accessibility element '%s'\n", ident.UTF8String);
        abort();
    }
    tapGridPoint(grid, CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f)));
}

static void fireControlEvent(UIControl *ctrl, UIControlEvents ev) {
    for (id target in ctrl.allTargets) {
        NSArray<NSString *> *actions = [ctrl actionsForTarget:target forControlEvent:ev];
        for (NSString *selName in actions) {
            SEL sel = NSSelectorFromString(selName);
            NSMethodSignature *sig = [target methodSignatureForSelector:sel];
            if (!sig) continue;
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            inv.target = target;
            inv.selector = sel;
            if (sig.numberOfArguments >= 3) {
                UIControl *arg2 = ctrl;
                [inv setArgument:&arg2 atIndex:2];
            }
            [inv invoke];
        }
    }
}

static void tapUIButton(UIView *root, NSString *ident) {
    UIView *v = findByID(root, ident);
    if (![v isKindOfClass:UIButton.class]) {
        fprintf(stderr, "FATAL: Missing UIButton '%s'\n", ident.UTF8String);
        abort();
    }
    fireControlEvent((UIButton *)v, UIControlEventTouchUpInside);
}

static void pumpRunLoop(NSTimeInterval seconds) {
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

static void renderReferencePreview(NSString *outPath, BOOL dark, Session *s, BOOL composing, BOOL showExpanded, BOOL singleTopOnly) {
    CGFloat W = 393.0, barH = 50.0, gridH = 212.0, H = barH + gridH; // 393 x 262 = 3:2 exact!
    QPKeyboardTheme *theme = [QPKeyboardTheme themeForDark:dark];

    UIView *root = [[UIView alloc] initWithFrame:CGRectMake(0, 0, W, H)];
    root.backgroundColor = theme.keyboardBackground;

    NSArray<Candidate *> *cands = s.items;
    if (singleTopOnly && cands.count > 1) {
        cands = @[cands.firstObject];
    }

    QPCandidateBarView *bar = [[QPCandidateBarView alloc] initWithFrame:CGRectMake(0, 0, W, barH)];
    bar.theme = theme;
    bar.expanded = showExpanded;
    [bar layoutSubviews];
    [bar updateWithCandidates:cands predicting:s.predicting preedit:s.preedit];
    [root addSubview:bar];

    if (showExpanded) {
        QPExpandedCandidatesView *exp = [[QPExpandedCandidatesView alloc] initWithFrame:CGRectMake(0, barH, W, gridH)];
        exp.theme = theme;
        [exp layoutSubviews];
        [exp reloadWithCandidates:s.items];
        [root addSubview:exp];
    } else {
        QPKeyGridView *grid = [[QPKeyGridView alloc] initWithFrame:CGRectMake(0, barH, W, gridH)];
        grid.theme = theme;
        grid.showsGlobeKey = NO;
        grid.composing = composing;
        grid.returnTitle = @"确认";
        grid.returnProminent = YES;
        [grid layoutSubviews];
        [root addSubview:grid];
    }

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 4.0;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(W, H) format:fmt];
    UIImage *img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [root.layer renderInContext:ctx.CGContext];
    }];
    NSData *png = UIImagePNGRepresentation(img);
    assert([png writeToFile:outPath atomically:YES]);
}

static int runVerifyIOSMain(int argc, char *argv[]) {
    @autoreleasepool {
        assert(argc == 3);
        Method origDeadline = class_getInstanceMethod(SmartRanker.class, NSSelectorFromString(@"rankingDeadline"));
        IMP prodDeadlineIMP = origDeadline ? method_getImplementation(origDeadline) : NULL;
        if (origDeadline) method_setImplementation(origDeadline, (IMP)testSimulatorRankingDeadline);
        NSString *dataDir = @(argv[1]);
        NSString *outDir = @(argv[2]);

#ifdef QINGPIN_TESTING
        NSURL *isolatedRoot = [NSURL fileURLWithPath:[outDir stringByAppendingPathComponent:
                                                      [NSString stringWithFormat:@"isolated-container-%d", getpid()]]
                                         isDirectory:YES];
        NSString *isolatedSuite = [NSString stringWithFormat:@"local.inputmethod.QingPin.verify.%d", getpid()];
        [QPSharedConfig configureTestingContainerRoot:isolatedRoot suiteName:isolatedSuite];
#endif

        // Ensure KeyboardViewController finds QingPinData at bundlePath/QingPinData via symlink in outDir test bundle.
        NSBundle *mainBundle = NSBundle.mainBundle;
        NSString *bundleDataLink = [mainBundle.bundlePath stringByAppendingPathComponent:@"QingPinData"];
        [NSFileManager.defaultManager removeItemAtPath:bundleDataLink error:nil];
        [NSFileManager.defaultManager createSymbolicLinkAtPath:bundleDataLink withDestinationPath:dataDir error:nil];
        QPSharedConfig.themeIdentifier = @"default";
        QPSharedConfig.keyboardLayoutMode = QPKeyboardLayout26Key;
        QPSharedConfig.smartRankingEnabled = YES;
        QPSharedConfig.correctionsEnabled = YES;
        QPSharedConfig.predictionsEnabled = YES;
        QPSharedConfig.doubleSpacePeriodEnabled = YES;
        QPSharedConfig.learningPaused = NO;
        [[QPSharedConfig openLearnedStore] erase];

        double baseMem = footprintMiB();
        TestableKeyboardVC *vc = [TestableKeyboardVC new];
        MockDocumentProxy *proxy = [MockDocumentProxy new];
        vc.mockProxy = proxy;
        vc.mockNeedsGlobe = NO;
        UIWindow *hostWindow = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 393.0, 262.0)];
        vc.view.frame = hostWindow.bounds;
        if (vc.inputView) vc.inputView.frame = hostWindow.bounds;
        [hostWindow addSubview:vc.view];
        hostWindow.hidden = NO;
        [vc viewWillAppear:NO];
        [vc.view setNeedsLayout];
        [vc.view layoutIfNeeded];
        [vc viewDidLayoutSubviews];

        // Wait up to 3s for 8M SmartRanker background warm-up.
        Session *warmSession = [vc valueForKey:@"_session"];
        for (int i = 0; i < 60 && !warmSession.ranker.ready; ++i) pumpRunLoop(0.05);
        assert(warmSession.ranker.ready);
        double activeMem = footprintMiB();
        printf("1. KeyboardViewController + 8M model loaded: %.2f -> %.2f MiB (delta %.2f MiB)\n",
               baseMem, activeMem, activeMem - baseMem);
        assert(activeMem < 52.0);

        UIView *container = vc.inputView ?: vc.view;
        QPKeyGridView *grid = (QPKeyGridView *)findByClass(container, QPKeyGridView.class);
        QPCandidateBarView *bar = (QPCandidateBarView *)findByClass(container, QPCandidateBarView.class);
        QPExpandedCandidatesView *exp = (QPExpandedCandidatesView *)findByClass(container, QPExpandedCandidatesView.class);
        assert(grid && bar && exp);

        auto typeWord = ^(NSString *s) {
            for (NSUInteger i = 0; i < s.length; ++i) {
                NSString *ch = [s substringWithRange:NSMakeRange(i, 1)];
                tapGridKey(grid, [NSString stringWithFormat:@"key_%@", ch]);
            }
            pumpRunLoop(0.075);
        };

        // TEST 1: All 26 letter keys in English mode (verifies every single Q..M key frame & output!)
        tapGridKey(grid, @"key_lang");
        assert(grid.englishMode == YES);
        NSString *alphabet = @"qwertyuiopasdfghjklzxcvbnm";
        typeWord(alphabet);
        assert([proxy.storage isEqualToString:alphabet]);
        printf("2. All 26 English lowercase letter keys (q..m) verified OK\n");

        // TEST 2: Shift single-tap (QPShiftOnce) & double-tap Caps Lock (QPShiftCaps) + Backspace
        [proxy reset];
        tapGridKey(grid, @"key_shift");
        assert(grid.shiftState == QPShiftOnce);
        tapGridKey(grid, @"key_H");
        assert(grid.shiftState == QPShiftLower);
        tapGridKey(grid, @"key_i");
        tapGridKey(grid, @"key_z");
        tapGridKey(grid, @"key_backspace");
        assert([proxy.storage isEqualToString:@"Hi"]);

        // Double-tap Shift -> Caps Lock
        tapGridKey(grid, @"key_shift");
        tapGridKey(grid, @"key_shift");
        assert(grid.shiftState == QPShiftCaps);
        tapGridKey(grid, @"key_O");
        tapGridKey(grid, @"key_K");
        assert([proxy.storage isEqualToString:@"HiOK"]);
        tapGridKey(grid, @"key_shift");
        assert(grid.shiftState == QPShiftLower);
        printf("3. Shift single-tap, double-tap Caps Lock, and Backspace verified OK\n");

        // Switch back to Chinese mode
        tapGridKey(grid, @"key_lang");
        assert(grid.englishMode == NO);

        // TEST 3: Full Pinyin sentence + inline marked text + '选词' commit (verifies NO preedit duplication!)
        [proxy reset];
        typeWord(@"nihaoshijie");
        assert(grid.composing == YES);
        assert([proxy.markedSubstring isEqualToString:@"ni hao shi jie"]);
        assert(!CGRectIsEmpty(keyFrameInGrid(grid, @"key_apostrophe"))); // Row 3 left morphs to '分词'
        tapGridKey(grid, @"key_space"); // '选词'
        assert([proxy.storage isEqualToString:@"你好世界"]);
        assert(proxy.markedRange.location == NSNotFound);
        assert(grid.composing == NO);
        assert(!CGRectIsEmpty(keyFrameInGrid(grid, @"key_shift"))); // Row 3 left returns to Shift
        printf("4. Full Pinyin inline preedit & '选词' commit (zero residual preedit) verified OK\n");

        // TEST 4: Segmented partial candidate selection (nihaoshijie -> pick '你好' -> tap '选词' '世界')
        [proxy reset];
        typeWord(@"nihaoshijie");
        tapUIButton(bar, @"cand_1");
        pumpRunLoop(0.03);
        assert([proxy.documentContextBeforeInput isEqualToString:@"你好"]);
        assert([proxy.markedSubstring isEqualToString:@"shi jie"]);
        tapGridKey(grid, @"key_space");
        assert([proxy.storage isEqualToString:@"你好世界"]);
        assert(proxy.markedRange.location == NSNotFound);
        printf("5. Multi-step segmented candidate selection ('你好' + '世界') verified OK\n");

        // TEST 5: 8M pure initials ('qbwjcyx' -> '请帮我检查一下') & keyboard typo ('woxiangchifna' -> '我想吃饭')
        [proxy reset];
        typeWord(@"qbwjcyx");
        tapGridKey(grid, @"key_space");
        assert([proxy.storage isEqualToString:@"请帮我检查一下"]);

        [proxy reset];
        typeWord(@"woxiangchifna");
        pumpRunLoop(0.06);
        tapGridKey(grid, @"key_space");
        assert([proxy.storage isEqualToString:@"我想吃饭"]);
        printf("6. 8M initials beam search ('请帮我检查一下') & typo repair ('我想吃饭') verified OK\n");

        // TEST 6: 32-char Contextual 8M Disambiguation ('病毒发生了变异' vs '这段代码编译')
        [proxy reset];
        typeWord(@"bingdufashengle");
        tapGridKey(grid, @"key_space");
        typeWord(@"bianyi");
        tapGridKey(grid, @"key_space");
        assert([proxy.storage isEqualToString:@"病毒发生了变异"]);

        [proxy reset];
        typeWord(@"zheduandaima");
        tapGridKey(grid, @"key_space");
        typeWord(@"bianyi");
        tapGridKey(grid, @"key_space");
        assert([proxy.storage isEqualToString:@"这段代码编译"]);
        printf("7. 32-char contextual disambiguation ('变异' vs '编译') verified OK\n");

        // TEST 7: '分词' (apostrophe) button: x, i, 分词, a, n -> 'xi'an' -> '西安'
        [proxy reset];
        typeWord(@"xi");
        tapGridKey(grid, @"key_apostrophe");
        assert([proxy.markedSubstring isEqualToString:@"xi'"]);
        typeWord(@"an");
        assert([proxy.markedSubstring isEqualToString:@"xi'an"]);
        tapGridKey(grid, @"key_space");
        assert([proxy.storage isEqualToString:@"西安"]);
        printf("8. '分词' syllable delimiter button ('xi\\'an' -> '西安') verified OK\n");

        // TEST 8: '确认' / '换行' Return button (raw English commit while composing + newline when idle)
        [proxy reset];
        typeWord(@"qingpin");
        tapGridKey(grid, @"key_return"); // '确认'
        assert([proxy.storage isEqualToString:@"qingpin"]);
        assert(proxy.markedRange.location == NSNotFound && !grid.composing);
        tapGridKey(grid, @"key_return"); // '换行'
        assert([proxy.storage isEqualToString:@"qingpin\n"]);
        printf("9. '确认' raw commit & '换行' newline Return button verified OK\n");

        // TEST 9: Backspace during composition (deleting all letters clears marked text cleanly)
        [proxy reset];
        typeWord(@"nh");
        assert(grid.composing && [proxy.markedSubstring isEqualToString:@"nh"]);
        tapGridKey(grid, @"key_backspace");
        assert(grid.composing && [proxy.markedSubstring isEqualToString:@"n"]);
        tapGridKey(grid, @"key_backspace");
        assert(!grid.composing && proxy.storage.length == 0 && proxy.markedRange.location == NSNotFound);
        printf("10. Backspace composition step-down & clean empty transition verified OK\n");

        // TEST 10: Expanded Candidates drawer ('⌄' expand, sidebar '⌫', sidebar '⌃' collapse, sidebar '重输', grid pick)
        [proxy reset];
        typeWord(@"shijie");
        tapUIButton(bar, @"cand_expand");
        assert(!exp.hidden && grid.hidden && bar.expanded);
        tapUIButton(exp, @"exp_delete"); // 'shiji'
        assert([proxy.markedSubstring isEqualToString:@"shi ji"]);
        tapUIButton(exp, @"exp_collapse");
        assert(exp.hidden && !grid.hidden && !bar.expanded);
        typeWord(@"e"); // back to 'shijie'
        tapUIButton(bar, @"cand_expand");
        tapUIButton(exp, @"exp_cand_0"); // '世界'
        assert([proxy.storage isEqualToString:@"世界"] && exp.hidden && !grid.hidden);

        typeWord(@"ceshi");
        tapUIButton(bar, @"cand_expand");
        tapUIButton(exp, @"exp_clear"); // '重输'
        assert([proxy.storage isEqualToString:@"世界"] && proxy.markedRange.location == NSNotFound && exp.hidden);
        // Verify all UIScrollViews disable automatic safe-area insets and iOS 26+ UIScrollEdgeEffect blur pockets!
        for (UIView *container in @[bar, exp]) {
            for (UIView *card in container.subviews) {
                for (UIView *sub in card.subviews) {
                    if ([sub isKindOfClass:UIScrollView.class]) {
                        UIScrollView *sv = (UIScrollView *)sub;
                        assert(sv.contentInsetAdjustmentBehavior == UIScrollViewContentInsetAdjustmentNever);
                        assert(UIEdgeInsetsEqualToEdgeInsets(sv.adjustedContentInset, UIEdgeInsetsZero));
                        SEL topSel = NSSelectorFromString(@"topEdgeEffect");
                        if ([sv respondsToSelector:topSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                            id eff = [sv performSelector:topSel];
#pragma clang diagnostic pop
                            assert([[eff valueForKey:@"hidden"] boolValue] == YES);
                        }
                    }
                }
            }
        }
        printf("11. Expanded candidate drawer & scroll edge-effect suppression verified OK\n");

        // TEST 11: Idle quick punctuation bar (including smart quotes “” cursor positioning!) + 123 & #+= pages
        [proxy reset];
        typeWord(@"nihao");
        // Switch directly to 123 while composing 'nihao' and tap '，' -> must commit '你好，', NOT 'nihao，'!
        tapGridKey(grid, @"key_page_123");
        assert(grid.page == QPKeyPageNumbers);
        tapGridKey(grid, @"key_，");
        assert([proxy.storage isEqualToString:@"你好，"]);
        for (NSString *d in @[@"2", @"0", @"2", @"6"]) {
            tapGridKey(grid, [NSString stringWithFormat:@"key_%@", d]);
        }
        tapGridKey(grid, @"key_page_#+=");
        assert(grid.page == QPKeyPageSymbols);
        tapGridKey(grid, @"key_【");
        tapGridKey(grid, @"key_+");
        tapGridKey(grid, @"key_】");
        tapGridKey(grid, @"key_page_123");
        assert(grid.page == QPKeyPageNumbers);
        tapGridKey(grid, @"key_page_拼音");
        assert(grid.page == QPKeyPageLetters);
        assert([proxy.storage isEqualToString:@"你好，2026【+】"]);

        // Exhaustively tap EVERY character key on Chinese 123 page & #+= page to verify 100% of buttons!
        [proxy reset];
        tapGridKey(grid, @"key_page_123");
        NSArray<NSString *> *cn123Keys = @[@"1",@"2",@"3",@"4",@"5",@"6",@"7",@"8",@"9",@"0",
                                           @"-",@"/",@"：",@"；",@"（",@"）",@"¥",@"@",@"“",@"”",
                                           @"。",@"，",@"、",@"？",@"！",@"."];
        for (NSString *k in cn123Keys) {
            tapGridKey(grid, [NSString stringWithFormat:@"key_%@", k]);
        }
        assert([proxy.storage isEqualToString:[cn123Keys componentsJoinedByString:@""]]);

        [proxy reset];
        tapGridKey(grid, @"key_page_#+=");
        NSArray<NSString *> *cnSymKeys = @[@"【",@"】",@"｛",@"｝",@"#",@"%",@"^",@"*",@"+",@"=",
                                           @"_",@"—",@"\\",@"|",@"～",@"《",@"》",@"$",@"&",@"·",
                                           @"…",@"，",@"、",@"？",@"！",@"'"];
        for (NSString *k in cnSymKeys) {
            tapGridKey(grid, [NSString stringWithFormat:@"key_%@", k]);
        }
        assert([proxy.storage isEqualToString:[cnSymKeys componentsJoinedByString:@""]]);
        tapGridKey(grid, @"key_page_拼音");
        assert(grid.page == QPKeyPageLetters);

        // Test smart quotes “” in quick bar: inserts “” and places cursor inside!
        [proxy reset];
        tapUIButton(bar, @"quick_6"); // “”
        typeWord(@"hao");
        tapGridKey(grid, @"key_space");
        assert([proxy.storage isEqualToString:@"“好”"]);
        printf("12. Quick punctuation, smart quotes, 123 page, #+= page, and auto-commit on page switch verified OK\n");

        // TEST 12: Double-space period ('。') & Spacebar trackpad cursor sliding
        [proxy reset];
        typeWord(@"nihao");
        tapGridKey(grid, @"key_space"); // '你好'
        tapGridKey(grid, @"key_space"); // '你好 '
        tapGridKey(grid, @"key_space"); // double-space -> '你好。'
        assert([proxy.storage isEqualToString:@"你好。"]);

        // Slide finger left on Spacebar (> 16pt triggers trackpad, -18pt moves cursor -2? -9pt moves -1 before '。')
        CGRect spRect = keyFrameInGrid(grid, @"key_space");
        FakeTouch *st = [FakeTouch new];
        st->_targetView = grid;
        st->_pt = CGPointMake(CGRectGetMidX(spRect), CGRectGetMidY(spRect));
        NSSet *sset = [NSSet setWithObject:st];
        st->_customPhase = UITouchPhaseBegan;
        [grid touchesBegan:sset withEvent:nil];
        st->_pt.x -= 20.0; // activates trackpad (>16pt) and anchors
        st->_customPhase = UITouchPhaseMoved;
        [grid touchesMoved:sset withEvent:nil];
        st->_pt.x -= 10.0; // moves cursor -1 (between '好' and '。')
        [grid touchesMoved:sset withEvent:nil];
        st->_customPhase = UITouchPhaseEnded;
        [grid touchesEnded:sset withEvent:nil];
        assert(proxy.cursor == 2); // right before '。'
        typeWord(@"ya");
        tapGridKey(grid, @"key_space");
        assert([proxy.storage isEqualToString:@"你好呀。"]);
        printf("13. Double-space period ('。') & Spacebar trackpad cursor sliding verified OK\n");

        // TEST 13: Default hides redundant in-keyboard Globe ('🌐'); verify anti-mistouch guard zones & optional Globe single-fire
        assert(grid.showsGlobeKey == NO);
        // Verify 'm' vs '⌫' anti-mistouch guard: tapping 1pt left of '⌫' visual border (7pt right of 'm') resolves to 'm', NOT '⌫'!
        CGRect delFrame = keyFrameInGrid(grid, @"key_backspace");
        CGRect mFrame = keyFrameInGrid(grid, @"key_m");
        CGPoint gapNearDel = CGPointMake(CGRectGetMinX(delFrame) - 1.0, CGRectGetMidY(mFrame));
        FakeTouch *mt = [FakeTouch new];
        mt->_targetView = grid;
        mt->_pt = gapNearDel;
        NSSet *mset = [NSSet setWithObject:mt];
        mt->_customPhase = UITouchPhaseBegan;
        [grid touchesBegan:mset withEvent:nil];
        mt->_customPhase = UITouchPhaseEnded;
        [grid touchesEnded:mset withEvent:nil];
        assert(grid.composing); // typed 'm' instead of deleting!
        tapGridKey(grid, @"key_backspace"); // clean up 'm'

        // Verify Bayesian Touch Pinyin transition arbitration: after 'g', border tap slightly toward 'i' between U|I snaps to 'u'!
        typeWord(@"g");
        CGRect uFrame = keyFrameInGrid(grid, @"key_u");
        CGRect iFrame = keyFrameInGrid(grid, @"key_i");
        CGFloat uiBorderTowardI = (CGRectGetMaxX(uFrame) + CGRectGetMinX(iFrame)) * 0.5 + 3.0;
        FakeTouch *bt = [FakeTouch new];
        bt->_targetView = grid;
        bt->_pt = CGPointMake(uiBorderTowardI, CGRectGetMidY(uFrame));
        NSSet *bset = [NSSet setWithObject:bt];
        bt->_customPhase = UITouchPhaseBegan;
        [grid touchesBegan:bset withEvent:nil];
        bt->_customPhase = UITouchPhaseEnded;
        [grid touchesEnded:bset withEvent:nil];
        assert([proxy.markedSubstring isEqualToString:@"gu"]);
        tapGridKey(grid, @"key_backspace");
        tapGridKey(grid, @"key_backspace");

        // Also test optional showsGlobeKey=YES single-fire deduplication:
        grid.showsGlobeKey = YES;
        [grid layoutIfNeeded];
        NSUInteger beforeGlobe = vc.advanceInputModeCount;
        typeWord(@"ok");
        UIButton *globeBtn = nil;
        for (UIView *sub in grid.subviews) {
            if ([sub isKindOfClass:UIButton.class]) { globeBtn = (UIButton *)sub; break; }
        }
        assert(globeBtn && !globeBtn.hidden);
        fireControlEvent(globeBtn, UIControlEventAllTouchEvents);
        fireControlEvent(globeBtn, UIControlEventAllTouchEvents);
        fireControlEvent(globeBtn, UIControlEventAllTouchEvents);
        assert([proxy.storage isEqualToString:@"你好呀ok。"]);
        assert(vc.advanceInputModeCount == beforeGlobe + 1);
        grid.showsGlobeKey = NO;

        // Verify viewWillDisappear / viewDidDisappear clean teardown & viewWillAppear recovery:
        typeWord(@"ni");
        assert(grid.composing && proxy.markedRange.location != NSNotFound);
        [vc viewWillDisappear:NO];
        [vc viewDidDisappear:NO];
        assert(!grid.composing && proxy.markedRange.location == NSNotFound);
        [vc viewWillAppear:NO];

        // Verify Email/URL field auto-English -> Default field auto-restores Chinese mode:
        proxy.keyboardType = UIKeyboardTypeEmailAddress;
        [vc viewWillAppear:NO];
        assert(grid.englishMode == YES);
        proxy.keyboardType = UIKeyboardTypeDefault;
        [vc viewWillAppear:NO];
        assert(grid.englishMode == NO);
        printf("14. Globe single-fire deduplication, disappearance teardown & keyboardType auto-restore verified OK\n");

        // TEST 15: Top-row Q-P swipe-up digits (1-9, 0), Backspace swipe-left clear, Return long-press newline, Candidate Pin/Forget menu!
        [proxy reset];
        typeWord(@"nihao");
        // Swipe up on 'e' while composing 'nihao' -> auto-commits '你好' + '3'!
        {
            CGRect eRect = keyFrameInGrid(grid, @"key_e");
            FakeTouch *ft = [FakeTouch new];
            ft->_targetView = grid;
            ft->_pt = CGPointMake(CGRectGetMidX(eRect), CGRectGetMidY(eRect));
            NSSet *fset = [NSSet setWithObject:ft];
            ft->_customPhase = UITouchPhaseBegan;
            [grid touchesBegan:fset withEvent:nil];
            ft->_pt.y -= 24.0;
            ft->_customPhase = UITouchPhaseMoved;
            [grid touchesMoved:fset withEvent:nil];
            ft->_customPhase = UITouchPhaseEnded;
            [grid touchesEnded:fset withEvent:nil];
        }
        assert([proxy.storage isEqualToString:@"你好3"]);

        // Swipe up across all 10 top-row keys Q..P -> "1234567890"
        [proxy reset];
        for (NSString *k in @[@"q",@"w",@"e",@"r",@"t",@"y",@"u",@"i",@"o",@"p"]) {
            CGRect kr = keyFrameInGrid(grid, [NSString stringWithFormat:@"key_%@", k]);
            FakeTouch *ft = [FakeTouch new];
            ft->_targetView = grid;
            ft->_pt = CGPointMake(CGRectGetMidX(kr), CGRectGetMidY(kr));
            NSSet *fset = [NSSet setWithObject:ft];
            ft->_customPhase = UITouchPhaseBegan;
            [grid touchesBegan:fset withEvent:nil];
            ft->_pt.y -= 22.0;
            ft->_customPhase = UITouchPhaseMoved;
            [grid touchesMoved:fset withEvent:nil];
            ft->_customPhase = UITouchPhaseEnded;
            [grid touchesEnded:fset withEvent:nil];
        }
        assert([proxy.storage isEqualToString:@"1234567890"]);

        // Backspace swipe-left clears entire unconfirmed pinyin string without touching committed text!
        typeWord(@"nihaoshijie");
        assert(grid.composing && proxy.markedRange.location != NSNotFound);
        {
            CGRect delRect = keyFrameInGrid(grid, @"key_backspace");
            FakeTouch *dt = [FakeTouch new];
            dt->_targetView = grid;
            dt->_pt = CGPointMake(CGRectGetMidX(delRect), CGRectGetMidY(delRect));
            NSSet *dset = [NSSet setWithObject:dt];
            dt->_customPhase = UITouchPhaseBegan;
            [grid touchesBegan:dset withEvent:nil];
            dt->_pt.x -= 30.0;
            dt->_customPhase = UITouchPhaseMoved;
            [grid touchesMoved:dset withEvent:nil];
            dt->_customPhase = UITouchPhaseEnded;
            [grid touchesEnded:dset withEvent:nil];
        }
        assert(!grid.composing && proxy.markedRange.location == NSNotFound);
        assert([proxy.storage isEqualToString:@"1234567890"]);

        // Long-press Return in UIReturnKeySend (WeChat chat box) inserts '\r' newline without double-sending on lift!
        proxy.returnKeyType = UIReturnKeySend;
        [vc viewWillAppear:NO];
        {
            CGRect retRect = keyFrameInGrid(grid, @"key_return");
            FakeTouch *rt = [FakeTouch new];
            rt->_targetView = grid;
            rt->_pt = CGPointMake(CGRectGetMidX(retRect), CGRectGetMidY(retRect));
            NSSet *rset = [NSSet setWithObject:rt];
            rt->_customPhase = UITouchPhaseBegan;
            [grid touchesBegan:rset withEvent:nil];
            pumpRunLoop(0.40); // triggers 0.36s hold timer
            rt->_customPhase = UITouchPhaseEnded;
            [grid touchesEnded:rset withEvent:nil];
        }
        assert([proxy.storage isEqualToString:@"1234567890\r"]);
        proxy.returnKeyType = UIReturnKeyDefault;
        [vc viewWillAppear:NO];

        // Candidate long-press [置顶 | 删词] menu:
        typeWord(@"ceshi");
        [(id<QPCandidateBarDelegate>)vc candidateBar:bar didLongPressCandidate:nil atIndex:1 sourceView:bar];
        tapUIButton(vc.view, @"cand_action_pin");
        assert([proxy.markedSubstring isEqualToString:@"ce shi"]);
        [(id<QPCandidateBarDelegate>)vc candidateBar:bar didLongPressCandidate:nil atIndex:0 sourceView:bar];
        tapUIButton(vc.view, @"cand_action_forget");
        tapGridKey(grid, @"key_space");
        pumpRunLoop(1.35); // allow action toast to dismiss cleanly
        printf("15. Swipe-up digits (1-0), Backspace swipe-clear, WeChat long-press newline & Pin/Forget menu verified OK\n");

        // TEST 16: Verify Keyboard Extension single-slot theme switching footprint across all 6 textured themes!
        {
            double preThemeMem = footprintMiB();
            NSArray<NSString *> *customThemes = @[@"Typewriter", @"Mechanical", @"Pebble", @"LiquidGlass", @"Washi", @"Timber"];
            for (NSString *tid in customThemes) {
                @autoreleasepool {
                    QPSharedConfig.themeIdentifier = tid;
                    pumpRunLoop(0.01);
                    assert([grid.theme.identifier isEqualToString:tid]);
                    assert(grid.theme.isTextured);
                    assert(grid.theme.backgroundImage != nil && grid.theme.candidateImage != nil);
                    assert(grid.theme.letterKeyImage != nil && grid.theme.functionKeyImage != nil);
                    assert(grid.theme.selectKeyImage != nil && grid.theme.confirmKeyImage != nil);
                    UIGraphicsBeginImageContextWithOptions(CGSizeMake(393.0, 212.0), YES, 2.0);
                    [grid drawRect:grid.bounds];
                    UIGraphicsEndImageContext();
                }
            }
            double extThemedMem = footprintMiB();
            double themeDelta = extThemedMem - preThemeMem;
            printf("16. KeyboardViewController across all 6 textured themes: %.2f -> %.2f MiB (delta %+.2f MiB)\n",
                   preThemeMem, extThemedMem, themeDelta);
            assert(themeDelta < 8.0);

            // Verify zero-permission in-keyboard theme picker button ('cand_theme') & render visual inspection PNG:
            QPSharedConfig.themeIdentifier = @"Typewriter";
            pumpRunLoop(0.01);
            double memBeforePicker = footprintMiB();
            tapUIButton(bar, @"cand_theme");
            UIView *picker = findByID(container, @"kbd_theme_picker");
            assert(picker && !picker.hidden && grid.hidden && bar.themePickerOpen);
            double memDuringPicker = footprintMiB();
            printf("   In-keyboard HD theme picker open: %.2f -> %.2f MiB (delta %+.2f MiB)\n",
                   memBeforePicker, memDuringPicker, memDuringPicker - memBeforePicker);
            assert(memDuringPicker - memBeforePicker < 9.0);
            {
                UIGraphicsImageRendererFormat *pfmt = [UIGraphicsImageRendererFormat defaultFormat];
                pfmt.scale = 3.0;
                pfmt.opaque = YES;
                UIGraphicsImageRenderer *pr = [[UIGraphicsImageRenderer alloc] initWithSize:container.bounds.size format:pfmt];
                UIImage *pimg = [pr imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
                    [container.layer renderInContext:rctx.CGContext];
                }];
                assert([UIImagePNGRepresentation(pimg) writeToFile:[outDir stringByAppendingPathComponent:@"ios-kbd-theme-picker.png"] atomically:YES]);
            }
            UIControl *mechCard = (UIControl *)findByID(picker, @"in_kbd_theme_Mechanical");
            assert(mechCard != nil);
            fireControlEvent(mechCard, UIControlEventTouchUpInside);
            assert(findByID(container, @"kbd_theme_picker") == nil && !grid.hidden && !bar.themePickerOpen);
            assert([grid.theme.identifier isEqualToString:@"Mechanical"]);
            QPSharedConfig.themeIdentifier = @"default";
        [[QPSharedConfig openLearnedStore] erase];
            pumpRunLoop(1.35);
        }

        // Render pixel-accurate Light & Dark reference comparison images!
        Engine *engine = [[Engine alloc] initWithPath:[dataDir stringByAppendingPathComponent:@"words.bin"]];
        SmartRanker *ranker = [[SmartRanker alloc] initWithContents:dataDir];
        ranker.enabled = YES;
        [ranker warmUp];
        for (int i = 0; i < 60 && !ranker.ready; ++i) pumpRunLoop(0.05);
        Session *s = [[Session alloc] initWithEngine:engine];
        s.ranker = ranker;
        s.refreshCandidates = ^(dispatch_block_t apply) { apply(); };
        for (NSUInteger i = 0; i < 7; ++i)
            [s key:0 characters:[@"qbwjcyx" substringWithRange:NSMakeRange(i, 1)] flags:0];
        pumpRunLoop(0.05);
        assert([s.items.firstObject.text isEqualToString:@"请帮我检查一下"]);

        renderReferencePreview([outDir stringByAppendingPathComponent:@"ios-ref-light.png"], NO, s, YES, NO, YES);
        renderReferencePreview([outDir stringByAppendingPathComponent:@"ios-ref-dark.png"], YES, s, YES, NO, YES);
        renderReferencePreview([outDir stringByAppendingPathComponent:@"ios-kbd-light.png"], NO, s, YES, NO, NO);
        renderReferencePreview([outDir stringByAppendingPathComponent:@"ios-kbd-dark.png"], YES, s, YES, NO, NO);

        [s clear];
        for (NSUInteger i = 0; i < 11; ++i)
            [s key:0 characters:[@"nihaoshijie" substringWithRange:NSMakeRange(i, 1)] flags:0];
        pumpRunLoop(0.04);
        renderReferencePreview([outDir stringByAppendingPathComponent:@"ios-kbd-expanded.png"], NO, s, YES, YES, NO);

        // Verify compact callout layer bounds (< 150x150pt instead of full-grid 5.8 MiB backing store):
        {
            CGRect eRect = keyFrameInGrid(grid, @"key_e");
            FakeTouch *ct = [FakeTouch new];
            ct->_targetView = grid;
            ct->_pt = CGPointMake(CGRectGetMidX(eRect), CGRectGetMidY(eRect));
            NSSet *cset = [NSSet setWithObject:ct];
            ct->_customPhase = UITouchPhaseBegan;
            [grid touchesBegan:cset withEvent:nil];
            for (UIView *sub in grid.subviews) {
                if ([NSStringFromClass(sub.class) isEqualToString:@"QPCalloutBubbleView"]) {
                    assert(!sub.hidden);
                    assert(CGRectGetWidth(sub.bounds) <= 140.0 && CGRectGetHeight(sub.bounds) <= 140.0);
                }
            }
            ct->_customPhase = UITouchPhaseCancelled;
            [grid touchesCancelled:cset withEvent:nil];
        }

        // Verify HomeViewController does NOT tear down _trialField on UITextInputCurrentInputModeDidChangeNotification!
        {
            HomeViewController *home = [HomeViewController new];
            home.view.frame = CGRectMake(0, 0, 440, 956);
            [home.view setNeedsLayout];
            [home.view layoutIfNeeded];
            UITextField *tf = (UITextField *)findByID(home.view, @"TrialInputField");
            assert(tf != nil && tf.superview != nil);
            UIView *origCard = tf.superview;
            [NSNotificationCenter.defaultCenter postNotificationName:UITextInputCurrentInputModeDidChangeNotification object:nil];
            [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationWillEnterForegroundNotification object:nil];
            assert(tf.superview == origCard);

            // Verify all 6 custom themes switch live via HomeViewController cards without detaching _trialField and render crisp previews!
            NSArray<NSString *> *customThemes = @[@"Typewriter", @"Mechanical", @"Pebble", @"LiquidGlass", @"Washi", @"Timber"];
            for (NSString *tid in customThemes) {
                @autoreleasepool {
                    UIView *card = findByID(home.view, [NSString stringWithFormat:@"theme_card_%@", tid]);
                    assert([card isKindOfClass:UIControl.class]);
                    fireControlEvent((UIControl *)card, UIControlEventTouchUpInside);
                    pumpRunLoop(0.02);
                    assert(tf.superview == origCard);
                    assert([QPSharedConfig.themeIdentifier isEqualToString:tid]);
                    assert([grid.theme.identifier isEqualToString:tid]);
                    assert(grid.theme.isTextured);

                    [proxy reset];
                    typeWord(@"qbwjcyx");
                    UIGraphicsImageRendererFormat *kfmt = [UIGraphicsImageRendererFormat defaultFormat];
                    kfmt.scale = 3.0;
                    kfmt.opaque = YES;
                    UIGraphicsImageRenderer *kr = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(393.0, 262.0) format:kfmt];
                    UIImage *kimg = [kr imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
                        [container.layer renderInContext:rctx.CGContext];
                    }];
                    NSString *kout = [outDir stringByAppendingPathComponent:[NSString stringWithFormat:@"ios-theme-%@.png", tid]];
                    assert([UIImagePNGRepresentation(kimg) writeToFile:kout atomically:YES]);
                    tapGridKey(grid, @"key_space");
                    assert([proxy.storage isEqualToString:@"请帮我检查一下"]);
                }
            }
            printf("17. HomeViewController live theme switching & all 6 theme renders verified OK\n");

            // Render HomeViewController snapshot showing active theme strip ('Timber' selected, then reset to 'default')
            @autoreleasepool {
                UIGraphicsImageRendererFormat *hfmt = [UIGraphicsImageRendererFormat defaultFormat];
                hfmt.scale = 2.0;
                hfmt.opaque = YES;
                UIGraphicsImageRenderer *hr = [[UIGraphicsImageRenderer alloc] initWithSize:home.view.bounds.size format:hfmt];
                UIImage *himg = [hr imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
                    [home.view.layer renderInContext:rctx.CGContext];
                }];
                assert([UIImagePNGRepresentation(himg) writeToFile:[outDir stringByAppendingPathComponent:@"ios-home-themes.png"] atomically:YES]);
            }

            UIView *defCard = findByID(home.view, @"theme_card_default");
            assert([defCard isKindOfClass:UIControl.class]);
            fireControlEvent((UIControl *)defCard, UIControlEventTouchUpInside);
            pumpRunLoop(0.02);
            assert([QPSharedConfig.themeIdentifier isEqualToString:@"default"]);
            assert(!grid.theme.isTextured);
        }

        // Verify Chrome ChatGPT ProseMirror streaming textDidChange: mid-composition (> 1.5s pause) never orphans markedRange!
        {
            [proxy reset];
            typeWord(@"nihao");
            assert(proxy.markedRange.location != NSNotFound);
            UIView *origCandBtn = findByID(bar, @"cand_0");
            assert(origCandBtn != nil);
            for (int i = 0; i < 25; ++i) {
                [vc textDidChange:nil];
            }
            assert(grid.composing && [proxy.markedSubstring isEqualToString:@"ni hao"]);
            assert(findByID(bar, @"cand_0") == origCandBtn); // zero button teardown churn!
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"你好"] && proxy.markedRange.location == NSNotFound);
        }

        // TEST 18: Audit regressions I1 (privacy/lifetime), I2 (100ms clear & cursor jump & partial window),
        // I3 (atomic commit exceptions), and I4 (TouchDown candidate lock across lateRanking)!
        {
            // I1: Under secureTextEntry, zero documentContextBefore/After reads, zero learned context,
            // and viewWillDisappear: scrubs pooled button titles and session state!
            [proxy reset];
            proxy.secureTextEntry = YES;
            [vc textWillChange:nil];
            [vc viewWillAppear:NO];
            proxy.contextReadCount = 0;
            typeWord(@"nihao");
            assert(proxy.contextReadCount == 0);
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"你好"] && proxy.contextReadCount == 0);
            // Double-space under secureTextEntry must NEVER read documentContextBeforeInput!
            tapGridKey(grid, @"key_space");
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"你好  "] && proxy.contextReadCount == 0);
            Session *vcSession = [vc valueForKey:@"_session"];
            assert(!vcSession.context.length);
            proxy.secureTextEntry = NO;
            [vc textWillChange:nil];
            [vc viewWillAppear:NO];

            // Pre-switch Space in Field A must NOT trigger double-space period in Field B!
            [proxy reset];
            [proxy insertText:@"旧"];
            tapGridKey(grid, @"key_space"); // arms _lastSpaceTime in Field A
            proxy.documentIdentifier = [NSUUID UUID];
            [proxy reset];
            [proxy insertText:@"新 "];
            [vc textDidChange:nil]; // switches to Field B, clearing _lastSpaceTime
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"新  "]);

            [proxy reset];
            typeWord(@"shijie");
            UIButton *cand0 = (UIButton *)findByID(bar, @"cand_0");
            assert(cand0 && [cand0 titleForState:UIControlStateNormal].length > 0);
            [vc viewWillDisappear:NO];
            for (UIView *sub in bar.subviews) {
                (void)sub;
            }
            assert([[cand0 titleForState:UIControlStateNormal] length] == 0);
            assert(!vcSession.raw.length && !vcSession.context.length);
            [vc viewWillAppear:NO];

            // I2a: Immediate 50ms/100ms Clear (x) button tap wipes preedit instead of waiting 420ms!
            [proxy reset];
            typeWord(@"nihao");
            assert(grid.composing && [proxy.markedSubstring isEqualToString:@"ni hao"]);
            [proxy reset]; // user taps field's native Clear (x) button < 100ms after typing!
            [vc textDidChange:nil];
            assert(!grid.composing && !vcSession.raw.length && findByID(bar, @"cand_0") == nil);

            // I2b: 100ms external cursor jump inside non-empty text closes preedit immediately!
            [proxy reset];
            [proxy insertText:@"前缀后缀"];
            proxy.cursor = 2; // between "前缀" and "后缀"
            typeWord(@"ni");
            assert(grid.composing);
            proxy.markedRange = NSMakeRange(NSNotFound, 0);
            proxy.cursor = 0; // user taps front of field < 100ms after typing
            [vc textDidChange:nil];
            assert(!grid.composing && !vcSession.raw.length);

            // I2c: Host returning only a bounded 8-char context window + streaming web textDidChange: preserves preedit!
            [proxy reset];
            proxy.maxContextWindow = 8;
            [proxy insertText:@"这是一段很长的前文内容用于模拟部分上下文回传"];
            typeWord(@"shijie");
            for (int i = 0; i < 6; ++i) [vc textDidChange:nil];
            assert(grid.composing && [vcSession.raw isEqualToString:@"shijie"]);
            tapGridKey(grid, @"key_space");
            assert([proxy.storage hasSuffix:@"世界"]);
            proxy.maxContextWindow = 0;

            // I2d + P2: Immediate Clear (x) tap (< 50ms) right after commit while next-word prediction is visible
            // AND keyboard stays alive with zero further keystrokes: must release _commit, _recent, and _context!
            [proxy reset];
            typeWord(@"shoudao");
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"收到"] && vcSession.predicting);
            assert([vcSession.commit isEqualToString:@"收到"]);
            assert(findByID(bar, @"cand_0") != nil);
            [proxy reset]; // user taps field Clear (x) immediately while prediction "谢谢" is displayed
            [vc textDidChange:nil];
            assert(!vcSession.predicting && !vcSession.context.length && findByID(bar, @"cand_0") == nil);
            assert(!vcSession.commit.length && [[vcSession valueForKey:@"_recent"] count] == 0);

            // P2 follow-up: Immediately pressing plain Space or Return right after committing (with NO textDidChange: callback)
            // must ALSO release `_session.commit`, `_context`, and `_recent` so nothing lingers past 15s!
            [proxy reset];
            typeWord(@"shoudao");
            tapGridKey(grid, @"key_space");
            assert([vcSession.commit isEqualToString:@"收到"]);
            tapGridKey(grid, @"key_space"); // plain space right after commit
            assert([proxy.storage isEqualToString:@"收到 "] && !vcSession.commit.length &&
                   !vcSession.context.length && [[vcSession valueForKey:@"_recent"] count] == 0);
            typeWord(@"shoudao");
            tapGridKey(grid, @"key_space");
            assert([vcSession.commit isEqualToString:@"收到"]);
            tapGridKey(grid, @"key_return"); // plain return right after commit
            assert([proxy.storage isEqualToString:@"收到 收到\n"] && !vcSession.commit.length &&
                   !vcSession.context.length && [[vcSession valueForKey:@"_recent"] count] == 0);

            // I3 follow-up A: Two consecutive `unmarkText` failures before effect (`failUnmarkBeforeEffectCount = 2`),
            // AND `documentIdentifier` switch during retry `unmarkText`:
            // neither overwrites `"单独"` nor leaks `" "` into the switched field!
            [proxy reset];
            typeWord(@"dandu");
            proxy.failUnmarkBeforeEffectCount = 2;
            tapGridKey(grid, @"key_space"); // failure #1 during commit
            assert([proxy.storage isEqualToString:@"单独"] && proxy.markedRange.location != NSNotFound);
            tapGridKey(grid, @"key_s"); // failure #2 during retry -> must abort `'s'` so `"单独"` is NOT overwritten!
            assert([proxy.storage isEqualToString:@"单独"] && proxy.markedRange.location != NSNotFound && !vcSession.raw.length);
            // Retry #3 succeeds: `"单独"` stays intact and `"shijie "` appends `"世界"`!
            typeWord(@"shijie");
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"单独世界"] && proxy.markedRange.location == NSNotFound);

            // Retry `unmarkText` switching `documentIdentifier` during plain Space must NOT write `" "` into `"新框"`!
            [proxy reset];
            typeWord(@"dandu");
            proxy.failNextUnmarkBeforeEffect = YES;
            tapGridKey(grid, @"key_space"); // arms `_needsUnmarkBeforeNextEdit`
            assert([proxy.storage isEqualToString:@"单独"]);
            proxy.switchDocOnNextUnmark = YES;
            tapGridKey(grid, @"key_space"); // retry switches to `"新框"` -> must abort before `insertText:@" "`!
            assert([proxy.storage isEqualToString:@"新框"] && proxy.markedRange.location == NSNotFound);

            // I3 follow-up B: Normal letter `setMarkedText:` failure on FIRST letter AND MID-WORD letter:
            // host text, candidate bar, and `_session.raw` must stay 1:1 synchronized across Space, Backspace, and next letter!
            [proxy reset];
            proxy.failNextSetMarked = YES;
            tapGridKey(grid, @"key_s"); // first letter fails!
            assert([proxy.storage isEqualToString:@""] && !vcSession.raw.length && !grid.composing && findByID(bar, @"cand_0") == nil);
            tapGridKey(grid, @"key_space"); // must insert plain `" "`, NOT an invisible candidate!
            assert([proxy.storage isEqualToString:@" "] && !vcSession.raw.length);
            tapGridKey(grid, @"key_backspace");
            assert([proxy.storage isEqualToString:@""]);
            typeWord(@"nihao");
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"你好"]);

            // Mid-word letter fails (`"ni"` succeeds, `'h'` throws): rolls back cleanly to `"ni"`!
            [proxy reset];
            typeWord(@"ni");
            assert([proxy.markedSubstring isEqualToString:@"ni"] && [vcSession.raw isEqualToString:@"ni"]);
            NSString *niTopCand = [(UIButton *)findByID(bar, @"cand_0") titleForState:UIControlStateNormal];
            assert(niTopCand.length > 0);
            proxy.failNextSetMarked = YES;
            tapGridKey(grid, @"key_h"); // `'h'` throws -> host still shows `"ni"`, session & candidate bar roll back to `"ni"`!
            assert([proxy.markedSubstring isEqualToString:@"ni"] && [vcSession.raw isEqualToString:@"ni"]);
            assert([[(UIButton *)findByID(bar, @"cand_0") titleForState:UIControlStateNormal] isEqualToString:niTopCand]);
            // Verify Backspace from rolled-back `"ni"` -> `"n"`, then `"ihao "` -> `"你好"`!
            tapGridKey(grid, @"key_backspace");
            assert([proxy.markedSubstring isEqualToString:@"n"] && [vcSession.raw isEqualToString:@"n"]);
            typeWord(@"ihao");
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"你好"] && proxy.markedRange.location == NSNotFound);

            // I3: Exception thrown by unmarkText (both before and after clearing mark) WITHOUT resetting proxy —
            // immediately type next word, Space, and swipe-up digit: committed word must NOT be overwritten or duplicated,
            // no lingering mark may remain, and swipe-up auto-commit failure / doc-switch must NOT leak the symbol!
            [proxy reset];
            typeWord(@"dandu");
            proxy.failNextUnmark = YES; // throws AFTER clearing mark
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"单独"] && !vcSession.context.length);
            // DO NOT reset proxy — continue typing next word, Space, and swipe-up digit '1'!
            typeWord(@"shijie");
            tapGridKey(grid, @"key_space");
            tapGridKey(grid, @"key_space");
            [vc keyGrid:grid didTapSwipeUpText:@"1"];
            assert([proxy.storage isEqualToString:@"单独世界 1"] && proxy.markedRange.location == NSNotFound);

            // Now failNextUnmarkBeforeEffect = YES (throws BEFORE clearing mark so host still holds markedRange!)
            // WITHOUT resetting proxy: continue typing next word, Space, and swipe-up digit '2'!
            typeWord(@"dandu");
            proxy.failNextUnmarkBeforeEffect = YES;
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"单独世界 1单独"] && proxy.markedRange.location != NSNotFound);
            assert(!vcSession.context.length);
            typeWord(@"shijie");
            tapGridKey(grid, @"key_space");
            tapGridKey(grid, @"key_space");
            [vc keyGrid:grid didTapSwipeUpText:@"2"];
            assert([proxy.storage isEqualToString:@"单独世界 1单独世界 2"] && proxy.markedRange.location == NSNotFound);

            // Also test failNextUnmarkBeforeEffect followed IMMEDIATELY by Space and swipe-up digit (no intermediate word)!
            [proxy reset];
            typeWord(@"nihao");
            proxy.failNextUnmarkBeforeEffect = YES;
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"你好"] && proxy.markedRange.location != NSNotFound);
            tapGridKey(grid, @"key_space");
            [vc keyGrid:grid didTapSwipeUpText:@"3"];
            assert([proxy.storage isEqualToString:@"你好 3"] && proxy.markedRange.location == NSNotFound);

            // Swipe-up digit while composing: if auto-commit fails or switches documentIdentifier, must NOT insert digit!
            [proxy reset];
            typeWord(@"nihao");
            proxy.failNextSetMarked = YES;
            [vc keyGrid:grid didTapSwipeUpText:@"9"];
            assert(![proxy.storage containsString:@"9"] && !vcSession.raw.length);
            // Without resetting proxy, subsequent word still recovers cleanly!
            typeWord(@"dandu");
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"单独"] && proxy.markedRange.location == NSNotFound);

            [proxy reset];
            typeWord(@"nihao");
            proxy.switchDocOnNextUnmark = YES;
            [vc keyGrid:grid didTapSwipeUpText:@"8"];
            assert([proxy.storage isEqualToString:@"新框"] && proxy.markedRange.location == NSNotFound);
            assert(!vcSession.raw.length && !vcSession.commit.length);

            // Segmented pick ("nihaoshijie" -> pick "你好") failing on first segment: check before/after diff & continue without reset!
            [proxy reset];
            typeWord(@"nihaoshijie");
            NSString *preFailStorage = [proxy.storage copy];
            proxy.failNextSetMarked = YES;
            tapUIButton(bar, @"cand_1");
            assert(!vcSession.raw.length && !grid.composing && !vcSession.context.length);
            assert([proxy.storage isEqualToString:preFailStorage]); // zero tail overwrite!
            typeWord(@"shijie");
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"世界"] && proxy.markedRange.location == NSNotFound);

            // Segmented pick switching documentIdentifier mid-commit must NOT write tail "shi jie" into new field!
            [proxy reset];
            typeWord(@"nihaoshijie");
            proxy.switchDocOnNextUnmark = YES;
            tapUIButton(bar, @"cand_1");
            assert([proxy.storage isEqualToString:@"新框"] && proxy.markedRange.location == NSNotFound);
            assert(!vcSession.raw.length && !grid.composing && !vcSession.context.length && !vcSession.commit.length);

            // I4: Finger presses down on candidate 0 (`TouchDown`), drag-out + drag-back keeps lock,
            // lateRanking / candidate reorder guard blocks mid-press mutation, and releasing (`TouchUpInside`)
            // commits the pressed candidate (never a newly inserted stranger at index 0)!
            [proxy reset];
            typeWord(@"ceshi");
            UIButton *pressBtn = (UIButton *)findByID(bar, @"cand_0");
            assert(pressBtn != nil);
            NSString *pressedWord = [pressBtn titleForState:UIControlStateNormal];
            assert(pressedWord.length > 0);
            fireControlEvent(pressBtn, UIControlEventTouchDown);
            assert(bar.hasActiveCandidateTouch);
            fireControlEvent(pressBtn, UIControlEventTouchDragExit);
            fireControlEvent(pressBtn, UIControlEventTouchDragEnter);
            assert(bar.hasActiveCandidateTouch); // still locked after drag-out and drag-back!
            __block BOOL lateRanWhilePressed = NO;
            vcSession.refreshCandidates(^{ lateRanWhilePressed = YES; });
            assert(!lateRanWhilePressed);
            Candidate *intruder = [Candidate new];
            intruder.text = @"干扰词";
            intruder.consumed = vcSession.raw.length;
            NSMutableArray<Candidate *> *mutated = [NSMutableArray arrayWithObject:intruder];
            [mutated addObjectsFromArray:vcSession.items];
            [vcSession setValue:mutated forKey:@"_items"];
            fireControlEvent(pressBtn, UIControlEventTouchUpInside);
            assert(!bar.hasActiveCandidateTouch);
            assert([proxy.storage isEqualToString:pressedWord]);

            // Same candidate text with changed `consumed` length updates QPCandidateBarView._candidates cleanly!
            [proxy reset];
            typeWord(@"xian");
            Candidate *c3 = [Candidate new];
            c3.text = @"西安";
            c3.consumed = 3;
            [bar updateWithCandidates:@[c3] predicting:NO preedit:@"xian"];
            Candidate *c4 = [Candidate new];
            c4.text = @"西安";
            c4.consumed = 4;
            [bar updateWithCandidates:@[c4] predicting:NO preedit:@"xian"];
            NSArray<Candidate *> *barCands = [bar valueForKey:@"_candidates"];
            assert(barCands.count == 1 && barCands[0].consumed == 4);
            tapGridKey(grid, @"key_space");

            // Literal fallback candidate ("vv", including when Session.items is empty) tap commits raw literal 1:1!
            [proxy reset];
            typeWord(@"vv");
            [vcSession setValue:@[] forKey:@"_items"];
            [vc refreshCandidateUI];
            UIButton *vBtn = (UIButton *)findByID(bar, @"cand_0");
            assert(vBtn && [[vBtn titleForState:UIControlStateNormal] isEqualToString:@"vv"]);
            fireControlEvent(vBtn, UIControlEventTouchDown);
            fireControlEvent(vBtn, UIControlEventTouchUpInside);
            assert([proxy.storage isEqualToString:@"vv"] && !vcSession.raw.length);

            // Top candidate bar horizontal swipe-to-scroll & unified primary candidate color across all candidates:
            [proxy reset];
            typeWord(@"shi");
            UIButton *c0 = (UIButton *)findByID(bar, @"cand_0");
            UIButton *c1 = (UIButton *)findByID(bar, @"cand_1");
            UIButton *c12 = (UIButton *)findByID(bar, @"cand_12");
            assert(c0 && c1 && c12);
            assert([[c0 titleColorForState:UIControlStateNormal] isEqual:bar.theme.candidatePrimaryTextColor]);
            assert([[c1 titleColorForState:UIControlStateNormal] isEqual:bar.theme.candidatePrimaryTextColor]);
            assert([[c12 titleColorForState:UIControlStateNormal] isEqual:bar.theme.candidatePrimaryTextColor]);
            UIScrollView *barScroll = [bar valueForKey:@"_scrollView"];
            assert(barScroll && [barScroll touchesShouldCancelInContentView:c0]);
            assert(barScroll.contentSize.width > CGRectGetWidth(barScroll.bounds));
            // Simulate finger touching c0, then horizontal scroll cancelling c0 and sliding right to tap c12!
            fireControlEvent(c0, UIControlEventTouchDown);
            assert(bar.hasActiveCandidateTouch);
            fireControlEvent(c0, UIControlEventTouchCancel);
            assert(!bar.hasActiveCandidateTouch);
            [barScroll setContentOffset:CGPointMake(MAX(0.0, CGRectGetMinX(c12.frame) - 20.0), 0.0) animated:NO];
            NSString *c12Word = [c12 titleForState:UIControlStateNormal];
            assert(c12Word.length > 0);
            fireControlEvent(c12, UIControlEventTouchDown);
            fireControlEvent(c12, UIControlEventTouchUpInside);
            assert([proxy.storage isEqualToString:c12Word] && !vcSession.raw.length);
            printf("18. Privacy anchor hashing (I1), 100ms clear/cursor jump (I2), atomic commit (I3), TouchDown lock (I4) & horizontal candidate scroll verified OK\n");
        }

        // TEST 19: Full iOS-only 9-Key (T9) Suite — top-bar icon toggle ('cand_layout' next to 'cand_theme'),
        // T9 lattice + 8M neural decoding, left Pinyin syllable filter sidebar, T9 123/Symbols pages, and all 6 T9 themes!
        {
            [proxy reset];
            UIButton *layoutBtn = (UIButton *)findByID(bar, @"cand_layout");
            UIButton *themeBtn = (UIButton *)findByID(bar, @"cand_theme");
            assert(layoutBtn && !layoutBtn.hidden && themeBtn && !themeBtn.hidden);
            // Verify 'cand_layout' sits immediately to the left of 'cand_theme'
            assert(fabs(CGRectGetMaxX(layoutBtn.frame) - CGRectGetMinX(themeBtn.frame)) <= 1.5);
            assert([layoutBtn.accessibilityLabel containsString:@"九宫格"]);

            // 1-tap switch from 26-key to 9-key via top-bar SF Symbol button ('square.grid.3x3' -> 'keyboard')
            fireControlEvent(layoutBtn, UIControlEventTouchUpInside);
            pumpRunLoop(0.02);
            assert(QPSharedConfig.keyboardLayoutMode == QPKeyboardLayout9Key);
            assert(grid.t9Layout == YES && bar.t9Layout == YES);
            assert([layoutBtn.accessibilityLabel containsString:@"26"]);

            auto typeT9 = ^(NSString *digits) {
                for (NSUInteger i = 0; i < digits.length; ++i) {
                    NSString *d = [digits substringWithRange:NSMakeRange(i, 1)];
                    tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                }
                pumpRunLoop(0.06);
            };

            // 1. Single-digit frequent character ('6' -> '你')
            typeT9(@"6");
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"你"]);

            // 2. Full T9 sentence ('64426744543' -> '你好世界')
            [proxy reset];
            typeT9(@"64426744543");
            assert([proxy.markedSubstring isEqualToString:@"ni hao shi jie"]);
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"你好世界"]);

            // 3. Pure T9 initials ('7295299' -> '请帮我检查一下') & full 22-digit ('7464226496542624294942' -> '请帮我检查一下')
            [proxy reset];
            typeT9(@"7295299");
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"请帮我检查一下"]);

            [proxy reset];
            typeT9(@"7464226496542624294942");
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"请帮我检查一下"]);

            // 4. Contextual 8M disambiguation in T9 ('病毒发生了变异' vs '代码需要重新编译')
            [proxy reset];
            typeT9(@"246438327436453"); // bingdufashengle
            tapGridKey(grid, @"key_space");
            typeT9(@"242694"); // bianyi
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"病毒发生了变异"]);

            [proxy reset];
            [proxy insertText:@"代码需要重新"];
            Session *t9Sess = [vc valueForKey:@"_session"];
            [t9Sess recordOutput:@"代码需要重新" endingAt:6 client:nil];
            typeT9(@"242694");
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"代码需要重新编译"]);

            // 5. Expanded Candidates left Pinyin syllable filter sidebar ('64426' -> filter 'mi' -> '米...')
            [proxy reset];
            typeT9(@"64426");
            tapUIButton(bar, @"cand_expand");
            assert(!exp.hidden);
            UIView *sylList = findByID(exp, @"exp_syllable_list");
            assert(sylList && !sylList.hidden);
            tapUIButton(exp, @"exp_syl_mi");
            pumpRunLoop(0.03);
            UIButton *miCand0 = (UIButton *)findByID(exp, @"exp_cand_0");
            assert(miCand0 && [[miCand0 titleForState:UIControlStateNormal] hasPrefix:@"米"]);
            tapUIButton(exp, @"exp_cand_0");
            assert([proxy.storage hasPrefix:@"米"] && exp.hidden);

            // 6. T9 side punctuation, '1 符号' -> Symbols -> '拼音', '123' -> T9 numeric pad -> '拼音', and '中/英' 26-key English round-trip
            [proxy reset];
            tapGridKey(grid, @"key_，");
            tapGridKey(grid, @"key_。");
            tapGridKey(grid, @"key_？");
            tapGridKey(grid, @"key_！");
            assert([proxy.storage isEqualToString:@"，。？！"]);

            tapGridKey(grid, @"key_t9_1"); // '1 符号' opens Symbols page
            assert(grid.page == QPKeyPageSymbols);
            tapGridKey(grid, @"key_【");
            tapGridKey(grid, @"key_】");
            tapGridKey(grid, @"key_page_拼音");
            assert(grid.page == QPKeyPageLetters);

            tapGridKey(grid, @"key_page_123"); // opens T9 3x4 large-key numeric pad
            assert(grid.page == QPKeyPageNumbers);
            for (NSString *d in @[@"1",@"2",@"3",@"4",@"5",@"6",@"7",@"8",@"9",@"0",@"."]) {
                tapGridKey(grid, [NSString stringWithFormat:@"key_%@", d]);
            }
            tapGridKey(grid, @"key_page_拼音");
            assert(grid.page == QPKeyPageLetters);
            assert([proxy.storage isEqualToString:@"，。？！【】1234567890."]);

            // '中/英' switches to 26-key English and back to 9-key Chinese
            [proxy reset];
            tapGridKey(grid, @"key_lang");
            assert(grid.englishMode == YES);
            tapGridKey(grid, @"key_o");
            tapGridKey(grid, @"key_k");
            assert([proxy.storage isEqualToString:@"ok"]);
            tapGridKey(grid, @"key_lang");
            assert(grid.englishMode == NO && grid.t9Layout == YES);

            // 7. Render all 6 textured T9 themes & verify t9UsesSelectSurface / t9KeyImage mapping
            NSArray<NSString *> *t9Themes = @[@"Typewriter", @"Mechanical", @"Pebble", @"LiquidGlass", @"Washi", @"Timber"];
            for (NSString *tid in t9Themes) {
                @autoreleasepool {
                    QPSharedConfig.themeIdentifier = tid;
                    pumpRunLoop(0.02);
                    assert([grid.theme.identifier isEqualToString:tid]);
                    assert(grid.theme.t9KeyImage != nil);
                    BOOL expectSelect = ([tid isEqualToString:@"Typewriter"] ||
                                         [tid isEqualToString:@"Pebble"] ||
                                         [tid isEqualToString:@"LiquidGlass"]);
                    assert(grid.theme.t9UsesSelectSurface == expectSelect);

                    [proxy reset];
                    typeT9(@"7295299");
                    UIGraphicsImageRendererFormat *tfmt = [UIGraphicsImageRendererFormat defaultFormat];
                    tfmt.scale = 3.0;
                    tfmt.opaque = YES;
                    UIGraphicsImageRenderer *tr = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(393.0, 262.0) format:tfmt];
                    UIImage *timg = [tr imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
                        [container.layer renderInContext:rctx.CGContext];
                    }];
                    NSString *tout = [outDir stringByAppendingPathComponent:[NSString stringWithFormat:@"ios-t9-theme-%@.png", tid]];
                    assert([UIImagePNGRepresentation(timg) writeToFile:tout atomically:YES]);
                    tapGridKey(grid, @"key_space");
                    assert([proxy.storage isEqualToString:@"请帮我检查一下"]);
                }
            }
            [proxy reset];
            QPSharedConfig.themeIdentifier = @"Typewriter";
            pumpRunLoop(0.02);
            tapUIButton(bar, @"cand_theme");
            UIView *t9Picker = findByID(container, @"kbd_theme_picker");
            assert(t9Picker && !t9Picker.hidden);
            {
                UIGraphicsImageRendererFormat *pfmt = [UIGraphicsImageRendererFormat defaultFormat];
                pfmt.scale = 3.0;
                pfmt.opaque = YES;
                UIGraphicsImageRenderer *pr = [[UIGraphicsImageRenderer alloc] initWithSize:container.bounds.size format:pfmt];
                UIImage *pimg = [pr imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
                    [container.layer renderInContext:rctx.CGContext];
                }];
                assert([UIImagePNGRepresentation(pimg) writeToFile:[outDir stringByAppendingPathComponent:@"ios-t9-theme-picker.png"] atomically:YES]);
            }
            tapUIButton(bar, @"cand_theme"); // close picker

            // 8. Audit T9-1: Production 6ms rankingDeadline + 6..60ms lateRanking on '64426' + filter 'mi' (`mi'426`):
            // compare (a) synchronous completion, (b) lateRanking in 6..60ms, and (c) held-down candidate touch across lateRanking!
            // Full candidate consumed length must stay 5 (never 6 -> 5 -> 4 leaving trailing '6'), and original Candidate objects are never mutated!
            {
                QPSharedConfig.themeIdentifier = @"default";
                pumpRunLoop(0.02);
                Session *t9Sess = [vc valueForKey:@"_session"];
                Engine *t9Eng = [t9Sess valueForKey:@"_engine"];
                SmartRanker *t9Ranker = t9Sess.ranker;
                dispatch_queue_t rankQueue = [t9Ranker valueForKey:@"_queue"];
                assert(t9Eng && t9Ranker && rankQueue && prodDeadlineIMP != NULL);

                // Direct Engine immutability check: lookupT9:@"mi'426" produces consumed == 6
                NSArray<Candidate *> *origMiItems = [t9Eng lookupT9:@"mi'426"];
                assert(origMiItems.count >= 2 && origMiItems.firstObject.consumed == 6);

                void (^drainMainQueue)(void) = ^(void) {
                    __block BOOL mainDrained = NO;
                    dispatch_async(dispatch_get_main_queue(), ^{ mainDrained = YES; });
                    NSDate *drainLimit = [NSDate dateWithTimeIntervalSinceNow:2.0];
                    while (!mainDrained && [drainLimit timeIntervalSinceNow] > 0) {
                        pumpRunLoop(0.002);
                    }
                    assert(mainDrained);
                };

                // (a) Synchronous completion with '64426' + filter 'mi': picking full word leaves ZERO residual digits!
                [proxy reset];
                for (NSUInteger i = 0; i < 5; ++i) {
                    NSString *d = [@"64426" substringWithRange:NSMakeRange(i, 1)];
                    tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                }
                pumpRunLoop(0.02);
                tapUIButton(bar, @"cand_expand");
                assert(!exp.hidden);
                tapUIButton(exp, @"exp_syl_mi");
                pumpRunLoop(0.02);
                assert(t9Sess.items.firstObject.consumed == 5);
                tapUIButton(exp, @"exp_cand_0");
                assert(t9Sess.raw.length == 0 && proxy.markedRange.location == NSNotFound && proxy.storage.length >= 2);

                NSArray<Candidate *> *base4826543 = [t9Eng lookupT9:@"4826543"];
                assert(base4826543.count >= 2);
                NSString *lexTopWord = base4826543.firstObject.text;
                NSString *lexTopPy = base4826543.firstObject.pinyin;
                // Choose context opposing lexTopPy so 8M rerankT9 deterministically switches both word AND reading!
                NSString *switchCtx = [lexTopPy hasPrefix:@"guan"] ? @"疼痛得到了" : @"膝盖";

                // (b1-real-deadlines) Separate real production 6ms sync / 60ms expiry clock verification directly on SmartRanker:
                // Hold `rankQueue` past 60ms (`80ms`) under real `prodDeadlineIMP` (`6ms`) and verify:
                //   1) Synchronous keystroke returns promptly without waiting 80ms for the stalled worker;
                //   2) Expired >60ms result is dropped cleanly with 0 late callbacks and 0 UI/preedit jump!
                {
                    // Pre-warm mmap pages before real-clock expiry check.
                    QPRankState *warmSt1 = [t9Ranker newCompositionState];
                    (void)[t9Ranker rank:base4826543 input:@"4826543" context:switchCtx state:warmSt1];
                    QPRankState *warmSt2 = [t9Ranker newCompositionState];
                    (void)[t9Ranker rank:origMiItems input:@"mi'426" context:@"我喜欢吃" state:warmSt2];
                    dispatch_sync(rankQueue, ^{});
                    drainMainQueue();

                    method_setImplementation(origDeadline, prodDeadlineIMP);
                    [t9Sess clear];
                    [proxy reset];
                    [proxy insertText:switchCtx];
                    [t9Sess recordOutput:switchCtx endingAt:switchCtx.length client:nil];
                    for (NSUInteger i = 0; i < 6; ++i) {
                        NSString *d = [@"4826543" substringWithRange:NSMakeRange(i, 1)];
                        tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                    }
                    dispatch_sync(rankQueue, ^{});
                    drainMainQueue();

                    void (^origRefreshExp)(dispatch_block_t) = [t9Sess.refreshCandidates copy];
                    __block NSUInteger expiredRefreshCount = 0;
                    t9Sess.refreshCandidates = ^(dispatch_block_t apply) {
                        expiredRefreshCount++;
                        if (origRefreshExp) origRefreshExp(apply);
                    };
                    dispatch_semaphore_t started80 = dispatch_semaphore_create(0);
                    dispatch_async(rankQueue, ^{
                        dispatch_semaphore_signal(started80);
                        usleep(80000);
                    });
                    assert(dispatch_semaphore_wait(started80, dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC)) == 0);
                    tapGridKey(grid, @"key_t9_3");
                    NSString *syncWord = [t9Sess.items.firstObject.text copy];
                    NSString *syncMarked = [proxy.markedSubstring copy];
                    assert([syncWord isEqualToString:lexTopWord] && [syncMarked isEqualToString:lexTopPy]);
                    dispatch_sync(rankQueue, ^{});
                    drainMainQueue();
                    t9Sess.refreshCandidates = origRefreshExp;
                    assert(expiredRefreshCount == 0);
                    assert([t9Sess.items.firstObject.text isEqualToString:syncWord]);
                    assert([proxy.markedSubstring isEqualToString:syncMarked]);
                    assert([[(UIButton *)findByID(bar, @"cand_0") titleForState:UIControlStateNormal] isEqualToString:syncWord]);
                    method_setImplementation(origDeadline, (IMP)testSimulatorRankingDeadline);
                }

                // Install ControlledLateTestRanker (backed by real 8M `t9Ranker` under 500ms compute budget) for all
                // Session/UI/proxy lateRanking state-machine tests below so CI VM CPU jitter (>60ms) never masks or
                // flakes cross-box, fault-rollback, or syllable-filter assertions.
                ControlledLateTestRanker *ctrlRanker = [[ControlledLateTestRanker alloc] initWithInnerRanker:t9Ranker];
                t9Sess.ranker = (SmartRanker *)ctrlRanker;

                // Verify explicit ticket cancellation & forced expiry telemetry on ControlledLateTestRanker:
                {
                    [t9Sess clear];
                    [proxy reset];
                    [proxy insertText:switchCtx];
                    [t9Sess recordOutput:switchCtx endingAt:switchCtx.length client:nil];
                    for (NSUInteger i = 0; i < 6; ++i) {
                        NSString *d = [@"4826543" substringWithRange:NSMakeRange(i, 1)];
                        tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                    }
                    ctrlRanker.deferNext = YES;
                    tapGridKey(grid, @"key_t9_3");
                    uint64_t t1 = ctrlRanker.lastCapturedTicket;
                    assert(t1 > 0);
                    // Supersede with Backspace BEFORE late delivery -> ticket MUST be cancelled with 0 publishes!
                    tapGridKey(grid, @"key_backspace");
                    [ctrlRanker deliverDeferredLateRanking];
                    assert(ctrlRanker.lastWasCancelled && !ctrlRanker.lastWasExpired && ctrlRanker.lastPublishCallCount == 0);

                    // Re-type 7th digit and simulate forced expiry -> 0 publishes, sync candidate stays intact!
                    ctrlRanker.deferNext = YES;
                    ctrlRanker.forceNextExpired = YES;
                    tapGridKey(grid, @"key_t9_3");
                    uint64_t t2 = ctrlRanker.lastCapturedTicket;
                    assert(t2 > t1);
                    [ctrlRanker deliverDeferredLateRanking];
                    assert(ctrlRanker.lastWasExpired && !ctrlRanker.lastWasCancelled && ctrlRanker.lastPublishCallCount == 0);
                    assert([t9Sess.items.firstObject.text isEqualToString:lexTopWord]);
                }

                // (b) Controlled lateRanking delivery after sync fallback:
                // verify lateRanking fires on the Session path, changes candidate #0 AND its Pinyin reading
                // ('4826543': 'guan jie' <-> 'huan jie'), synchronizes host markedText, Return commit, and Backspace!
                for (int checkAction = 0; checkAction < 3; ++checkAction) {
                    [t9Sess clear];
                    [proxy reset];
                    [proxy insertText:switchCtx];
                    [t9Sess recordOutput:switchCtx endingAt:switchCtx.length client:nil];
                    for (NSUInteger i = 0; i < 6; ++i) {
                        NSString *d = [@"4826543" substringWithRange:NSMakeRange(i, 1)];
                        tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                    }
                    void (^origRefreshB)(dispatch_block_t) = [t9Sess.refreshCandidates copy];
                    __block NSUInteger bRefreshCount = 0;
                    t9Sess.refreshCandidates = ^(dispatch_block_t apply) {
                        bRefreshCount++;
                        if (origRefreshB) origRefreshB(apply);
                    };
                    ctrlRanker.deferNext = YES;
                    tapGridKey(grid, @"key_t9_3");
                    NSString *syncWord = [t9Sess.items.firstObject.text copy];
                    NSString *syncMarked = [proxy.markedSubstring copy];
                    assert([syncWord isEqualToString:lexTopWord] && [syncMarked isEqualToString:lexTopPy]);

                    if (checkAction == 2) {
                        // Simulate persistent setMarkedText: rejection during lateRanking preedit sync -> must roll back cleanly to sync state!
                        proxy.failSetMarkedCount = 2;
                    }
                    [ctrlRanker deliverDeferredLateRanking];
                    t9Sess.refreshCandidates = origRefreshB;
                    proxy.failSetMarkedCount = 0;
                    assert(!ctrlRanker.lastWasCancelled && !ctrlRanker.lastWasExpired);
                    assert(ctrlRanker.lastTopCandidateChanged && ctrlRanker.lastPublishCallCount == 1 && bRefreshCount == 1);
                    if (checkAction == 2) {
                        assert([t9Sess.items.firstObject.text isEqualToString:syncWord]);
                        assert([proxy.markedSubstring isEqualToString:syncMarked]);
                        assert([[(UIButton *)findByID(bar, @"cand_0") titleForState:UIControlStateNormal] isEqualToString:syncWord]);
                        tapGridKey(grid, @"key_return");
                        NSString *expectRaw = [syncMarked stringByReplacingOccurrencesOfString:@" " withString:@""];
                        assert([proxy.storage isEqualToString:[switchCtx stringByAppendingString:expectRaw]]);
                    } else {
                        NSString *lateWord = [t9Sess.items.firstObject.text copy];
                        NSString *latePreedit = [t9Sess.preedit copy];
                        assert(![lateWord isEqualToString:syncWord]);
                        assert(![latePreedit isEqualToString:syncMarked]);
                        // Host markedText and candidate bar MUST both reflect the new reading & top candidate!
                        assert([proxy.markedSubstring isEqualToString:latePreedit]);
                        assert([[(UIButton *)findByID(bar, @"cand_0") titleForState:UIControlStateNormal] isEqualToString:lateWord]);
                        if (checkAction == 0) {
                            // Return commits exact space-stripped Pinyin matching the updated host markedText!
                            tapGridKey(grid, @"key_return");
                            NSString *expectRaw = [latePreedit stringByReplacingOccurrencesOfString:@" " withString:@""];
                            assert([proxy.storage isEqualToString:[switchCtx stringByAppendingString:expectRaw]]);
                            assert(proxy.markedRange.location == NSNotFound);
                        } else {
                            // Next Backspace steps down cleanly from 7 -> 6 digits with synchronized host markedText!
                            tapGridKey(grid, @"key_backspace");
                            assert([t9Sess.raw isEqualToString:@"482654"]);
                            assert([proxy.markedSubstring isEqualToString:t9Sess.preedit]);
                            [t9Sess clear];
                        }
                    }
                }

                // (b2) Audit T9 Late-Ranking Pre-Callback Field Switch & Unverified Proxy Modes:
                // 0 = normal B (new UUID), 1 = secure B (new UUID + secure), 2 = B has nil documentIdentifier,
                // 3 = documentIdentifier throws, 4 = secureTextEntry throws (while B is actually secure — must NOT cache as non-secure!).
                // For cases 2 & 3, also verify restoring B's documentIdentifier BEFORE textDidChange: and immediately
                // pressing Space, Return, or Candidate 0 NEVER commits A's stale text into B!
                for (int switchCase = 0; switchCase < 5; ++switchCase) {
                    int nextActLim = (switchCase == 2 || switchCase == 3) ? 4 : 1;
                    for (int nextAct = 0; nextAct < nextActLim; ++nextAct) {
                        [t9Sess clear];
                        [proxy reset];
                        proxy.secureTextEntry = NO;
                        [proxy insertText:switchCtx];
                        [t9Sess recordOutput:switchCtx endingAt:switchCtx.length client:nil];
                        for (NSUInteger i = 0; i < 6; ++i) {
                            NSString *d = [@"4826543" substringWithRange:NSMakeRange(i, 1)];
                            tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                        }
                        void (^origRefreshB2)(dispatch_block_t) = [t9Sess.refreshCandidates copy];
                        __block NSUInteger b2RefreshCount = 0;
                        t9Sess.refreshCandidates = ^(dispatch_block_t apply) {
                            b2RefreshCount++;
                            if (origRefreshB2) origRefreshB2(apply);
                        };
                        ctrlRanker.deferNext = YES;
                        tapGridKey(grid, @"key_t9_3");
                        // Switch proxy to field B BEFORE lateRanking fires and WITHOUT delivering textWillChange:/textDidChange:!
                        if (switchCase == 2) {
                            proxy.documentIdentifier = nil;
                        } else {
                            proxy.documentIdentifier = [NSUUID UUID];
                        }
                        if (switchCase == 3) {
                            proxy.failNextDocumentID = YES;
                        } else if (switchCase == 4) {
                            proxy.failNextSecureQuery = YES;
                        }
                        [proxy.storage setString:@"B:"];
                        proxy.cursor = 2;
                        proxy.markedRange = NSMakeRange(NSNotFound, 0);
                        proxy.secureTextEntry = (switchCase == 1 || switchCase == 4);
                        proxy.contextReadCount = 0;
                        [ctrlRanker deliverDeferredLateRanking];
                        t9Sess.refreshCandidates = origRefreshB2;
                        assert(!ctrlRanker.lastWasCancelled && !ctrlRanker.lastWasExpired);
                        assert(ctrlRanker.lastTopCandidateChanged && ctrlRanker.lastPublishCallCount == 1 && b2RefreshCount == 1);
                        if (switchCase == 3) {
                            assert(proxy.documentIDFaultTriggerCount == 1 && !proxy.failNextDocumentID);
                        } else if (switchCase == 4) {
                            assert(proxy.secureQueryFaultTriggerCount == 1 && !proxy.failNextSecureQuery);
                        }
                        proxy.failNextDocumentID = NO;
                        proxy.failNextSecureQuery = NO;
                        // Field B MUST NEVER receive A's async preedit write!
                        assert([proxy.storage isEqualToString:@"B:"] && proxy.markedRange.location == NSNotFound);
                        if (switchCase <= 1) {
                            assert(t9Sess.raw.length == 0 && !grid.composing && findByID(bar, @"cand_0") == nil);
                        } else if (switchCase == 2 || switchCase == 3) {
                            // Restore B's documentIdentifier BEFORE textDidChange: arrives (or keep nil on nextAct == 3),
                            // then immediately tap Space (0), Return (1), or Candidate 0 (2)!
                            if (nextAct < 3 && !proxy.peekDocumentIdentifier) {
                                proxy.documentIdentifier = [NSUUID UUID];
                            }
                            if (nextAct == 0 || nextAct == 3) {
                                tapGridKey(grid, @"key_space");
                            } else if (nextAct == 1) {
                                tapGridKey(grid, @"key_return");
                            } else {
                                UIButton *c0 = (UIButton *)findByID(bar, @"cand_0");
                                if (c0) tapUIButton(bar, @"cand_0");
                                else [vc candidateBar:bar didSelectCandidate:nil atIndex:0];
                            }
                            assert([proxy.storage isEqualToString:@"B:"] && proxy.markedRange.location == NSNotFound);
                            if (nextAct < 3) {
                                assert(t9Sess.raw.length == 0 && !grid.composing && findByID(bar, @"cand_0") == nil);
                            }
                        }
                        if (switchCase == 1) {
                            assert(proxy.contextReadCount == 0);
                            for (UIButton *b in [bar valueForKey:@"_candidateButtonPool"]) {
                                assert([b titleForState:UIControlStateNormal].length == 0);
                            }
                        } else if (switchCase == 4) {
                            // Live uncached secureTextEntry query: fails closed when throwing, recovers immediately once readable!
                            assert(proxy.contextReadCount == 0);
                            assert([vc isSecureProxy] == YES);
                        }
                        if (!proxy.peekDocumentIdentifier) proxy.documentIdentifier = [NSUUID UUID];
                        proxy.secureTextEntry = NO;
                        [vc textDidChange:nil];
                    }
                }

                // (b2-nil) Audit iOS Static High: Field A has `documentIdentifier == nil` from the VERY FIRST key,
                // then switches to Field B (with non-nil UUID) BEFORE `textDidChange:` arrives:
                // immediately pressing Space (0), Return (1), or Candidate 0 (2) MUST NEVER write A's text into B!
                for (int nilAct = 0; nilAct < 3; ++nilAct) {
                    [t9Sess clear];
                    [proxy reset];
                    proxy.secureTextEntry = NO;
                    proxy.documentIdentifier = nil;
                    [vc setValue:nil forKey:@"_lastDocumentID"];
                    [vc textDidChange:nil];
                    assert([vc valueForKey:@"_lastDocumentID"] == nil);
                    for (NSUInteger i = 0; i < 4; ++i) {
                        NSString *d = [@"7445" substringWithRange:NSMakeRange(i, 1)];
                        tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                    }
                    assert(t9Sess.raw.length == 4 && proxy.markedRange.location != NSNotFound);
                    assert([vc valueForKey:@"_lastDocumentID"] == nil);

                    // Silent switch from nil-ID Field A to UUID Field B without textWillChange:/textDidChange:!
                    NSUUID *bUUID = [NSUUID UUID];
                    proxy.documentIdentifier = bUUID;
                    [proxy.storage setString:@"B:"];
                    proxy.cursor = 2;
                    proxy.markedRange = NSMakeRange(NSNotFound, 0);
                    if (nilAct == 0) {
                        tapGridKey(grid, @"key_space");
                    } else if (nilAct == 1) {
                        tapGridKey(grid, @"key_return");
                    } else {
                        UIButton *c0 = (UIButton *)findByID(bar, @"cand_0");
                        if (c0) tapUIButton(bar, @"cand_0");
                        else [vc candidateBar:bar didSelectCandidate:nil atIndex:0];
                    }
                    assert([proxy.storage isEqualToString:@"B:"] && proxy.markedRange.location == NSNotFound);
                    assert(t9Sess.raw.length == 0 && !grid.composing && findByID(bar, @"cand_0") == nil);
                    assert([[vc valueForKey:@"_lastDocumentID"] isEqual:bUUID]);
                    [vc textDidChange:nil];
                }

                // (b2-nil-to-nil) Audit iOS Null-Identity Boundary (`nil -> nil`):
                // Two missing `documentIdentifier`s (`nil` and `nil`) MUST NEVER authorize sending `[proxy unmarkText]`
                // across `textDidChange:` (both pre-switched before `textDidChange:` and mid-switched during `hasText`
                // or `documentContextBeforeInput`), `viewWillDisappear:`, or `reconcilePendingUnmarkInProxy:`!
                for (int nilSwitchMode = 0; nilSwitchMode < 4; ++nilSwitchMode) {
                    [t9Sess clear];
                    [proxy reset];
                    proxy.secureTextEntry = NO;
                    proxy.documentIdentifier = nil;
                    [vc setValue:nil forKey:@"_lastDocumentID"];
                    [vc textDidChange:nil];
                    for (NSUInteger i = 0; i < 4; ++i) {
                        NSString *d = [@"7445" substringWithRange:NSMakeRange(i, 1)];
                        tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                    }
                    assert(t9Sess.raw.length == 4 && proxy.markedRange.location != NSNotFound);
                    assert([vc valueForKey:@"_lastDocumentID"] == nil);

                    proxy.unmarkCallCount = 0;
                    if (nilSwitchMode == 0) {
                        // Pre-switched to anonymous Field B ("B:shi", markedRange {2, 3}) before textDidChange:
                        proxy.documentIdentifier = nil;
                        [proxy.storage setString:@"B:shi"];
                        proxy.markedRange = NSMakeRange(2, 3);
                        proxy.cursor = 5;
                        [vc setValue:@(NSProcessInfo.processInfo.systemUptime - 1.0) forKey:@"_lastProxyEditTime"];
                        [vc textDidChange:nil];
                    } else if (nilSwitchMode == 1) {
                        // Mid-switch `nil -> nil` inside `hasText` during `textDidChange:`
                        proxy.silentSwitchToNilDocID = YES;
                        proxy.silentSwitchTargetPreedit = @"shi";
                        proxy.switchDocOnNextHasText = YES;
                        [vc setValue:@(NSProcessInfo.processInfo.systemUptime - 1.0) forKey:@"_lastProxyEditTime"];
                        [vc textDidChange:nil];
                    } else if (nilSwitchMode == 2) {
                        // Mid-switch `nil -> nil` inside `documentContextBeforeInput` during `textDidChange:`
                        proxy.silentSwitchToNilDocID = YES;
                        proxy.silentSwitchTargetPreedit = @"shi";
                        proxy.switchDocOnNextContextBefore = YES;
                        [vc setValue:@(NSProcessInfo.processInfo.systemUptime - 1.0) forKey:@"_lastProxyEditTime"];
                        [vc textDidChange:nil];
                    } else {
                        // Switched `nil -> nil` right before `viewWillDisappear:`
                        proxy.documentIdentifier = nil;
                        [proxy.storage setString:@"B:shi"];
                        proxy.markedRange = NSMakeRange(2, 3);
                        proxy.cursor = 5;
                        [vc viewWillDisappear:NO];
                        [vc viewWillAppear:NO];
                    }
                    assert(proxy.unmarkCallCount == 0);
                    assert([proxy.storage isEqualToString:@"B:shi"]);
                    assert(NSEqualRanges(proxy.markedRange, NSMakeRange(2, 3)));
                    assert(t9Sess.raw.length == 0);
                }
                proxy.documentIdentifier = [NSUUID UUID];
                [proxy reset];
                [vc textDidChange:nil];

                // (b2-midcommit) Audit iOS High: Two-step commit (`setMarkedText:` -> `unmarkText`) where Step 1 returns
                // NORMALLY (no exception!) while the proxy has ALREADY switched to Field B (holding active preedit "shi"):
                //   idMode 0 = normal return + switched to non-nil UUID_B (`UUID_A -> UUID_B`)
                //   idMode 1 = normal return + documentIdentifier changed from non-nil to nil (`UUID_A -> nil`)
                // across:
                //   opMode 0 = partial candidate selection ("nihao" from "nihaoshijie" with remaining tail "shijie"!)
                //   opMode 1 = full candidate commit via Space
                //   opMode 2 = Backspace clearing 1-key preedit to empty (`setMarkedText:@""` -> `unmarkText`)
                // Verify B receives ZERO `unmarkText` calls (`unmarkCallCount == 0`), ZERO tail string, and ZERO wrong learning!
                for (int idMode = 0; idMode < 2; ++idMode) {
                    for (int opMode = 0; opMode < 3; ++opMode) {
                        [t9Sess.learning erase];
                        t9Sess.learning.paused = NO;
                        [t9Sess clear];
                        [t9Sess purgeIdleState];
                        [proxy reset];
                        proxy.secureTextEntry = NO;
                        NSUUID *aUUID = [NSUUID UUID];
                        proxy.documentIdentifier = aUUID;
                        [vc textDidChange:nil];
                        assert([[vc valueForKey:@"_lastDocumentID"] isEqual:aUUID]);

                        if (opMode == 0) {
                            // Type 4-syllable T9 "64426744543" ("nihaoshijie") and pick a partial 2-char prefix candidate if present,
                            // or switch temporarily to 26-key to guarantee partial candidate + remaining tail!
                            if (grid.t9Layout) tapUIButton(bar, @"cand_layout");
                            assert(!grid.t9Layout);
                            for (NSUInteger i = 0; i < 11; ++i) {
                                NSString *ch = [@"nihaoshijie" substringWithRange:NSMakeRange(i, 1)];
                                tapGridKey(grid, [NSString stringWithFormat:@"key_%@", ch]);
                            }
                            assert([t9Sess.raw isEqualToString:@"nihaoshijie"] && proxy.markedRange.location != NSNotFound);
                            NSInteger partialIdx = -1;
                            for (NSUInteger ci = 0; ci < t9Sess.items.count; ++ci) {
                                if (t9Sess.items[ci].consumed > 0 && t9Sess.items[ci].consumed < t9Sess.raw.length) {
                                    partialIdx = (NSInteger)ci;
                                    break;
                                }
                            }
                            assert(partialIdx >= 0);
                            NSUUID *targetDoc = (idMode == 0) ? [NSUUID UUID] : nil;
                            proxy.unmarkCallCount = 0;
                            proxy.silentSwitchTargetDocID = targetDoc;
                            proxy.silentSwitchTargetPreedit = @"shi";
                            proxy.silentSwitchDocOnNextSetMarked = YES;
                            [vc candidateBar:bar didSelectCandidate:nil atIndex:partialIdx];
                            assert(proxy.unmarkCallCount == 0);
                            assert([proxy.storage isEqualToString:@"B:shi"] && NSEqualRanges(proxy.markedRange, NSMakeRange(2, 3)));
                            assert(t9Sess.raw.length == 0 && t9Sess.context.length == 0);
                            assert([t9Sess.learning rank:@[] input:@"nihao"].count == 0);
                            assert([t9Sess.learning rank:@[] input:@"nihaoshijie"].count == 0);
                            if (idMode == 0) assert([[vc valueForKey:@"_lastDocumentID"] isEqual:targetDoc]);
                            else assert([vc valueForKey:@"_lastDocumentID"] == nil);
                            if (!grid.t9Layout) tapUIButton(bar, @"cand_layout");
                        } else if (opMode == 1) {
                            for (NSUInteger i = 0; i < 4; ++i) {
                                NSString *d = [@"6442" substringWithRange:NSMakeRange(i, 1)];
                                tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                            }
                            assert(t9Sess.raw.length == 4 && proxy.markedRange.location != NSNotFound);
                            NSUUID *targetDoc = (idMode == 0) ? [NSUUID UUID] : nil;
                            proxy.unmarkCallCount = 0;
                            proxy.silentSwitchTargetDocID = targetDoc;
                            proxy.silentSwitchTargetPreedit = @"shi";
                            proxy.silentSwitchDocOnNextSetMarked = YES;
                            tapGridKey(grid, @"key_space");
                            assert(proxy.unmarkCallCount == 0);
                            assert([proxy.storage isEqualToString:@"B:shi"] && NSEqualRanges(proxy.markedRange, NSMakeRange(2, 3)));
                            assert(t9Sess.raw.length == 0 && t9Sess.context.length == 0);
                            assert([t9Sess.learning rank:@[] input:@"6442"].count == 0);
                            assert([t9Sess.learning rank:@[] input:@"niha"].count == 0);
                        } else {
                            tapGridKey(grid, @"key_t9_6");
                            assert(t9Sess.raw.length == 1 && proxy.markedRange.location != NSNotFound);
                            NSUUID *targetDoc = (idMode == 0) ? [NSUUID UUID] : nil;
                            proxy.unmarkCallCount = 0;
                            proxy.silentSwitchTargetDocID = targetDoc;
                            proxy.silentSwitchTargetPreedit = @"shi";
                            proxy.silentSwitchDocOnNextSetMarked = YES;
                            tapGridKey(grid, @"key_backspace");
                            assert(proxy.unmarkCallCount == 0);
                            assert([proxy.storage isEqualToString:@"B:shi"] && NSEqualRanges(proxy.markedRange, NSMakeRange(2, 3)));
                            assert(t9Sess.raw.length == 0);
                        }
                        proxy.silentSwitchDocOnNextSetMarked = NO;
                        proxy.documentIdentifier = [NSUUID UUID];
                        [vc textDidChange:nil];
                    }
                }

                // (b3-firstkey) Audit First-Key Context-Read Faults, Mid-Read Switch & Secure Transition:
                // Exercise both 9-Key and 26-Key on the VERY FIRST key (`!_hasMarkedText`):
                //   0 = `documentContextBeforeInput` throws (`failNextContextBefore`)
                //   1 = `documentContextAfterInput` throws (`failNextContextAfter`)
                //   2 = proxy switches to B ("B:") during `documentContextBeforeInput` (`switchDocOnNextContextBefore`)
                //   3 = proxy turns secure during `documentContextBeforeInput` (`switchToSecureOnNextContextBefore`)
                //   4 = `hasText` throws right after first `setMarkedText:` (`failNextHasText`)
                for (int layoutIdx = 0; layoutIdx < 2; ++layoutIdx) {
                    BOOL wantT9 = (layoutIdx == 0);
                    if (grid.t9Layout != wantT9) tapUIButton(bar, @"cand_layout");
                    NSString *firstKeyID = wantT9 ? @"key_t9_6" : @"key_n";
                    NSString *secondKeyID = wantT9 ? @"key_t9_4" : @"key_i";
                    for (int fkCase = 0; fkCase < 5; ++fkCase) {
                        [[QPSharedConfig openLearnedStore] erase];
                        [t9Sess clear];
                        [t9Sess purgeIdleState];
                        [proxy reset];
                        proxy.secureTextEntry = NO;
                        proxy.documentIdentifier = [NSUUID UUID];
                        [proxy.storage setString:@"A:"];
                        proxy.cursor = 2;
                        [vc textDidChange:nil];
                        proxy.setMarkedCallCount = 0;

                        if (fkCase == 0) proxy.failNextContextBefore = YES;
                        else if (fkCase == 1) proxy.failNextContextAfter = YES;
                        else if (fkCase == 2) proxy.switchDocOnNextContextBefore = YES;
                        else if (fkCase == 3) proxy.switchToSecureOnNextContextBefore = YES;
                        else if (fkCase == 4) proxy.failNextHasText = YES;

                        tapGridKey(grid, firstKeyID);
                        if (fkCase <= 1) {
                            // Context read threw: zero crash, zero setMarkedText call, next key recovers cleanly!
                            if (fkCase == 0) {
                                assert(proxy.beforeContextReadCount == 1 && proxy.afterContextReadCount == 0);
                            } else {
                                assert(proxy.beforeContextReadCount == 1 && proxy.afterContextReadCount == 1);
                            }
                            assert(proxy.setMarkedCallCount == 0 && t9Sess.raw.length == 0);
                            assert([proxy.storage isEqualToString:@"A:"] && proxy.markedRange.location == NSNotFound);
                            tapGridKey(grid, firstKeyID);
                            tapGridKey(grid, secondKeyID);
                            tapGridKey(grid, @"key_space");
                            assert([proxy.storage hasPrefix:@"A:"] && proxy.storage.length > 2 && proxy.markedRange.location == NSNotFound);
                        } else if (fkCase == 2) {
                            // Switched to B during `documentContextBeforeInput`: MUST NOT read `documentContextAfterInput` or write to B!
                            assert(proxy.beforeContextReadCount == 1 && proxy.afterContextReadCount == 0);
                            assert(proxy.setMarkedCallCount == 0 && t9Sess.raw.length == 0);
                            assert([proxy.storage isEqualToString:@"B:"] && proxy.markedRange.location == NSNotFound);
                            tapGridKey(grid, firstKeyID);
                            tapGridKey(grid, secondKeyID);
                            tapGridKey(grid, @"key_space");
                            assert([proxy.storage hasPrefix:@"B:"] && proxy.storage.length > 2 && proxy.markedRange.location == NSNotFound);
                        } else if (fkCase == 3) {
                            // Switched to secure during `documentContextBeforeInput`: MUST NOT read `documentContextAfterInput`!
                            assert(proxy.beforeContextReadCount == 1 && proxy.afterContextReadCount == 0);
                            assert(proxy.setMarkedCallCount == 1);
                            tapGridKey(grid, secondKeyID);
                            tapGridKey(grid, @"key_space");
                            assert(t9Sess.context.length == 0);
                            assert([t9Sess.learning rank:@[] input:(wantT9 ? @"64" : @"ni")].count == 0);
                            proxy.secureTextEntry = NO;
                        } else {
                            // `hasText` threw after `setMarkedText:` succeeded: composition stays intact and commits cleanly!
                            assert(proxy.setMarkedCallCount == 1 && t9Sess.raw.length == 1);
                            tapGridKey(grid, secondKeyID);
                            tapGridKey(grid, @"key_space");
                            assert([proxy.storage hasPrefix:@"A:"] && proxy.storage.length > 2 && proxy.markedRange.location == NSNotFound);
                        }
                    }
                    if (!grid.t9Layout) tapUIButton(bar, @"cand_layout");
                }

                // (b4-midsecure) Audit Same-Document Transition to `secureTextEntry = YES` During Commit With Delayed `textDidChange:`:
                // Fixed `documentIdentifier`, zero `textDidChange:` notification:
                //   0 = single-word commit ("shijie" -> "世界"), `onUnmarkText` flips `secureTextEntry = YES`
                //   1 = multi-segment commit ("nihaoshijie": pick "你好" normal, then pick "世界" where `onUnmarkText` flips `secureTextEntry = YES`)
                //   2 = `secureTextEntry` throws (`failNextSecureQuery = YES`) on post-commit check (unknown security -> fail closed!)
                //   3 = direct punctuation ("，") where `onInsertText` flips `secureTextEntry = YES`
                if (grid.t9Layout) tapUIButton(bar, @"cand_layout");
                for (int secCase = 0; secCase < 4; ++secCase) {
                    [[QPSharedConfig openLearnedStore] erase];
                    [t9Sess clear];
                    [t9Sess purgeIdleState];
                    [proxy reset];
                    NSUUID *fixedDoc = [NSUUID UUID];
                    proxy.documentIdentifier = fixedDoc;
                    proxy.secureTextEntry = NO;
                    [vc textDidChange:nil];

                    if (secCase == 0 || secCase == 2) {
                        for (NSUInteger i = 0; i < 6; ++i) {
                            NSString *ch = [@"shijie" substringWithRange:NSMakeRange(i, 1)];
                            tapGridKey(grid, [NSString stringWithFormat:@"key_%@", ch]);
                        }
                        __weak MockDocumentProxy *weakP = proxy;
                        proxy.onUnmarkText = ^{
                            if (secCase == 0) weakP.secureTextEntry = YES;
                            else weakP.failNextSecureQuery = YES;
                        };
                        tapGridKey(grid, @"key_space");
                        assert([proxy.documentIdentifier isEqual:fixedDoc]);
                        assert(t9Sess.context.length == 0);
                        assert([t9Sess.learning rank:@[] input:@"shijie"].count == 0);
                    } else if (secCase == 1) {
                        for (NSUInteger i = 0; i < 11; ++i) {
                            NSString *ch = [@"nihaoshijie" substringWithRange:NSMakeRange(i, 1)];
                            tapGridKey(grid, [NSString stringWithFormat:@"key_%@", ch]);
                        }
                        NSInteger partialIdx = -1;
                        for (NSUInteger idx = 0; idx < t9Sess.items.count; ++idx) {
                            if (t9Sess.items[idx].consumed > 0 && t9Sess.items[idx].consumed < t9Sess.raw.length) {
                                partialIdx = (NSInteger)idx;
                                break;
                            }
                        }
                        assert(partialIdx >= 0);
                        [vc candidateBar:bar didSelectCandidate:nil atIndex:(NSUInteger)partialIdx];
                        assert(t9Sess.context.length > 0);
                        __weak MockDocumentProxy *weakP = proxy;
                        proxy.onUnmarkText = ^{
                            weakP.secureTextEntry = YES;
                        };
                        tapGridKey(grid, @"key_space");
                        assert([proxy.documentIdentifier isEqual:fixedDoc]);
                        // Turning secure during 2nd segment MUST wipe prior context & phrase join and skip learning "世界" / "你好世界"!
                        assert(t9Sess.context.length == 0);
                        assert([t9Sess.learning rank:@[] input:@"shijie"].count == 0);
                        assert([t9Sess.learning rank:@[] input:@"nihaoshijie"].count == 0);
                    } else {
                        [proxy insertText:@"你好"];
                        [t9Sess recordOutput:@"你好" endingAt:2 client:nil];
                        assert(t9Sess.context.length == 2);
                        __weak MockDocumentProxy *weakP = proxy;
                        proxy.onInsertText = ^{
                            weakP.secureTextEntry = YES;
                        };
                        [vc keyGrid:grid didTapSwipeUpText:@"，"];
                        assert(t9Sess.context.length == 0);
                    }
                    proxy.secureTextEntry = NO;
                    proxy.failNextSecureQuery = NO;
                    [vc textDidChange:nil];
                }

                // (b5-doublespace) Audit Double-Space Period Replacement Mid-Step Switch & Exception Safety:
                //   0 = `deleteBackward` succeeds in A ("好 " -> "好"), then proxy switches to B ("B:abc") before `insertText:@"。"`
                //   1 = `deleteBackward` succeeds in A ("好 " -> "好"), then `insertText:@"。"` throws (`failNextInsert`)
                //   2 = `documentContextBeforeInput` throws (`failNextContextBefore`) on 2nd Space
                //   3 = `documentContextBeforeInput` switches to B ("B:") before `deleteBackward`
                for (int dsCase = 0; dsCase < 4; ++dsCase) {
                    [t9Sess clear];
                    [proxy reset];
                    proxy.secureTextEntry = NO;
                    proxy.documentIdentifier = [NSUUID UUID];
                    [proxy.storage setString:@"好"];
                    proxy.cursor = 1;
                    [vc textDidChange:nil];

                    // 1st Space inserts " " and arms `_lastSpaceTime`:
                    tapGridKey(grid, @"key_space");
                    assert([proxy.storage isEqualToString:@"好 "]);

                    if (dsCase == 0) {
                        proxy.switchDocOnNextDeleteBackward = YES;
                        tapGridKey(grid, @"key_space");
                        // Field B MUST NOT receive "。", and pressing Space again in B inserts " " without deleting 'c'!
                        assert([proxy.storage isEqualToString:@"B:abc"]);
                        tapGridKey(grid, @"key_space");
                        assert([proxy.storage isEqualToString:@"B:abc "]);
                    } else if (dsCase == 1) {
                        proxy.failNextInsert = YES;
                        tapGridKey(grid, @"key_space");
                        assert([proxy.storage isEqualToString:@"好"]);
                        // Retrying Space MUST insert a normal space ("好 "), NEVER delete '好'!
                        tapGridKey(grid, @"key_space");
                        assert([proxy.storage isEqualToString:@"好 "]);
                    } else if (dsCase == 2) {
                        proxy.failNextContextBefore = YES;
                        tapGridKey(grid, @"key_space");
                        assert([proxy.storage isEqualToString:@"好 "]);
                        tapGridKey(grid, @"key_space");
                        assert([proxy.storage isEqualToString:@"好  "]);
                    } else {
                        proxy.switchDocOnNextContextBefore = YES;
                        tapGridKey(grid, @"key_space");
                        assert([proxy.storage isEqualToString:@"B:"]);
                        tapGridKey(grid, @"key_space");
                        assert([proxy.storage isEqualToString:@"B: "]);
                    }
                }

                // (b6-disappear) Audit `viewWillDisappear:` Target Verification & Two-Step Clear/Unmark Isolation:
                //   0 = Proxy switched from A (composing) to B ("B:shi" marked at {2, 3}) BEFORE `viewWillDisappear:`
                //   1 = Proxy switches from A to B ("B:shi" marked at {2, 3}) DURING step 1 (`setMarkedText:@""`) of `viewWillDisappear:`
                //   2 = Proxy remains on A throughout `viewWillDisappear:` (A's preedit cleared and unmarked cleanly)
                if (grid.t9Layout) tapUIButton(bar, @"cand_layout");
                for (int disCase = 0; disCase < 3; ++disCase) {
                    [t9Sess clear];
                    [t9Sess purgeIdleState];
                    [proxy reset];
                    proxy.secureTextEntry = NO;
                    proxy.documentIdentifier = [NSUUID UUID];
                    [proxy.storage setString:@"A:"];
                    proxy.cursor = 2;
                    [vc viewWillAppear:NO];
                    [vc textDidChange:nil];
                    tapGridKey(grid, @"key_n");
                    tapGridKey(grid, @"key_i");
                    assert(t9Sess.raw.length == 2 && proxy.markedRange.location != NSNotFound);

                    proxy.setMarkedCallCount = 0;
                    proxy.unmarkCallCount = 0;
                    if (disCase == 0) {
                        proxy.documentIdentifier = [NSUUID UUID];
                        [proxy.storage setString:@"B:shi"];
                        proxy.markedRange = NSMakeRange(2, 3);
                        proxy.cursor = 5;
                        [vc viewWillDisappear:NO];
                        assert(proxy.setMarkedCallCount == 0 && proxy.unmarkCallCount == 0);
                        assert([proxy.storage isEqualToString:@"B:shi"] && NSEqualRanges(proxy.markedRange, NSMakeRange(2, 3)));
                    } else if (disCase == 1) {
                        proxy.silentSwitchTargetDocID = [NSUUID UUID];
                        proxy.silentSwitchTargetPreedit = @"shi";
                        proxy.silentSwitchDocOnNextSetMarked = YES;
                        [vc viewWillDisappear:NO];
                        assert(proxy.setMarkedCallCount == 1 && proxy.unmarkCallCount == 0);
                        assert([proxy.storage isEqualToString:@"B:shi"] && NSEqualRanges(proxy.markedRange, NSMakeRange(2, 3)));
                    } else {
                        [vc viewWillDisappear:NO];
                        assert(proxy.setMarkedCallCount == 1 && proxy.unmarkCallCount == 1);
                        assert([proxy.storage isEqualToString:@"A:"] && proxy.markedRange.location == NSNotFound);
                    }
                    assert(t9Sess.raw.length == 0 && !grid.composing);
                    [vc viewWillAppear:NO];
                }

                // (b7-secure-tri-state) Audit 3-State `secureTextEntry` Query (Missing Selector vs Exception vs Explicit NO):
                //   0 = Missing `-isSecureTextEntry` selector (`NoSecureSelectorProxy`) -> Unknown -> fail closed (0 context reads, 0 learning)!
                //   1 = Throwing `-isSecureTextEntry` (`failSecureQueryCount = 32`) -> Unknown -> fail closed (0 context reads, 0 learning)!
                //   2 = Explicit `isSecureTextEntry == NO` -> ConfirmedNonSecure -> reads context & records learning normally!
                for (int triMode = 0; triMode < 3; ++triMode) {
                    [[QPSharedConfig openLearnedStore] erase];
                    [t9Sess clear];
                    [t9Sess purgeIdleState];
                    [proxy reset];
                    proxy.secureTextEntry = NO;
                    proxy.documentIdentifier = [NSUUID UUID];
                    NoSecureSelectorProxy *noSecWrapper = nil;
                    if (triMode == 0) {
                        noSecWrapper = [NoSecureSelectorProxy new];
                        noSecWrapper.target = proxy;
                        vc.mockProxy = (id<UITextDocumentProxy>)noSecWrapper;
                    } else {
                        vc.mockProxy = proxy;
                    }
                    [vc textDidChange:nil];
                    proxy.beforeContextReadCount = 0;
                    proxy.afterContextReadCount = 0;
                    if (triMode == 1) {
                        proxy.failSecureQueryCount = 32;
                    }
                    for (NSUInteger i = 0; i < 6; ++i) {
                        NSString *ch = [@"shijie" substringWithRange:NSMakeRange(i, 1)];
                        tapGridKey(grid, [NSString stringWithFormat:@"key_%@", ch]);
                    }
                    if (triMode < 2) {
                        assert([vc isSecureProxy] == YES);
                        assert(proxy.beforeContextReadCount == 0 && proxy.afterContextReadCount == 0);
                    } else {
                        assert([vc isSecureProxy] == NO);
                        assert(proxy.beforeContextReadCount > 0);
                    }
                    tapGridKey(grid, @"key_space");
                    if (triMode < 2) {
                        assert(proxy.beforeContextReadCount == 0 && proxy.afterContextReadCount == 0);
                        assert(t9Sess.context.length == 0);
                        assert([t9Sess.learning rank:@[] input:@"shijie"].count == 0);
                    } else {
                        assert(t9Sess.context.length > 0);
                        assert([t9Sess.learning rank:@[] input:@"shijie"].count > 0);
                    }
                    proxy.failSecureQueryCount = 0;
                    vc.mockProxy = proxy;
                }

                // (b8-laterank-samedoc-secure) Audit Same-Document Transition to `secureTextEntry = YES` Before Late Ranking
                // With Delayed `textDidChange:` across 26-Key (`woxiangcifan` -> `我想吃饭`) and 9-Key (`4826543`):
                //   Verify old candidates & pinyin reset immediately on `lateRanking`, and next Space closes mark & inserts " " cleanly!
                for (int layoutMode = 0; layoutMode < 2; ++layoutMode) {
                    BOOL wantT9 = (layoutMode == 1);
                    if (grid.t9Layout != wantT9) tapUIButton(bar, @"cand_layout");
                    NSUUID *sameDoc = [NSUUID UUID];
                    NSString *prefixInDoc = wantT9 ? switchCtx : @"";
                    [[QPSharedConfig openLearnedStore] erase];
                    [t9Sess clear];
                    [t9Sess purgeIdleState];
                    [proxy reset];
                    proxy.documentIdentifier = sameDoc;
                    proxy.secureTextEntry = NO;
                    [vc textDidChange:nil];
                    if (!wantT9) {
                        NSString *prefix26 = @"woxiangcifa";
                        for (NSUInteger i = 0; i < prefix26.length; ++i) {
                            NSString *ch = [prefix26 substringWithRange:NSMakeRange(i, 1)];
                            tapGridKey(grid, [NSString stringWithFormat:@"key_%@", ch]);
                        }
                    } else {
                        [proxy insertText:switchCtx];
                        [t9Sess recordOutput:switchCtx endingAt:switchCtx.length client:nil];
                        for (NSUInteger i = 0; i < 6; ++i) {
                            NSString *d = [@"482654" substringWithRange:NSMakeRange(i, 1)];
                            tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                        }
                    }
                    void (^origRefreshSec)(dispatch_block_t) = [t9Sess.refreshCandidates copy];
                    __block NSUInteger secRefreshCount = 0;
                    t9Sess.refreshCandidates = ^(dispatch_block_t apply) {
                        secRefreshCount++;
                        if (origRefreshSec) origRefreshSec(apply);
                    };
                    ctrlRanker.deferNext = YES;
                    tapGridKey(grid, wantT9 ? @"key_t9_3" : @"key_n");
                    assert(t9Sess.raw.length > 0 && findByID(bar, @"cand_0") != nil && proxy.markedRange.location != NSNotFound);
                    NSString *markedBeforeSecure = [proxy.markedSubstring copy];

                    // Same document flips to secureTextEntry = YES while lateRanking is queued, with NO textDidChange:!
                    proxy.secureTextEntry = YES;
                    [ctrlRanker deliverDeferredLateRanking];
                    t9Sess.refreshCandidates = origRefreshSec;
                    assert(!ctrlRanker.lastWasCancelled && !ctrlRanker.lastWasExpired);
                    assert(ctrlRanker.lastTopCandidateChanged && ctrlRanker.lastPublishCallCount == 1 && secRefreshCount == 1);

                    assert([proxy.documentIdentifier isEqual:sameDoc]);
                    assert(t9Sess.raw.length == 0 && t9Sess.items.count == 0 && !grid.composing);
                    assert(findByID(bar, @"cand_0") == nil);
                    assert(t9Sess.context.length == 0);

                    // Next Space closes any open markedRange via `unmarkText` and inserts a plain space without committing old candidates!
                    proxy.beforeContextReadCount = 0;
                    tapGridKey(grid, @"key_space");
                    assert(proxy.markedRange.location == NSNotFound);
                    assert(proxy.beforeContextReadCount == 0);
                    assert([proxy.storage isEqualToString:[[prefixInDoc stringByAppendingString:markedBeforeSecure] stringByAppendingString:@" "]]);
                    assert(t9Sess.context.length == 0);
                    assert([[QPSharedConfig openLearnedStore] rank:@[] input:(wantT9 ? @"4826543" : @"woxiangcifan")].count == 0);

                    proxy.secureTextEntry = NO;
                    [vc textDidChange:nil];
                }

                // (b9-textdidchange-switch) Audit `textDidChange:` Mid-Read Target Switch & Unverified Document ID:
                //   0 = Proxy switches from A (composing) to B ("B:shi" marked at {2, 3}) during `documentContextBeforeInput`
                //   1 = Proxy switches from A (composing) to B ("B:shi" marked at {2, 3}) during `hasText`
                //   2 = `documentIdentifier` throws at entry to `textDidChange:` (`failNextDocumentID`)
                //   In ALL cases, B / unverified proxy MUST receive ZERO `unmarkText` calls (`unmarkCallCount == 0`)!
                if (grid.t9Layout) tapUIButton(bar, @"cand_layout");
                for (int tdcCase = 0; tdcCase < 3; ++tdcCase) {
                    [t9Sess clear];
                    [t9Sess purgeIdleState];
                    [proxy reset];
                    proxy.secureTextEntry = NO;
                    proxy.documentIdentifier = [NSUUID UUID];
                    [proxy.storage setString:@"A:"];
                    proxy.cursor = 2;
                    [vc textDidChange:nil];
                    tapGridKey(grid, @"key_n");
                    tapGridKey(grid, @"key_i");
                    assert(t9Sess.raw.length == 2 && proxy.markedRange.location != NSNotFound);

                    proxy.unmarkCallCount = 0;
                    proxy.selectedTextReadCount = 0;
                    if (tdcCase == 0) {
                        proxy.silentSwitchTargetDocID = [NSUUID UUID];
                        proxy.silentSwitchTargetPreedit = @"shi";
                        proxy.switchDocOnNextContextBefore = YES;
                        [vc textDidChange:nil];
                        assert(proxy.unmarkCallCount == 0);
                        assert([proxy.storage isEqualToString:@"B:shi"] && NSEqualRanges(proxy.markedRange, NSMakeRange(2, 3)));
                    } else if (tdcCase == 1) {
                        proxy.silentSwitchTargetDocID = [NSUUID UUID];
                        proxy.silentSwitchTargetPreedit = @"shi";
                        proxy.overrideHasTextFalse = YES;
                        proxy.switchDocOnNextHasText = YES;
                        [vc textDidChange:nil];
                        assert(proxy.unmarkCallCount == 0 && proxy.selectedTextReadCount == 0);
                        assert([proxy.storage isEqualToString:@"B:shi"] && NSEqualRanges(proxy.markedRange, NSMakeRange(2, 3)));
                        proxy.overrideHasTextFalse = NO;
                    } else {
                        proxy.failNextDocumentID = YES;
                        [vc textDidChange:nil];
                        assert(proxy.unmarkCallCount == 0);
                    }
                    assert(t9Sess.raw.length == 0 && !grid.composing);
                    proxy.markedRange = NSMakeRange(NSNotFound, 0);
                    proxy.documentIdentifier = [NSUUID UUID];
                    [vc textDidChange:nil];
                }

                // (b10-hastext-selectedtext-boundary) Audit `hasText == NO` -> `selectedText` Step Boundary:
                //   0 = `hasText` returns NO while staying non-secure on same doc -> `selectedText` IS queried (`selectedTextReadCount == 1`)
                //   1 = `hasText` returns NO and flips `secureTextEntry = YES` -> `selectedText` MUST NOT be queried (`selectedTextReadCount == 0`)
                //   2 = `hasText` returns NO and switches document to B -> `selectedText` MUST NOT be queried (`selectedTextReadCount == 0`)
                for (int hsCase = 0; hsCase < 3; ++hsCase) {
                    [t9Sess clear];
                    [t9Sess purgeIdleState];
                    [proxy reset];
                    proxy.secureTextEntry = NO;
                    proxy.documentIdentifier = [NSUUID UUID];
                    [proxy.storage setString:@"A:"];
                    proxy.cursor = 2;
                    [vc textDidChange:nil];

                    proxy.overrideHasTextFalse = YES;
                    proxy.hasTextReadCount = 0;
                    proxy.selectedTextReadCount = 0;
                    if (hsCase == 1) {
                        proxy.switchToSecureOnNextHasText = YES;
                    } else if (hsCase == 2) {
                        proxy.silentSwitchTargetDocID = [NSUUID UUID];
                        proxy.silentSwitchTargetPreedit = @"shi";
                        proxy.switchDocOnNextHasText = YES;
                    }
                    tapGridKey(grid, @"key_n");
                    assert(proxy.hasTextReadCount == 1);
                    if (hsCase == 0) {
                        assert(proxy.selectedTextReadCount == 1);
                    } else {
                        assert(proxy.selectedTextReadCount == 0);
                    }
                    proxy.overrideHasTextFalse = NO;
                    proxy.secureTextEntry = NO;
                    proxy.markedRange = NSMakeRange(NSNotFound, 0);
                    proxy.documentIdentifier = [NSUUID UUID];
                    [vc textDidChange:nil];
                }
                if (!grid.t9Layout) tapUIButton(bar, @"cand_layout");

                // Fault modes across Candidate Selection (Space), Return, and Backspace:
                // 0 = persistent pre-effect rejection (`failSetMarkedCount = 2`)
                // 1 = post-effect throw + WebKit-style context (`includeMarkedInContextBefore + failAfterMutatingSetMarked`)
                // 2 = post-effect throw + UIKit-style host hiding preedit (`!includeMarkedInContextBefore + failAfterMutatingSetMarked`)
                // 3 = post-effect throw + host returns stale/empty context (`overrideContextBeforeOnce = @""`)
                // 4 = post-effect throw + context read throws (`failNextContextBefore`)
                // 5 = single transient pre-effect throw (`failNextSetMarked`)
                // 6 = post-write property query throw (`failNextHasText` after setMarkedText: succeeded)
                // 7 = mid-exception switch to field B (`switchDocOnNextSetMarked`)
                // 8 = mid-exception switch to secure field B (`switchDocOnNextSetMarked + switchToSecureOnNextSetMarked`)
                // 9 = post-effect throw + host returns full OLD preedit (`switchCtx + syncMarked`) -> must still synchronize!
                // 10 = mid-context-read switch to field B (`failNextSetMarked + switchDocOnNextContextBefore`) -> 2nd setMarkedText: MUST NOT run!
                // 11 = mid-context-read switch to secure (`failNextSetMarked + switchToSecureOnNextContextBefore`) -> 2nd setMarkedText: MUST NOT run!
                for (int faultMode = 0; faultMode < 12; ++faultMode) {
                    for (int followKey = 0; followKey < 3; ++followKey) { // 0 = Return, 1 = Backspace, 2 = Space (candidate commit)
                        [[QPSharedConfig openLearnedStore] erase];
                        [t9Sess clear];
                        [proxy reset];
                        proxy.secureTextEntry = NO;
                        [vc textDidChange:nil];
                        if (t9Sess.learning) [t9Sess.learning erase];
                        proxy.includeMarkedInContextBefore = (faultMode == 1 || faultMode == 9);
                        [proxy insertText:switchCtx];
                        [t9Sess recordOutput:switchCtx endingAt:switchCtx.length client:nil];
                        for (NSUInteger i = 0; i < 6; ++i) {
                            NSString *d = [@"4826543" substringWithRange:NSMakeRange(i, 1)];
                            tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                        }
                        void (^origRefreshF)(dispatch_block_t) = [t9Sess.refreshCandidates copy];
                        __block NSUInteger faultRefreshCount = 0;
                        t9Sess.refreshCandidates = ^(dispatch_block_t apply) {
                            faultRefreshCount++;
                            if (origRefreshF) origRefreshF(apply);
                        };
                        ctrlRanker.deferNext = YES;
                        tapGridKey(grid, @"key_t9_3");
                        NSString *syncWord = [t9Sess.items.firstObject.text copy];
                        NSString *syncMarked = [proxy.markedSubstring copy];
                        assert([syncWord isEqualToString:lexTopWord] && [syncMarked isEqualToString:lexTopPy]);
                        proxy.setMarkedCallCount = 0;

                        if (faultMode == 0) {
                            proxy.failSetMarkedCount = 2;
                        } else if ((faultMode >= 1 && faultMode <= 4) || faultMode == 9) {
                            proxy.failAfterMutatingSetMarked = YES;
                            if (faultMode == 3) proxy.overrideContextBeforeOnce = @"";
                            else if (faultMode == 4) proxy.failNextContextBefore = YES;
                            else if (faultMode == 9) proxy.overrideContextBeforeOnce = [switchCtx stringByAppendingString:syncMarked];
                        } else if (faultMode == 5) {
                            proxy.failNextSetMarked = YES;
                        } else if (faultMode == 6) {
                            proxy.failNextHasText = YES;
                        } else if (faultMode == 7) {
                            proxy.switchDocOnNextSetMarked = YES;
                        } else if (faultMode == 8) {
                            proxy.switchDocOnNextSetMarked = YES;
                            proxy.switchToSecureOnNextSetMarked = YES;
                        } else if (faultMode == 10) {
                            proxy.failNextSetMarked = YES;
                            proxy.switchDocOnNextContextBefore = YES;
                        } else {
                            proxy.failNextSetMarked = YES;
                            proxy.switchToSecureOnNextContextBefore = YES;
                        }
                        [ctrlRanker deliverDeferredLateRanking];
                        t9Sess.refreshCandidates = origRefreshF;
                        assert(!ctrlRanker.lastWasCancelled && !ctrlRanker.lastWasExpired);
                        assert(ctrlRanker.lastTopCandidateChanged && ctrlRanker.lastPublishCallCount == 1 && faultRefreshCount == 1);

                        if ((faultMode >= 1 && faultMode <= 6) || faultMode == 9) {
                            // Host & candidate bar stayed 100% synchronized on the new reading (even when UIKit hid preedit,
                            // returned empty/old context, or threw on documentContextBeforeInput)!
                            NSString *lateWord = [t9Sess.items.firstObject.text copy];
                            NSString *latePreedit = [t9Sess.preedit copy];
                            assert(![lateWord isEqualToString:syncWord] && ![latePreedit isEqualToString:syncMarked]);
                            assert([proxy.markedSubstring isEqualToString:latePreedit]);
                            assert([[(UIButton *)findByID(bar, @"cand_0") titleForState:UIControlStateNormal] isEqualToString:lateWord]);
                            [vc textDidChange:nil];
                            assert([t9Sess.raw isEqualToString:@"4826543"]);
                            if (followKey == 0) {
                                tapGridKey(grid, @"key_return");
                                NSString *expectRaw = [latePreedit stringByReplacingOccurrencesOfString:@" " withString:@""];
                                assert([proxy.storage isEqualToString:[switchCtx stringByAppendingString:expectRaw]]);
                                assert(proxy.markedRange.location == NSNotFound);
                            } else if (followKey == 1) {
                                tapGridKey(grid, @"key_backspace");
                                assert([t9Sess.raw isEqualToString:@"482654"]);
                                assert([proxy.markedSubstring isEqualToString:t9Sess.preedit]);
                            } else {
                                tapGridKey(grid, @"key_space");
                                assert([proxy.storage isEqualToString:[switchCtx stringByAppendingString:lateWord]]);
                                assert(proxy.markedRange.location == NSNotFound && !t9Sess.raw.length);
                            }
                        } else if (faultMode == 0) {
                            assert([proxy.markedSubstring isEqualToString:syncMarked]);
                            assert([t9Sess.items.firstObject.text isEqualToString:syncWord]);
                            assert([[(UIButton *)findByID(bar, @"cand_0") titleForState:UIControlStateNormal] isEqualToString:syncWord]);
                            if (followKey == 0) {
                                tapGridKey(grid, @"key_return");
                                NSString *expectRaw = [syncMarked stringByReplacingOccurrencesOfString:@" " withString:@""];
                                assert([proxy.storage isEqualToString:[switchCtx stringByAppendingString:expectRaw]]);
                                assert(proxy.markedRange.location == NSNotFound && !t9Sess.raw.length);
                            } else if (followKey == 1) {
                                tapGridKey(grid, @"key_backspace");
                                assert([t9Sess.raw isEqualToString:@"482654"]);
                                assert([proxy.markedSubstring isEqualToString:t9Sess.preedit]);
                            } else {
                                tapGridKey(grid, @"key_space");
                                assert([proxy.storage isEqualToString:[switchCtx stringByAppendingString:syncWord]]);
                                assert(proxy.markedRange.location == NSNotFound && !t9Sess.raw.length);
                            }
                        } else {
                            // Mid-exception or mid-context-read switch to B / secure:
                            // For faultMode 10 & 11, 2nd setMarkedText: MUST NOT have occurred (`setMarkedCallCount == 1`)!
                            if (faultMode >= 10) {
                                assert(proxy.setMarkedCallCount == 1);
                            }
                            if (faultMode != 11) {
                                assert([proxy.storage isEqualToString:@"B:"] && proxy.markedRange.location == NSNotFound);
                            }
                            assert(t9Sess.raw.length == 0 && !grid.composing && findByID(bar, @"cand_0") == nil);
                            if (faultMode == 11) {
                                [proxy.storage setString:@"B:"];
                                proxy.cursor = 2;
                                proxy.markedRange = NSMakeRange(NSNotFound, 0);
                            }
                            if (followKey == 0) {
                                tapGridKey(grid, @"key_return");
                                assert([proxy.storage isEqualToString:@"B:\n"] && proxy.markedRange.location == NSNotFound);
                            } else if (followKey == 1) {
                                tapGridKey(grid, @"key_backspace");
                                assert([proxy.storage isEqualToString:@"B"] && proxy.markedRange.location == NSNotFound);
                            } else {
                                tapGridKey(grid, @"key_space");
                                assert([proxy.storage isEqualToString:@"B: "] && proxy.markedRange.location == NSNotFound);
                            }
                            proxy.secureTextEntry = NO;
                            [vc textDidChange:nil];
                        }
                        proxy.includeMarkedInContextBefore = NO;
                    }
                }

                // (b3) Audit iOS High 3: Consecutive `secureTextEntry` query failures on synchronous typing & commit
                // MUST fail closed (0 learned word frequencies, 0 context retention, 0 clipboard retention, 0 context reads)!
                [proxy reset];
                proxy.secureTextEntry = NO;
                [vc textDidChange:nil];
                assert(t9Sess.learning != nil);
                [t9Sess.learning erase];
                [t9Sess clear];
                [t9Sess purgeIdleState];
                proxy.contextReadCount = 0;
                proxy.failSecureQueryCount = 48;
                for (NSUInteger i = 0; i < 5; ++i) {
                    NSString *d = [@"744543" substringWithRange:NSMakeRange(i, 1)];
                    tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                }
                tapGridKey(grid, @"key_t9_3");
                assert([vc isSecureProxy] == YES);
                assert(t9Sess.learning == nil);
                assert(proxy.contextReadCount == 0);
                tapGridKey(grid, @"key_space");
                assert(proxy.markedRange.location == NSNotFound && proxy.storage.length > 0);
                assert(t9Sess.context.length == 0);
                assert([[QPSharedConfig openLearnedStore] rank:@[] input:@"shijie"].count == 0);
                assert([[QPSharedConfig openLearnedStore] rank:@[] input:@"744543"].count == 0);
                assert([t9Sess.quickText valuesFor:@"jt" learning:t9Sess.learning].count == 0);
                assert(proxy.contextReadCount == 0);
                assert([vc isSecureProxy] == YES);
                proxy.failSecureQueryCount = 0;
                assert([vc isSecureProxy] == NO);
                assert(t9Sess.learning != nil);
                [vc textDidChange:nil];

                // (b3-personal-phrases-privacy) Audit Personal-Phrase Isolation Under ConfirmedSecure & SecureUnknown:
                // Verify an already-learned/pinned personal word that promotes to #0 in ConfirmedNonSecure mode NEVER
                // participates in candidate generation when proxy reports secureTextEntry == YES or throws (Unknown),
                // across both 26-Key ("ceshi") and 9-Key ("7445"), and immediately resumes once ConfirmedNonSecure!
                for (int layoutMode = 0; layoutMode < 2; ++layoutMode) {
                    BOOL wantT9 = (layoutMode == 1);
                    if (grid.t9Layout != wantT9) tapUIButton(bar, @"cand_layout");
                    [proxy reset];
                    proxy.secureTextEntry = NO;
                    proxy.failSecureQueryCount = 0;
                    [vc textDidChange:nil];
                    assert(t9Sess.learning != nil);
                    [t9Sess.learning erase];
                    [t9Sess clear];

                    if (!wantT9) typeWord(@"ceshi");
                    else typeT9(@"7445");
                    assert(t9Sess.items.count >= 3);
                    NSString *baseLexTop = [t9Sess.items.firstObject.text copy];
                    NSUInteger pinIdx = NSNotFound;
                    NSString *pinnedPersonal = nil;
                    for (NSUInteger i = 1; i < MIN((NSUInteger)6, t9Sess.items.count); ++i) {
                        if (t9Sess.items[i].consumed == (wantT9 ? 4 : 5) &&
                            ![t9Sess.items[i].text isEqualToString:baseLexTop]) {
                            pinIdx = i;
                            pinnedPersonal = [t9Sess.items[i].text copy];
                            break;
                        }
                    }
                    assert(pinIdx != NSNotFound && pinnedPersonal.length > 0);
                    assert([t9Sess manage:(NSInteger)pinIdx action:WordPin]);
                    [t9Sess clear];
                    [proxy reset];

                    // Confirm pinned personal phrase promotes to candidate #0 in ConfirmedNonSecure mode:
                    if (!wantT9) typeWord(@"ceshi");
                    else typeT9(@"7445");
                    assert([t9Sess.items.firstObject.text isEqualToString:pinnedPersonal]);
                    [t9Sess clear];
                    [proxy reset];

                    // Mode 0 = ConfirmedSecure (`secureTextEntry == YES`), Mode 1 = SecureUnknown (`failSecureQueryCount = 32`)
                    for (int secMode = 0; secMode < 2; ++secMode) {
                        [t9Sess clear];
                        [proxy reset];
                        proxy.secureTextEntry = (secMode == 0);
                        proxy.failSecureQueryCount = (secMode == 1) ? 32 : 0;
                        if (!wantT9) {
                            for (NSString *ch in @[@"c", @"e", @"s", @"h", @"i"]) {
                                tapGridKey(grid, [NSString stringWithFormat:@"key_%@", ch]);
                            }
                        } else {
                            for (NSString *d in @[@"7", @"4", @"4", @"5"]) {
                                tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                            }
                        }
                        assert(t9Sess.learning == nil);
                        assert([t9Sess.items.firstObject.text isEqualToString:baseLexTop]);
                        assert(![t9Sess.items.firstObject.text isEqualToString:pinnedPersonal]);
                        assert(![t9Sess canManage:0]);
                    }

                    // Restore ConfirmedNonSecure -> personal pinned phrase immediately resumes at candidate #0:
                    [t9Sess clear];
                    [proxy reset];
                    proxy.secureTextEntry = NO;
                    proxy.failSecureQueryCount = 0;
                    [vc textDidChange:nil];
                    if (!wantT9) typeWord(@"ceshi");
                    else typeT9(@"7445");
                    assert(t9Sess.learning != nil);
                    assert([t9Sess.items.firstObject.text isEqualToString:pinnedPersonal]);
                    [t9Sess.learning erase];
                    [t9Sess clear];
                    [proxy reset];
                }
                if (!grid.t9Layout) tapUIButton(bar, @"cand_layout");

                // Also verify '64426' + filter 'mi' (`mi'426`) under controlled lateRanking delivery:
                // separately record and assert ticket generation, non-cancelled & non-expired status, top-candidate promotion,
                // UI + host preedit synchronization, `consumed == 5` (never 4), and single-write candidate selection!
                {
                    ControlledTestRankState *probeMiState = (ControlledTestRankState *)[ctrlRanker newCompositionState];
                    __block NSArray<Candidate *> *probeMiLate = nil;
                    probeMiState.lateRanking = ^(NSArray<Candidate *> *ranked, BOOL strong) {
                        (void)strong;
                        probeMiLate = ranked;
                    };
                    ctrlRanker.deferNext = YES;
                    NSArray<Candidate *> *probeMiSync = [ctrlRanker rank:origMiItems input:@"mi'426" context:@"我喜欢吃" state:probeMiState];
                    [ctrlRanker deliverDeferredLateRanking];
                    assert(!ctrlRanker.lastWasCancelled && !ctrlRanker.lastWasExpired);
                    assert(ctrlRanker.lastTopCandidateChanged && ctrlRanker.lastPublishCallCount == 1);
                    assert(probeMiLate.count >= 2);
                    assert(![probeMiLate.firstObject.text isEqualToString:probeMiSync.firstObject.text]);

                    [t9Sess clear];
                    [proxy reset];
                    [proxy insertText:@"我喜欢吃"];
                    [t9Sess recordOutput:@"我喜欢吃" endingAt:4 client:nil];
                    for (NSUInteger i = 0; i < 5; ++i) {
                        NSString *d = [@"64426" substringWithRange:NSMakeRange(i, 1)];
                        tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                    }
                    if (exp.hidden) tapUIButton(bar, @"cand_expand");
                    assert(!exp.hidden);

                    void (^origRefresh)(dispatch_block_t) = [t9Sess.refreshCandidates copy];
                    __block NSUInteger miRefreshInvokeCount = 0;
                    t9Sess.refreshCandidates = ^(dispatch_block_t apply) {
                        miRefreshInvokeCount++;
                        if (origRefresh) origRefresh(apply);
                    };

                    ctrlRanker.deferNext = YES;
                    tapUIButton(exp, @"exp_syl_mi");
                    uint64_t miTicket = ctrlRanker.lastCapturedTicket;
                    assert(miTicket > 0);
                    NSString *miSyncTop = [t9Sess.items.firstObject.text copy];
                    assert(t9Sess.items.firstObject.consumed == 5);
                    for (Candidate *c in t9Sess.items) {
                        assert(c.consumed <= 5);
                    }
                    [ctrlRanker deliverDeferredLateRanking];
                    t9Sess.refreshCandidates = origRefresh;

                    assert(!ctrlRanker.lastWasCancelled && !ctrlRanker.lastWasExpired);
                    assert(ctrlRanker.lastTopCandidateChanged && ctrlRanker.lastPublishCallCount == 1);
                    assert(miRefreshInvokeCount == 1);
                    NSString *miLateTop = [t9Sess.items.firstObject.text copy];
                    assert(![miLateTop isEqualToString:miSyncTop]);
                    assert(t9Sess.items.firstObject.consumed == 5);
                    assert([proxy.markedSubstring isEqualToString:t9Sess.preedit]);
                    assert([[(UIButton *)findByID(bar, @"cand_0") titleForState:UIControlStateNormal] isEqualToString:miLateTop]);
                    assert([[(UIButton *)findByID(exp, @"exp_cand_0") titleForState:UIControlStateNormal] isEqualToString:miLateTop]);
                    for (Candidate *c in t9Sess.items) {
                        assert(c.consumed <= 5);
                    }

                    NSUInteger setBeforePick = proxy.setMarkedCallCount;
                    NSUInteger unmarkBeforePick = proxy.unmarkCallCount;
                    __block NSUInteger insertCallsOnPick = 0;
                    proxy.onInsertText = ^{ insertCallsOnPick++; };
                    tapUIButton(exp, @"exp_cand_0");
                    proxy.onInsertText = nil;
                    assert(t9Sess.raw.length == 0 && proxy.markedRange.location == NSNotFound);
                    assert(proxy.setMarkedCallCount == setBeforePick + 1 &&
                           proxy.unmarkCallCount == unmarkBeforePick + 1 &&
                           insertCallsOnPick == 0);
                    assert([proxy.storage isEqualToString:[@"我喜欢吃" stringByAppendingString:miLateTop]]);
                }

                // Verify direct ranker call with shared Candidate array never mutates original Candidate.consumed (stays 6)!
                {
                    ControlledTestRankState *directState = (ControlledTestRankState *)[ctrlRanker newCompositionState];
                    __block NSArray<Candidate *> *lateRankedOut = nil;
                    directState.lateRanking = ^(NSArray<Candidate *> *ranked, BOOL strong) {
                        (void)strong;
                        lateRankedOut = ranked;
                    };
                    ctrlRanker.deferNext = YES;
                    NSArray<Candidate *> *syncOut = [ctrlRanker rank:origMiItems input:@"mi'426" context:@"我喜欢吃" state:directState];
                    assert(syncOut.firstObject.consumed == 6);
                    [ctrlRanker deliverDeferredLateRanking];
                    assert(!ctrlRanker.lastWasCancelled && !ctrlRanker.lastWasExpired && ctrlRanker.lastPublishCallCount == 1);
                    assert(lateRankedOut.count >= 2 && lateRankedOut.firstObject.consumed == 6 && origMiItems.firstObject.consumed == 6);
                }

                // (c) Finger pressing and holding candidate (`TouchDown`) across lateRanking, then releasing (`TouchUpInside`):
                {
                    [t9Sess clear];
                    [proxy reset];
                    [proxy insertText:@"我喜欢吃"];
                    [t9Sess recordOutput:@"我喜欢吃" endingAt:4 client:nil];
                    for (NSUInteger i = 0; i < 5; ++i) {
                        NSString *d = [@"64426" substringWithRange:NSMakeRange(i, 1)];
                        tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                    }
                    void (^origRefreshH)(dispatch_block_t) = [t9Sess.refreshCandidates copy];
                    __block NSUInteger heldRefreshCount = 0;
                    t9Sess.refreshCandidates = ^(dispatch_block_t apply) {
                        heldRefreshCount++;
                        if (origRefreshH) origRefreshH(apply);
                    };
                    ctrlRanker.deferNext = YES;
                    assert([t9Sess selectT9Syllable:@"mi"]);
                    [vc refreshCandidateUI];
                    UIButton *heldCand = (UIButton *)findByID(bar, @"cand_0");
                    assert(heldCand != nil);
                    NSString *heldTitle = [heldCand titleForState:UIControlStateNormal];
                    assert(heldTitle.length == 2 && t9Sess.items.firstObject.consumed == 5);
                    fireControlEvent(heldCand, UIControlEventTouchDown);
                    assert(bar.hasActiveCandidateTouch);
                    [ctrlRanker deliverDeferredLateRanking]; // lateRanking arrives while finger is held down!
                    t9Sess.refreshCandidates = origRefreshH;
                    assert(!ctrlRanker.lastWasCancelled && !ctrlRanker.lastWasExpired && heldRefreshCount == 1);
                    fireControlEvent(heldCand, UIControlEventTouchUpInside);
                    assert(!bar.hasActiveCandidateTouch);
                    assert(t9Sess.raw.length == 0 && proxy.markedRange.location == NSNotFound);
                    assert([proxy.storage isEqualToString:[@"我喜欢吃" stringByAppendingString:heldTitle]]);
                }

                // Restore production SmartRanker instance and deterministic 500ms simulator deadline for remaining tests
                t9Sess.ranker = t9Ranker;
                method_setImplementation(origDeadline, (IMP)testSimulatorRankingDeadline);
            }

            // 9. Audit T9-2: T9 Learning, Pin ('置顶'), Re-type, and Forget ('删词') persistence with digit codes!
            {
                Session *t9Sess = [vc valueForKey:@"_session"];
                LearnedWords *store = t9Sess.learning;
                assert(store != nil);
                [store erase];
                [t9Sess clear];
                [proxy reset];
                typeT9(@"64426");
                assert(t9Sess.items.count >= 3);
                // Pick candidate #2 twice to verify frequency learning under T9 digit code "64426"
                NSString *targetLearnWord = nil;
                for (NSUInteger i = 1; i < MIN((NSUInteger)6, t9Sess.items.count); ++i) {
                    if (t9Sess.items[i].consumed == 5 && t9Sess.items[i].text.length == 2) {
                        targetLearnWord = t9Sess.items[i].text;
                        break;
                    }
                }
                assert(targetLearnWord.length == 2);
                [t9Sess clear];
                for (int rep = 0; rep < 2; ++rep) {
                    [proxy reset];
                    typeT9(@"64426");
                    NSUInteger idx = [[t9Sess.items valueForKey:@"text"] indexOfObject:targetLearnWord];
                    assert(idx != NSNotFound);
                    [vc candidateBar:bar didSelectCandidate:t9Sess.items[idx] atIndex:idx];
                    assert([proxy.storage isEqualToString:targetLearnWord] && !t9Sess.raw.length);
                }
                // Verify both in-memory store and a freshly opened disk SQLite store persisted "64426" -> targetLearnWord!
                NSArray<Candidate *> *persistedLearn = [store rank:@[] input:@"64426"];
                assert(persistedLearn.count >= 1 && [persistedLearn.firstObject.text isEqualToString:targetLearnWord]);
                NSArray<Candidate *> *diskLearn = [[QPSharedConfig openLearnedStore] rank:@[] input:@"64426"];
                assert(diskLearn.count >= 1 && [diskLearn.firstObject.text isEqualToString:targetLearnWord]);

                // Now filter 'mi' on '64426', pick a 'mi' 2-char word (e.g. '米糕' or '米饭') and Pin ('置顶') it via long-press menu!
                [t9Sess clear];
                [proxy reset];
                typeT9(@"64426");
                // Even with targetLearnWord learned on "64426", filtering 'mi' must still show 'mi' candidates first!
                assert([t9Sess selectT9Syllable:@"mi"]);
                [vc refreshCandidateUI];
                assert([t9Sess.items.firstObject.text hasPrefix:@"米"]);
                NSUInteger pinIdx = 0;
                for (NSUInteger i = 0; i < MIN((NSUInteger)5, t9Sess.items.count); ++i) {
                    if (t9Sess.items[i].consumed == 5 && [t9Sess.items[i].text hasPrefix:@"米"] && i > 0) {
                        pinIdx = i;
                        break;
                    }
                }
                Candidate *toPin = t9Sess.items[pinIdx];
                NSString *pinnedWord = [toPin.text copy];
                UIButton *candBtn0 = (UIButton *)findByID(bar, @"cand_0");
                [vc candidateBar:bar didLongPressCandidate:toPin atIndex:pinIdx sourceView:candBtn0];
                UIView *menuOverlay = findByID(container, @"cand_menu_overlay");
                assert(menuOverlay != nil);
                tapUIButton(menuOverlay, @"cand_action_pin");
                assert([t9Sess.items.firstObject.text isEqualToString:pinnedWord]);
                assert([proxy.markedSubstring hasPrefix:@"mi"]);

                // Clear and re-type '64426' WITHOUT filter: pinnedWord must be #0 with readable 'mi ...' preedit!
                [t9Sess clear];
                [vc refreshCandidateUI];
                [proxy reset];
                typeT9(@"64426");
                assert([t9Sess.items.firstObject.text isEqualToString:pinnedWord]);
                assert([proxy.markedSubstring hasPrefix:@"mi"]);
                NSArray<Candidate *> *afterPinDisk = [[QPSharedConfig openLearnedStore] rank:@[] input:@"64426"];
                assert(afterPinDisk.count >= 1 && [afterPinDisk.firstObject.text isEqualToString:pinnedWord]);

                // Now Forget ('删词') both pinnedWord and targetLearnWord via long-press menu and verify SQLite removal!
                [vc candidateBar:bar didLongPressCandidate:t9Sess.items.firstObject atIndex:0 sourceView:(UIButton *)findByID(bar, @"cand_0")];
                UIView *forgetOverlay1 = findByID(container, @"cand_menu_overlay");
                assert(forgetOverlay1 != nil);
                tapUIButton(forgetOverlay1, @"cand_action_forget");
                assert(![t9Sess.items.firstObject.text isEqualToString:pinnedWord]);

                NSUInteger learnIdxNow = [[t9Sess.items valueForKey:@"text"] indexOfObject:targetLearnWord];
                if (learnIdxNow != NSNotFound) {
                    [vc candidateBar:bar didLongPressCandidate:t9Sess.items[learnIdxNow] atIndex:learnIdxNow sourceView:(UIButton *)findByID(bar, @"cand_0")];
                    UIView *forgetOverlay2 = findByID(container, @"cand_menu_overlay");
                    assert(forgetOverlay2 != nil);
                    tapUIButton(forgetOverlay2, @"cand_action_forget");
                }
                assert(![store rank:@[] input:@"64426"].count);
                assert(![[QPSharedConfig openLearnedStore] rank:@[] input:@"64426"].count);
                assert([t9Sess.items.firstObject.text isEqualToString:@"你好"] && [proxy.markedSubstring isEqualToString:@"ni hao"]);
                [t9Sess clear];
                [proxy reset];
            }

            // 10. Audit T9-3: 62-, 63-, and 64-digit T9 inputs + first-syllable filter ('mi') + empty-candidate fallback tap, Space, Return & continued typing!
            {
                Session *t9Sess = [vc valueForKey:@"_session"];
                // Build 62- and 63-digit inputs starting with '64426' ("nihao" / "migao"...)
                NSMutableString *d62 = [NSMutableString stringWithString:@"64426"];
                while (d62.length < 62) [d62 appendString:@"64426"];
                NSString *digits62 = [d62 substringToIndex:62];
                NSString *digits63 = [[d62 stringByAppendingString:@"64426"] substringToIndex:63];

                for (NSString *longDigits in @[digits62, digits63]) {
                    // (a) Filter 'mi' at 62 and 63 digits (`lookupKey` length 63 and 64) + tap candidate
                    [proxy reset];
                    typeT9(longDigits);
                    assert(t9Sess.raw.length == longDigits.length);
                    assert([t9Sess.t9Syllables containsObject:@"mi"]);
                    assert([t9Sess selectT9Syllable:@"mi"]);
                    [vc refreshCandidateUI];
                    assert(t9Sess.items.count > 0 && [t9Sess.items.firstObject.text hasPrefix:@"米"]);
                    UIButton *firstBtn = (UIButton *)findByID(bar, @"cand_0");
                    NSString *firstText = [firstBtn titleForState:UIControlStateNormal];
                    assert([firstText hasPrefix:@"米"]);
                    tapUIButton(bar, @"cand_0");
                    assert([proxy.storage hasPrefix:firstText]);
                    [t9Sess clear];

                    // (b) Return at 62/63 digits filtered 'mi' commits space-stripped Pinyin (NEVER raw digits!)
                    [proxy reset];
                    typeT9(longDigits);
                    assert([t9Sess selectT9Syllable:@"mi"]);
                    tapGridKey(grid, @"key_return");
                    assert([proxy.storage hasPrefix:@"mi"] &&
                           [proxy.storage rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet].location == NSNotFound);

                    // (c) No-candidate fallback at 62/63 digits: compare candidate tap, Space, Return, and 64th-key continued typing!
                    for (int mode = 0; mode < 4; ++mode) {
                        [proxy reset];
                        typeT9(longDigits);
                        [t9Sess setValue:@[] forKey:@"_items"];
                        [vc refreshCandidateUI];
                        UIButton *fbBtn = (UIButton *)findByID(bar, @"cand_0");
                        assert(fbBtn != nil);
                        NSString *shownLiteral = [fbBtn titleForState:UIControlStateNormal];
                        assert(shownLiteral.length == longDigits.length &&
                               [shownLiteral rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet].location == NSNotFound);
                        if (mode == 0) {
                            // Tapping fallback candidate must commit shownLiteral 1:1!
                            fireControlEvent(fbBtn, UIControlEventTouchDown);
                            fireControlEvent(fbBtn, UIControlEventTouchUpInside);
                            assert([proxy.storage isEqualToString:shownLiteral] && !t9Sess.raw.length);
                        } else if (mode == 1) {
                            // Space commits shownLiteral 1:1
                            tapGridKey(grid, @"key_space");
                            assert([proxy.storage isEqualToString:shownLiteral] && !t9Sess.raw.length);
                        } else if (mode == 2) {
                            // Return commits shownLiteral 1:1
                            tapGridKey(grid, @"key_return");
                            assert([proxy.storage isEqualToString:shownLiteral] && !t9Sess.raw.length);
                        } else if (longDigits.length == 63) {
                            // Typing a 64th digit flushes shownLiteral (letters, NEVER digits!) and keeps 64th digit composing!
                            tapGridKey(grid, @"key_t9_6");
                            assert(proxy.markedRange.location == shownLiteral.length);
                            assert([[proxy.storage substringToIndex:proxy.markedRange.location] isEqualToString:shownLiteral]);
                            assert([t9Sess.raw isEqualToString:@"6"] && [proxy.markedSubstring isEqualToString:@"ni"]);
                            tapGridKey(grid, @"key_space");
                            assert([proxy.storage isEqualToString:[shownLiteral stringByAppendingString:@"你"]] &&
                                   proxy.markedRange.location == NSNotFound);
                        } else {
                            [t9Sess clear];
                        }
                    }
                }
                // Also verify normal 63-digit -> 64th-digit continued typing when Chinese candidates ARE present:
                // commits leading Chinese candidate (never raw digits!) and continues composing remainder!
                [proxy reset];
                typeT9(digits63);
                assert([t9Sess selectT9Syllable:@"mi"]);
                [vc refreshCandidateUI];
                NSString *leadingChinese = t9Sess.items.firstObject.text;
                assert([leadingChinese hasPrefix:@"米"]);
                tapGridKey(grid, @"key_t9_6"); // 64th digit!
                assert(proxy.markedRange.location == leadingChinese.length);
                assert([[proxy.storage substringToIndex:proxy.markedRange.location] isEqualToString:leadingChinese]);
                assert([proxy.storage rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet].location == NSNotFound);
                assert(t9Sess.raw.length > 0);
                [t9Sess clear];
                [proxy reset];
            }

            // 11. Audit T9-4 (I3 Filter Rollback): '64426' -> failNextSetMarked when selecting 'mi' (and when switching 'mi' -> 'ni'):
            // preedit, selected syllable highlight, and top candidate must all stay 1:1 synchronized with last delivered state, then Space commits it!
            {
                Session *t9Sess = [vc valueForKey:@"_session"];
                [proxy reset];
                typeT9(@"64426");
                assert([proxy.markedSubstring isEqualToString:@"ni hao"]);
                assert([t9Sess.preedit isEqualToString:@"ni hao"] && t9Sess.t9FilterSyllable == nil);
                assert([t9Sess.items.firstObject.text isEqualToString:@"你好"]);

                tapUIButton(bar, @"cand_expand");
                assert(!exp.hidden);
                proxy.failNextSetMarked = YES;
                tapUIButton(exp, @"exp_syl_mi"); // setMarkedText: throws before mutation!
                // Host preedit, Session.preedit, selected syllable, and top candidate must ALL remain at 'ni hao' / nil / '你好'!
                assert([proxy.markedSubstring isEqualToString:@"ni hao"]);
                assert([t9Sess.preedit isEqualToString:@"ni hao"]);
                assert(t9Sess.t9FilterSyllable == nil);
                assert([exp valueForKey:@"_selectedSyllable"] == nil);
                assert([[(UIButton *)findByID(bar, @"cand_0") titleForState:UIControlStateNormal] isEqualToString:@"你好"]);
                assert([[(UIButton *)findByID(exp, @"exp_cand_0") titleForState:UIControlStateNormal] isEqualToString:@"你好"]);
                tapUIButton(bar, @"cand_expand"); // close expanded
                tapGridKey(grid, @"key_space");
                assert([proxy.storage isEqualToString:@"你好"] && proxy.markedRange.location == NSNotFound);

                // Second case: 'mi' succeeds first, then switching to 'ni' fails -> must stay on 'mi' / '米...'!
                [proxy reset];
                typeT9(@"64426");
                tapUIButton(bar, @"cand_expand");
                tapUIButton(exp, @"exp_syl_mi");
                pumpRunLoop(0.03);
                NSString *miMarked = [proxy.markedSubstring copy];
                NSString *miTopWord = [t9Sess.items.firstObject.text copy];
                assert([miMarked hasPrefix:@"mi"] && [miTopWord hasPrefix:@"米"]);
                proxy.failNextSetMarked = YES;
                tapUIButton(exp, @"exp_syl_ni"); // throws!
                assert([proxy.markedSubstring isEqualToString:miMarked]);
                assert([t9Sess.preedit isEqualToString:miMarked]);
                assert([t9Sess.t9FilterSyllable isEqualToString:@"mi"]);
                assert([[exp valueForKey:@"_selectedSyllable"] isEqualToString:@"mi"]);
                assert([[(UIButton *)findByID(bar, @"cand_0") titleForState:UIControlStateNormal] isEqualToString:miTopWord]);
                tapUIButton(bar, @"cand_expand");
                tapGridKey(grid, @"key_space");
                assert([proxy.storage isEqualToString:miTopWord] && proxy.markedRange.location == NSNotFound);
            }

            // Switch back to 26-key via top-bar 'cand_layout' button
            fireControlEvent(layoutBtn, UIControlEventTouchUpInside);
            pumpRunLoop(0.02);
            assert(QPSharedConfig.keyboardLayoutMode == QPKeyboardLayout26Key);
            assert(grid.t9Layout == NO && bar.t9Layout == NO);
            QPSharedConfig.themeIdentifier = @"default";
            pumpRunLoop(1.35);
            printf("19. iOS 9-Key (T9) layout switcher icon, lattice+8M decoding, syllable filter & 6 T9 themes verified OK\n");
        }

        // TEST 20: iPad Full-Width (Portrait 834pt & Landscape 1366pt), Floating Keyboard (320pt),
        // Centered 640pt Host App Column, Uncropped Theme Picker, Centered T9 Keypad, and External Hardware Keyboard!
        {
            @autoreleasepool {
                // 1. iPad Host App (HomeViewController) centered 640pt column on 13" iPad Landscape (1366x1024) & Portrait (834x1194)
                HomeViewController *ipadHome = [HomeViewController new];
                ipadHome.view.frame = CGRectMake(0, 0, 1366.0, 1024.0);
                [ipadHome.view setNeedsLayout];
                [ipadHome.view layoutIfNeeded];
                UIView *homeCol = [ipadHome valueForKey:@"_container"];
                assert(homeCol != nil);
                assert(fabs(CGRectGetWidth(homeCol.frame) - 640.0) <= 1.0);
                assert(fabs(CGRectGetMidX(homeCol.frame) - 683.0) <= 1.0);
                {
                    UIGraphicsImageRendererFormat *hfmt = [UIGraphicsImageRendererFormat defaultFormat];
                    hfmt.scale = 2.0;
                    hfmt.opaque = YES;
                    UIGraphicsImageRenderer *hr = [[UIGraphicsImageRenderer alloc] initWithSize:ipadHome.view.bounds.size format:hfmt];
                    UIImage *himg = [hr imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
                        [ipadHome.view.layer renderInContext:rctx.CGContext];
                    }];
                    assert([UIImagePNGRepresentation(himg) writeToFile:[outDir stringByAppendingPathComponent:@"ios-ipad-home.png"] atomically:YES]);
                }
                ipadHome.view.frame = CGRectMake(0, 0, 834.0, 1194.0);
                [ipadHome.view setNeedsLayout];
                [ipadHome.view layoutIfNeeded];
                assert(fabs(CGRectGetWidth(homeCol.frame) - 640.0) <= 1.0);
                assert(fabs(CGRectGetMidX(homeCol.frame) - 417.0) <= 1.0);

                // 2. iPad Full-Width 26-Key Portrait (834x312) & Landscape (1366x356)
                CGRect savedHostFrame = hostWindow.frame;
                CGRect savedVcFrame = vc.view.frame;

                hostWindow.frame = CGRectMake(0, 0, 834.0, 312.0);
                vc.view.frame = CGRectMake(0, 0, 834.0, 312.0);
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                assert(fabs(CGRectGetHeight(container.bounds) - 312.0) <= 1.0);
                assert(fabs(CGRectGetHeight(bar.frame) - 54.0) <= 1.0);

                hostWindow.frame = CGRectMake(0, 0, 1366.0, 356.0);
                vc.view.frame = CGRectMake(0, 0, 1366.0, 356.0);
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                assert(fabs(CGRectGetHeight(container.bounds) - 356.0) <= 1.0);
                assert(fabs(CGRectGetHeight(bar.frame) - 56.0) <= 1.0);
                CGRect qRect = keyFrameInGrid(grid, @"key_q");
                CGRect retRect = keyFrameInGrid(grid, @"key_return");
                assert(qRect.size.height >= 58.0 && retRect.size.width <= 195.0);

                [proxy reset];
                typeWord(@"nihaoshijie");
                tapUIButton(bar, @"cand_expand");
                assert(!exp.hidden);
                UIView *expSidebar = [exp valueForKey:@"_sidebar"];
                assert(expSidebar && CGRectGetWidth(expSidebar.frame) <= 98.0);
                tapUIButton(bar, @"cand_expand");
                assert(exp.hidden);
                {
                    UIGraphicsImageRendererFormat *kfmt = [UIGraphicsImageRendererFormat defaultFormat];
                    kfmt.scale = 2.0;
                    kfmt.opaque = YES;
                    UIGraphicsImageRenderer *kr = [[UIGraphicsImageRenderer alloc] initWithSize:container.bounds.size format:kfmt];
                    UIImage *kimg = [kr imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
                        [container.layer renderInContext:rctx.CGContext];
                    }];
                    assert([UIImagePNGRepresentation(kimg) writeToFile:[outDir stringByAppendingPathComponent:@"ios-ipad-26-landscape.png"] atomically:YES]);
                }
                tapGridKey(grid, @"key_space");
                assert([proxy.storage isEqualToString:@"你好世界"]);

                // 3. iPad In-Keyboard Theme Picker centered & aspect-preserved (zero vertical thumbnail cropping!)
                tapUIButton(bar, @"cand_theme");
                UIView *ipadPicker = findByID(container, @"kbd_theme_picker");
                assert(ipadPicker && !ipadPicker.hidden);
                UIView *firstThemeCell = findByID(ipadPicker, @"in_kbd_theme_default");
                assert(firstThemeCell != nil);
                CGFloat cellAspect = CGRectGetWidth(firstThemeCell.frame) / MAX(1.0, CGRectGetHeight(firstThemeCell.frame));
                assert(cellAspect < 1.65 && CGRectGetMinX(firstThemeCell.frame) > 250.0);
                {
                    UIGraphicsImageRendererFormat *pfmt = [UIGraphicsImageRendererFormat defaultFormat];
                    pfmt.scale = 2.0;
                    pfmt.opaque = YES;
                    UIGraphicsImageRenderer *pr = [[UIGraphicsImageRenderer alloc] initWithSize:container.bounds.size format:pfmt];
                    UIImage *pimg = [pr imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
                        [container.layer renderInContext:rctx.CGContext];
                    }];
                    assert([UIImagePNGRepresentation(pimg) writeToFile:[outDir stringByAppendingPathComponent:@"ios-ipad-theme-picker.png"] atomically:YES]);
                }
                tapUIButton(bar, @"cand_theme");
                assert(findByID(container, @"kbd_theme_picker") == nil);

                // 4. iPad Full-Width 9-Key (T9) Landscape: centered 540pt ergonomic keypad + blank gutter rejection
                tapUIButton(bar, @"cand_layout");
                pumpRunLoop(0.02);
                assert(grid.t9Layout == YES);
                CGRect t9Key2 = keyFrameInGrid(grid, @"key_t9_2");
                assert(t9Key2.size.width <= 145.0 && (t9Key2.size.width / MAX(1.0, t9Key2.size.height)) < 2.2);
                assert(CGRectGetMinX(t9Key2) > 400.0);
                assert([grid keyIndexAtPoint:CGPointMake(40.0, CGRectGetMidY(t9Key2))] == NSNotFound);
                assert([grid keyIndexAtPoint:CGPointMake(1320.0, CGRectGetMidY(t9Key2))] == NSNotFound);

                [proxy reset];
                for (NSUInteger i = 0; i < 11; ++i) {
                    NSString *d = [@"64426744543" substringWithRange:NSMakeRange(i, 1)];
                    tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                }
                pumpRunLoop(0.05);
                {
                    UIGraphicsImageRendererFormat *tfmt = [UIGraphicsImageRendererFormat defaultFormat];
                    tfmt.scale = 2.0;
                    tfmt.opaque = YES;
                    UIGraphicsImageRenderer *tr = [[UIGraphicsImageRenderer alloc] initWithSize:container.bounds.size format:tfmt];
                    UIImage *timg = [tr imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
                        [container.layer renderInContext:rctx.CGContext];
                    }];
                    assert([UIImagePNGRepresentation(timg) writeToFile:[outDir stringByAppendingPathComponent:@"ios-ipad-t9-landscape.png"] atomically:YES]);
                }
                tapGridKey(grid, @"key_space");
                assert([proxy.storage isEqualToString:@"你好世界"]);

                // 5. iPad External Hardware Keyboard: composes 26-key Pinyin even while software layout is 9-Key,
                // supports Space commit, Digit 1..9 pick, Escape clear, Return raw commit, Chinese punctuation, and restores T9!
                [proxy reset];
                NSString *hwSeq = @"nihaoshijie";
                for (NSUInteger i = 0; i < hwSeq.length; ++i) {
                    NSString *ch = [hwSeq substringWithRange:NSMakeRange(i, 1)];
                    BOOL handled = [vc handleHardwareKeyInput:ch modifierFlags:0 keyCode:(UIKeyboardHIDUsage)0];
                    assert(handled);
                }
                pumpRunLoop(0.05);
                assert([proxy.markedSubstring isEqualToString:@"ni hao shi jie"]);
                assert([vc handleHardwareKeyInput:@" " modifierFlags:0 keyCode:UIKeyboardHIDUsageKeyboardSpacebar]);
                assert([proxy.storage isEqualToString:@"你好世界"] && proxy.markedRange.location == NSNotFound);
                // Software T9 immediately works right after hardware commit!
                Session *hwSess = [vc valueForKey:@"_session"];
                assert(hwSess.t9Mode == YES);
                for (NSUInteger i = 0; i < 5; ++i) {
                    NSString *d = [@"64426" substringWithRange:NSMakeRange(i, 1)];
                    tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                }
                pumpRunLoop(0.05);
                tapGridKey(grid, @"key_space");
                assert([proxy.storage isEqualToString:@"你好世界你好"]);

                // Digit '2' selects 2nd candidate; Escape clears composition; Return commits raw ASCII; ',' -> '，'
                [proxy reset];
                for (NSUInteger i = 0; i < 3; ++i) {
                    [vc handleHardwareKeyInput:[@"shi" substringWithRange:NSMakeRange(i, 1)]
                                 modifierFlags:0
                                       keyCode:(UIKeyboardHIDUsage)0];
                }
                NSString *secondCand = [(UIButton *)findByID(bar, @"cand_1") titleForState:UIControlStateNormal];
                assert(secondCand.length > 0);
                assert([vc handleHardwareKeyInput:@"2" modifierFlags:0 keyCode:UIKeyboardHIDUsageKeyboard2]);
                assert([proxy.storage isEqualToString:secondCand]);

                [vc handleHardwareKeyInput:@"n" modifierFlags:0 keyCode:UIKeyboardHIDUsageKeyboardN];
                [vc handleHardwareKeyInput:@"i" modifierFlags:0 keyCode:UIKeyboardHIDUsageKeyboardI];
                assert(proxy.markedRange.location != NSNotFound);
                assert([vc handleHardwareKeyInput:@"" modifierFlags:0 keyCode:UIKeyboardHIDUsageKeyboardEscape]);
                assert(proxy.markedRange.location == NSNotFound && [proxy.storage isEqualToString:secondCand]);

                [vc handleHardwareKeyInput:@"o" modifierFlags:0 keyCode:UIKeyboardHIDUsageKeyboardO];
                [vc handleHardwareKeyInput:@"k" modifierFlags:0 keyCode:UIKeyboardHIDUsageKeyboardK];
                assert([vc handleHardwareKeyInput:@"\r" modifierFlags:0 keyCode:UIKeyboardHIDUsageKeyboardReturnOrEnter]);
                assert([vc handleHardwareKeyInput:@"," modifierFlags:0 keyCode:UIKeyboardHIDUsageKeyboardComma]);
                assert([proxy.storage isEqualToString:[secondCand stringByAppendingString:@"ok，"]]);

                // Switch back to 26-key & restore window bounds
                tapUIButton(bar, @"cand_layout");
                pumpRunLoop(0.02);
                assert(!grid.t9Layout);
                hostWindow.frame = savedHostFrame;
                vc.view.frame = savedVcFrame;
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                [proxy reset];
            }
            printf("20. iPad full-width 26-key/T9, centered 640pt host column, uncropped theme picker & hardware keyboard verified OK\n");
        }

        // TEST 21: iPhone Duo (iPhone19,4) Foldable Suite — Folded Cover (466x678 & 678x466),
        // Unfolded Inner Landscape (951x669) Split-Crease 5|5 26-Key + Dual Spacebars + UIViewReservedRegion Crease Clearance,
        // One-Hand Right/Left Docked T9 ('key_t9_dock'), Split Theme Picker, and Unfolded Inner Portrait (669x951)!
        {
            @autoreleasepool {
                CGRect savedHostFrame = hostWindow.frame;
                CGRect savedVcFrame = vc.view.frame;

                // 1. Folded Cover Portrait (466 x 678pt -> 256pt keyboard height, barH = 50pt)
                hostWindow.frame = CGRectMake(0, 0, 466.0, 678.0);
                vc.view.frame = CGRectMake(0, 678.0 - 256.0, 466.0, 256.0);
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                assert(fabs(CGRectGetHeight(container.bounds) - 256.0) <= 1.0);
                assert(fabs(CGRectGetHeight(bar.frame) - 50.0) <= 1.0);
                [proxy reset];
                typeWord(@"nihao");
                tapGridKey(grid, @"key_space");
                assert([proxy.storage isEqualToString:@"你好"]);

                // 2. Folded Cover Landscape (678 x 466pt -> 204pt compact keyboard height)
                hostWindow.frame = CGRectMake(0, 0, 678.0, 466.0);
                vc.view.frame = CGRectMake(0, 466.0 - 204.0, 678.0, 204.0);
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                assert(fabs(CGRectGetHeight(container.bounds) - 204.0) <= 1.0);

                // 3. Unfolded Inner Portrait (669 x 951pt -> 286pt mid-tablet keyboard height below horizontal crease)
                hostWindow.frame = CGRectMake(0, 0, 669.0, 951.0);
                vc.view.frame = CGRectMake(0, 951.0 - 286.0, 669.0, 286.0);
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                assert(fabs(CGRectGetHeight(container.bounds) - 286.0) <= 1.0);

                // 4. Unfolded Inner Landscape (951 x 669pt -> 266pt keyboard height, Split-Crease 5|5 26-Key + Dual Spacebars)
                hostWindow.frame = CGRectMake(0, 0, 951.0, 669.0);
                vc.view.frame = CGRectMake(0, 669.0 - 266.0, 951.0, 266.0);
                grid.simulatedFoldRegion = CGRectMake(457.5, 0.0, 36.0, 216.0);
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                assert(fabs(CGRectGetHeight(container.bounds) - 266.0) <= 1.0);
                assert(fabs(CGRectGetHeight(bar.frame) - 50.0) <= 1.0);

                // Verify T (left cluster end) and Y (right cluster start), G and H, V and B, and Left/Right Spacebars
                // NEVER overlap the central 36pt hinge fold region [457.5 .. 493.5]!
                CGRect tRect = keyFrameInGrid(grid, @"key_t");
                CGRect yRect = keyFrameInGrid(grid, @"key_y");
                CGRect gRect = keyFrameInGrid(grid, @"key_g");
                CGRect hRect = keyFrameInGrid(grid, @"key_h");
                CGRect vRect = keyFrameInGrid(grid, @"key_v");
                CGRect bRect = keyFrameInGrid(grid, @"key_b");
                CGRect spLeft = keyFrameInGrid(grid, @"key_space");
                CGRect spRight = keyFrameInGrid(grid, @"key_space_right");
                assert(CGRectGetMaxX(tRect) <= 457.5 && CGRectGetMinX(yRect) >= 493.5);
                assert(CGRectGetMaxX(gRect) <= 457.5 && CGRectGetMinX(hRect) >= 493.5);
                assert(CGRectGetMaxX(vRect) <= 457.5 && CGRectGetMinX(bRect) >= 493.5);
                assert(CGRectGetMaxX(spLeft) <= 457.5 && CGRectGetMinX(spRight) >= 493.5);
                // Touch directly on the central fold crease returns NSNotFound (zero accidental key triggers!)
                assert([grid keyIndexAtPoint:CGPointMake(475.5, CGRectGetMidY(tRect))] == NSNotFound);

                // Verify full sentence typing across Left & Right split clusters AND both Left & Right thumb Spacebars!
                [proxy reset];
                typeWord(@"nihao");
                tapGridKey(grid, @"key_space"); // left thumb spacebar
                typeWord(@"shijie");
                {
                    UIGraphicsImageRendererFormat *dfmt = [UIGraphicsImageRendererFormat defaultFormat];
                    dfmt.scale = 3.0;
                    dfmt.opaque = YES;
                    UIGraphicsImageRenderer *dr = [[UIGraphicsImageRenderer alloc] initWithSize:container.bounds.size format:dfmt];
                    UIImage *dimg = [dr imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
                        [container.layer renderInContext:rctx.CGContext];
                    }];
                    assert([UIImagePNGRepresentation(dimg) writeToFile:[outDir stringByAppendingPathComponent:@"ios-duo-split-26.png"] atomically:YES]);
                }
                tapGridKey(grid, @"key_space_right"); // right thumb spacebar!
                assert([proxy.storage isEqualToString:@"你好世界"]);

                // Verify Duo Theme Picker splits 2x2 Left | fold gutter | 2x2 Right without crossing center crease!
                tapUIButton(bar, @"cand_theme");
                UIView *duoPicker = findByID(container, @"kbd_theme_picker");
                assert(duoPicker && !duoPicker.hidden);
                UIView *col1Card = findByID(duoPicker, @"in_kbd_theme_Typewriter"); // col 1 (index 1)
                UIView *col2Card = findByID(duoPicker, @"in_kbd_theme_Mechanical"); // col 2 (index 2)
                assert(col1Card && col2Card);
                assert(CGRectGetMaxX(col1Card.frame) < 475.5 && CGRectGetMinX(col2Card.frame) > 475.5);
                tapUIButton(bar, @"cand_theme");

                // 5. Unfolded Inner Landscape T9 One-Hand Thumb Dock (Right dock -> flip to Left dock -> flip back)
                QPSharedConfig.t9DockLeft = NO;
                tapUIButton(bar, @"cand_layout");
                pumpRunLoop(0.02);
                assert(grid.t9Layout == YES);
                UIButton *dockBtn = (UIButton *)findByID(grid, @"key_t9_dock");
                assert(dockBtn && !dockBtn.hidden);
                // Right-hand dock: entire T9 pad sits cleanly to the right of the fold crease (x > 493.5)!
                CGRect rDockApos = keyFrameInGrid(grid, @"key_page_123");
                assert(CGRectGetMinX(rDockApos) >= 493.5);
                {
                    UIGraphicsImageRendererFormat *tfmt = [UIGraphicsImageRendererFormat defaultFormat];
                    tfmt.scale = 3.0;
                    tfmt.opaque = YES;
                    UIGraphicsImageRenderer *tr = [[UIGraphicsImageRenderer alloc] initWithSize:container.bounds.size format:tfmt];
                    UIImage *timg = [tr imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
                        [container.layer renderInContext:rctx.CGContext];
                    }];
                    assert([UIImagePNGRepresentation(timg) writeToFile:[outDir stringByAppendingPathComponent:@"ios-duo-docked-t9.png"] atomically:YES]);
                }

                // Flip to Left-hand dock via 1-tap 'key_t9_dock' button: entire T9 pad moves to left half (maxX <= 457.5)!
                fireControlEvent(dockBtn, UIControlEventTouchUpInside);
                pumpRunLoop(0.02);
                assert(QPSharedConfig.t9DockLeft == YES);
                CGRect lDockDel = keyFrameInGrid(grid, @"key_backspace");
                assert(CGRectGetMaxX(lDockDel) <= 457.5);
                [proxy reset];
                for (NSUInteger i = 0; i < 5; ++i) {
                    NSString *d = [@"64426" substringWithRange:NSMakeRange(i, 1)];
                    tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                }
                tapGridKey(grid, @"key_space");
                assert([proxy.storage isEqualToString:@"你好"]);

                // Restore defaults & geometry
                QPSharedConfig.t9DockLeft = NO;
                grid.simulatedFoldRegion = CGRectZero;
                tapUIButton(bar, @"cand_layout");
                pumpRunLoop(0.02);
                assert(!grid.t9Layout);
                hostWindow.frame = savedHostFrame;
                vc.view.frame = savedVcFrame;
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                [proxy reset];
            }
            printf("21. iPhone Duo folded cover (466x678), unfolded split-crease 26-key (951x669) & one-hand docked T9 verified OK\n");
        }

        [vc didReceiveMemoryWarning];
        [ranker shutdown];
#ifdef QINGPIN_TESTING
        [QPSharedConfig tearDownTestingContainer];
#endif
        printf("16. Compact callout IOSurface bounds, memory warning cooldown & preview renders PASSED!\n");
        return 0;
    }
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        @try {
            return runVerifyIOSMain(argc, argv);
        } @catch (NSException *e) {
            fprintf(stderr, "Uncaught NSException in verify_ios: %s: %s\n",
                    e.name.UTF8String ?: "(null)", e.reason.UTF8String ?: "(null)");
            fflush(stderr);
            _Exit(1);
        }
    }
}
