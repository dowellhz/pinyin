typedef NS_ENUM(NSUInteger, QueryLifecycleAction) {
    QueryActionNone = 0,
    QueryActionDeactivate,
    QueryActionDeactivateAndReactivate
};

@interface StubRankState : NSObject
@property(nonatomic) BOOL disableCorrections;
@property(nonatomic, readonly) BOOL strongContext;
@property(nonatomic, copy) void (^lateRanking)(NSArray<Candidate *> *, BOOL);
- (void)cancelPending;
@end
@implementation StubRankState
- (void)cancelPending {}
@end

@interface StubRanker : NSObject
@property(nonatomic) BOOL enabled;
@property(nonatomic, readonly) NSUInteger generation;
@property(atomic, readonly) BOOL supportsVariants;
- (id)newCompositionState;
- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items
                         input:(NSString *)input context:(NSString *)context state:(id)state;
@end
@implementation StubRanker
- (instancetype)init {
    if ((self = [super init])) { _enabled = YES; _generation = 1; }
    return self;
}
- (id)newCompositionState { return [StubRankState new]; }
- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items
                         input:(NSString *)input context:(NSString *)context state:(id)state {
    (void)input; (void)context; (void)state;
    return items;
}
@end

// Simulate the two IMKTextInput operations used by the real controller.
@interface Document : NSObject
@property(nonatomic, copy) NSString *marked;
@property(nonatomic, copy) NSString *text;
@property(nonatomic) NSUInteger insertCalls;
@property(nonatomic) NSUInteger setMarkedCalls;
@property(nonatomic) NSUInteger markedRangeCalls;
@property(nonatomic) NSUInteger selectedRangeCalls;
@property(nonatomic) NSUInteger caretQueryCalls;
@property(nonatomic) NSUInteger attributedSubstringCalls;
@property(nonatomic) NSUInteger turnMutations;
@property(nonatomic) BOOL reenterOnQuery;
@property(nonatomic) BOOL omitMarkedRange;
@property(nonatomic) NSUInteger omitMarkedRangeCount;
@property(nonatomic) BOOL throwNextMarkedRange;
@property(nonatomic) NSUInteger throwMarkedRangeCount;
@property(nonatomic) NSUInteger nilAttributedSubstringCount;
@property(nonatomic) NSUInteger truncatedSubstringCount;
@property(nonatomic) BOOL staleSubstring;
@property(nonatomic) NSUInteger staleSubstringCount;
@property(nonatomic) NSUInteger throwAttributedSubstringCount;
@property(nonatomic) QueryLifecycleAction queryAction;
@property(nonatomic) QueryLifecycleAction selectedRangeAction;
@property(nonatomic) BOOL failNextSetMarked;
@property(nonatomic) BOOL failAfterMark;
@property(nonatomic) BOOL noCaret;
@property(nonatomic) BOOL failNextInsert;
@property(nonatomic) BOOL failAfterMutatingInsert;
@property(nonatomic) NSRange overrideSelectedRange;
@property(nonatomic) BOOL useOverrideSelectedRange;
@property(nonatomic) BOOL omitLength;
@property(nonatomic) BOOL unavailableMarkedRange;
@property(nonatomic) NSUInteger throwHasMarkedTextCount;
@property(nonatomic, copy) NSString *clientIdentifier;
@property(nonatomic, strong) NSMutableArray<NSString *> *scriptedClientIdentifiers;
@property(nonatomic) BOOL throwClientIdentifier;
@property(nonatomic, copy) void (^onTargetIDQuery)(void);
@property(nonatomic, copy) void (^onHasMarkedTextQuery)(void);
@property(nonatomic, copy) void (^onMarkedRangeQuery)(void);
@property(nonatomic, copy) void (^onAttributedSubstringQuery)(void);
@property(nonatomic, copy) void (^onSetMarkedText)(void);
@property(nonatomic, copy) void (^onInsertText)(void);
@property(nonatomic, copy) void (^onSelectedRangeQuery)(void);
@property(nonatomic, copy) void (^onCaretQuery)(void);
@property(nonatomic, strong) id reactivateTarget;
@property(nonatomic, weak) Session *reentrantSession;
@end
@implementation Document
- (NSDictionary *)attributesForCharacterIndex:(NSUInteger)index lineHeightRectangle:(NSRect *)lineRect {
    (void)index;
    ++_caretQueryCalls;
    if (lineRect) *lineRect = _noCaret ? NSZeroRect : NSMakeRect(120, 240, 1, 18);
    if (_onCaretQuery) {
        void (^hook)(void) = _onCaretQuery;
        _onCaretQuery = nil;
        hook();
    }
    return @{};
}
- (void)applyLifecycleAction:(QueryLifecycleAction *)slot {
    if (!_reentrantSession || *slot == QueryActionNone) return;
    QueryLifecycleAction act = *slot;
    *slot = QueryActionNone;
    [_reentrantSession invalidateClientSession];
    if (act == QueryActionDeactivateAndReactivate) {
        [_reentrantSession activateForClient:(_reactivateTarget ?: self)];
    }
}
- (NSRange)selectedRange {
    ++_selectedRangeCalls;
    if (_reenterOnQuery && _reentrantSession) [_reentrantSession finishIn:(id<IMKTextInput>)self];
    if (_onSelectedRangeQuery) {
        void (^hook)(void) = _onSelectedRangeQuery;
        _onSelectedRangeQuery = nil;
        hook();
    }
    [self applyLifecycleAction:&_queryAction];
    [self applyLifecycleAction:&_selectedRangeAction];
    if (_useOverrideSelectedRange) return _overrideSelectedRange;
    return NSMakeRange(self.text.length + self.marked.length, 0);
}
- (NSInteger)length {
    if (_omitLength) return NSNotFound;
    return (NSInteger)(self.text.length + self.marked.length);
}
- (BOOL)hasMarkedText {
    if (_onHasMarkedTextQuery) {
        void (^hook)(void) = _onHasMarkedTextQuery;
        _onHasMarkedTextQuery = nil;
        hook();
    }
    if (_throwHasMarkedTextCount > 0) {
        --_throwHasMarkedTextCount;
        [NSException raise:@"SimulatedIPCError" format:@"hasMarkedText failed"];
    }
    return self.marked.length > 0;
}
- (NSString *)uniqueClientIdentifierString {
    if (_throwClientIdentifier) {
        [NSException raise:@"SimulatedIPCError" format:@"uniqueClientIdentifierString failed"];
    }
    if (_scriptedClientIdentifiers.count > 0) {
        NSString *next = _scriptedClientIdentifiers.firstObject;
        [_scriptedClientIdentifiers removeObjectAtIndex:0];
        _clientIdentifier = [next isKindOfClass:NSString.class] ? next : nil;
    }
    NSString *val = _clientIdentifier;
    if (_onTargetIDQuery) {
        void (^hook)(void) = _onTargetIDQuery;
        _onTargetIDQuery = nil;
        hook();
    }
    return val;
}
- (NSRange)markedRange {
    ++_markedRangeCalls;
    if (_reenterOnQuery && _reentrantSession) [_reentrantSession finishIn:(id<IMKTextInput>)self];
    if (_onMarkedRangeQuery) {
        void (^hook)(void) = _onMarkedRangeQuery;
        _onMarkedRangeQuery = nil;
        hook();
    }
    [self applyLifecycleAction:&_queryAction];
    if (_throwNextMarkedRange) {
        _throwNextMarkedRange = NO;
        [NSException raise:@"SimulatedIPCError" format:@"markedRange failed"];
    }
    if (_throwMarkedRangeCount > 0) {
        --_throwMarkedRangeCount;
        [NSException raise:@"SimulatedIPCError" format:@"markedRange count failure"];
    }
    if (_unavailableMarkedRange) {
        return NSMakeRange(NSNotFound, NSNotFound);
    }
    if (_omitMarkedRangeCount > 0) {
        --_omitMarkedRangeCount;
        return NSMakeRange(NSNotFound, 0);
    }
    if (_omitMarkedRange) return NSMakeRange(NSNotFound, 0);
    return self.marked.length ? NSMakeRange(self.text.length, self.marked.length) : NSMakeRange(NSNotFound, 0);
}
- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range {
    ++_attributedSubstringCalls;
    // Enforce privacy boundary: IME must ONLY ever inspect the active markedRange, never surrounding document text.
    assert(self.marked.length > 0 && NSEqualRanges(range, NSMakeRange(self.text.length, self.marked.length)));
    if (_onAttributedSubstringQuery) {
        void (^hook)(void) = _onAttributedSubstringQuery;
        _onAttributedSubstringQuery = nil;
        hook();
    }
    if (_throwAttributedSubstringCount > 0) {
        --_throwAttributedSubstringCount;
        [NSException raise:@"SimulatedIPCError" format:@"attributedSubstringFromRange failed"];
    }
    if (_nilAttributedSubstringCount > 0) {
        --_nilAttributedSubstringCount;
        return nil;
    }
    if (_truncatedSubstringCount > 0) {
        --_truncatedSubstringCount;
        return [[NSAttributedString alloc] initWithString:[self.marked substringToIndex:range.length - 1]];
    }
    if (_staleSubstring || _staleSubstringCount) {
        if (_staleSubstringCount) --_staleSubstringCount;
        return [[NSAttributedString alloc] initWithString:[@"" stringByPaddingToLength:range.length withString:@"x" startingAtIndex:0]];
    }
    return [[NSAttributedString alloc] initWithString:self.marked];
}
- (void)insertText:(id)rawText replacementRange:(NSRange)range {
    NSString *text = [rawText isKindOfClass:NSAttributedString.class] ? [(NSAttributedString *)rawText string] : rawText;
    assert(range.location == NSNotFound && text.length > 0);
    if (_failNextInsert) {
        _failNextInsert = NO;
        [NSException raise:@"SimulatedIPCError" format:@"insertText rejected before mutation"];
    }
    ++_insertCalls;
    ++_turnMutations;
    assert(_turnMutations == 1);
    self.marked = @"";
    self.text = [(self.text ?: @"") stringByAppendingString:text];
    if (_onInsertText) {
        void (^hook)(void) = _onInsertText;
        _onInsertText = nil;
        hook();
    }
    if (_failAfterMutatingInsert) {
        _failAfterMutatingInsert = NO;
        [NSException raise:@"SimulatedIPCError" format:@"insertText threw after applying text"];
    }
    if (_reentrantSession) [_reentrantSession finishIn:(id<IMKTextInput>)self];
}
- (void)setMarkedText:(id)rawText selectionRange:(NSRange)selection replacementRange:(NSRange)range {
    BOOL isAttr = [rawText isKindOfClass:NSAttributedString.class];
    NSString *text = isAttr ? [(NSAttributedString *)rawText string] : rawText;
    assert(range.location == NSNotFound);
    assert(selection.location + selection.length <= text.length);
    if (text.length > 0) {
        assert(isAttr);
        NSAttributedString *attr = (NSAttributedString *)rawText;
        for (NSUInteger i = 0; i < attr.length; ++i) {
            NSNumber *u = [attr attribute:NSUnderlineStyleAttributeName atIndex:i effectiveRange:NULL];
            NSNumber *clause = [attr attribute:@"NSMarkedClauseSegment" atIndex:i effectiveRange:NULL];
            assert(u.integerValue == NSUnderlineStyleSingle || u.integerValue == NSUnderlineStyleThick);
            assert(clause != nil);
        }
    }
    if (_failNextSetMarked) {
        _failNextSetMarked = NO;
        [NSException raise:@"SimulatedIPCError" format:@"setMarkedText failed"];
    }
    ++_setMarkedCalls;
    ++_turnMutations;
    assert(_turnMutations == 1 || (!text.length && simulatedSecureInput && _turnMutations == 2));
    self.marked = text;
    if (_failAfterMark) {
        _failAfterMark = NO;
        [NSException raise:@"SimulatedIPCError" format:@"lost reply after marking"];
    }
    if (_onSetMarkedText) {
        void (^hook)(void) = _onSetMarkedText;
        _onSetMarkedText = nil;
        hook();
    }
    if (_reentrantSession) [_reentrantSession finishIn:(id<IMKTextInput>)self];
}
@end

// Proxy that forwards IMKTextInput methods EXCEPT attributedSubstringFromRange: to simulate hosts lacking text readback.
@interface NoSubstringClientProxy : NSObject
@property(nonatomic, strong) Document *target;
@end
@implementation NoSubstringClientProxy
- (BOOL)respondsToSelector:(SEL)aSelector {
    if (aSelector == @selector(attributedSubstringFromRange:)) return NO;
    return [super respondsToSelector:aSelector] || [_target respondsToSelector:aSelector];
}
- (id)forwardingTargetForSelector:(SEL)aSelector {
    if (aSelector == @selector(attributedSubstringFromRange:)) return nil;
    return _target;
}
@end

// Proxy modeling Apple's IMKServer XPC client interposer (`IMKTextInput` only, without `NSTextInputClient -hasMarkedText`).
@interface NoHasMarkedTextClientProxy : NSObject
@property(nonatomic, strong) Document *target;
@end
@implementation NoHasMarkedTextClientProxy
- (BOOL)respondsToSelector:(SEL)aSelector {
    if (aSelector == @selector(hasMarkedText)) return NO;
    return [super respondsToSelector:aSelector] || [_target respondsToSelector:aSelector];
}
- (id)forwardingTargetForSelector:(SEL)aSelector {
    if (aSelector == @selector(hasMarkedText)) return nil;
    return _target;
}
@end

// Faithfully models real macOS `_IPMDServerClientWrapperModern` -> `IMKInputSession_Modern`:
//   1. Does NOT expose `-hasMarkedText` (absent from `@protocol IMKTextInput`).
//   2. `-uniqueClientIdentifierString` executes `NSProcessInfo.processInfo.globallyUniqueString`,
//      returning a brand-new random string on every single call.
@interface RealIMKNonceClientProxy : NSObject
@property(nonatomic, strong) Document *target;
@property(nonatomic) NSUInteger identifierCalls;
@end

@implementation RealIMKNonceClientProxy
- (NSString *)uniqueClientIdentifierString {
    ++_identifierCalls;
    return NSProcessInfo.processInfo.globallyUniqueString;
}
- (BOOL)respondsToSelector:(SEL)aSelector {
    if (aSelector == @selector(hasMarkedText)) return NO;
    if (aSelector == @selector(uniqueClientIdentifierString)) return YES;
    return [super respondsToSelector:aSelector] || [_target respondsToSelector:aSelector];
}
- (id)forwardingTargetForSelector:(SEL)aSelector {
    if (aSelector == @selector(hasMarkedText) || aSelector == @selector(uniqueClientIdentifierString)) return nil;
    return _target;
}
@end

// Models Apple's real `_IPMDServerClientWrapperModern` class prefix (`0` XPC calls to `-uniqueClientIdentifierString`).
@interface _IPMDServerClientWrapperTestMock : RealIMKNonceClientProxy
@end
@implementation _IPMDServerClientWrapperTestMock
@end
