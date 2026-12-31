#import "Controller.h"
#import "Layout.h"
#import <Carbon/Carbon.h>

// Exit cleanly with code 1 on assertion failure instead of raising SIGABRT,
// avoiding macOS Problem Reporter modal crash dialogs during local test runs.
#undef assert
#define assert(cond) do { \
    if (!(cond)) { \
        fprintf(stderr, "Assertion failed: (%s), function %s, file %s, line %d.\n", \
                #cond, __func__, __FILE__, __LINE__); \
        fflush(stderr); \
        _Exit(1); \
    } \
} while (0)

static BOOL simulatedSecureInput = NO;
static BOOL readSimulatedSecureInput(void) { return simulatedSecureInput; }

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
    if (_staleSubstring)
        return [[NSAttributedString alloc] initWithString:[@"" stringByPaddingToLength:range.length withString:@"x" startingAtIndex:0]];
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

static void deliver(Session *session, Document *doc) {
    doc.turnMutations = 0;
    assert([session deliverTo:(id<IMKTextInput>)doc]);
    assert(doc.turnMutations <= 1u);
}

static void type(Session *session, Document *doc, NSString *keys) {
    for (NSUInteger i=0; i < keys.length; ++i) {
        NSString *text = [keys substringWithRange:NSMakeRange(i,1)];
        if ([session key:0 characters:text flags:0])
            deliver(session, doc);
        else
            doc.text = [doc.text stringByAppendingString:text];
    }
}

static void checkComposition(Engine *engine) {
    Document *doc = [Document new];
    doc.text = @"原文";
    id<IMKTextInput> client = (id<IMKTextInput>)doc;
    Session *s = [[Session alloc] initWithEngine:engine];
    type(s, doc, @"nhsj");
    assert([doc.text isEqual:@"原文"] && [doc.marked isEqual:@"nhsj"]);
    type(s, doc, @" ");
    assert([doc.text isEqual:@"原文你好世界"] && !doc.marked.length);
    type(s, doc, @"ni'hao");
    NSInteger index = 0;
    for (Candidate *item in s.items) {
        if ([item.text isEqual:@"你"]) break;
        index++;
    }
    assert([s choose:index]);
    deliver(s, doc);
    assert([doc.text isEqual:@"原文你好世界"] && [doc.marked isEqual:@"你hao"]);
    type(s, doc, @"!");
    assert([doc.text isEqual:@"原文你好世界你好！"] && !doc.marked.length);
    type(s, doc, @"12.5 14:00");
    assert([doc.text hasSuffix:@"12.5 14:00"]);
    type(s, doc, @"a");
    assert([s key:kVK_Delete characters:@"" flags:0]);
    deliver(s, doc);
    assert(!doc.marked.length && [doc.text hasSuffix:@"14:00"]);
    type(s, doc, @"shijie");
    NSUInteger navMarkedCalls = doc.setMarkedCalls;
    assert([s key:kVK_RightArrow characters:@"" flags:0]);
    deliver(s, doc);
    assert([s key:kVK_DownArrow characters:@"" flags:0]);
    deliver(s, doc);
    assert([s turnPage:1]);
    deliver(s, doc);
    assert([s key:kVK_Escape characters:@"" flags:0]);
    deliver(s, doc);
    assert(doc.setMarkedCalls == navMarkedCalls);
    assert([s key:kVK_Escape characters:@"" flags:0]);
    deliver(s, doc);
    assert(!doc.marked.length && [doc.text hasSuffix:@"14:00"]);
    type(s, doc, @"hello");
    doc.turnMutations = 0;
    [s finishIn:client];
    doc.turnMutations = 0;
    [s finishIn:client];
    assert([doc.text hasSuffix:@"14:00hello"] && !doc.marked.length);
    type(s, doc, @"shi");
    [s turnPage:1];
    NSString *secondPage = s.items[PageSize].text;
    type(s, doc, @"1");
    assert([doc.text hasSuffix:secondPage]);
    type(s, doc, [@"" stringByPaddingToLength:MaxInput withString:@"a" startingAtIndex:0]);
    NSString *before = doc.text;
    type(s, doc, @"b");
    assert([doc.text isEqual:before] && doc.marked.length > 1 && [doc.marked hasSuffix:@"b"]);
    assert([s key:kVK_Escape characters:@"" flags:0]);
    deliver(s, doc);
    assert(doc.text.length > before.length && !doc.marked.length && !s.clientMarked);
    // Re-entrant finishIn: from a synchronous IMK client callback (including range queries) must never double-commit.
    doc.reentrantSession = s;
    NSString *reentrantBefore = doc.text;
    type(s, doc, @"nihao ");
    assert([doc.text isEqual:[reentrantBefore stringByAppendingString:@"你好"]] && !doc.marked.length);
    doc.reenterOnQuery = YES;
    s.learning = [[LearnedWords alloc] initWithPath:@":memory:"];
    reentrantBefore = doc.text;
    type(s, doc, @"shijie ");
    assert([doc.text isEqual:[reentrantBefore stringByAppendingString:@"世界"]] && !doc.marked.length);
    doc.reenterOnQuery = NO;
    doc.reentrantSession = nil;

    // Write failures must reset local state so the next identical preedit is not falsely deduplicated
    // and failed commits neither leak into SQLite nor double-send on subsequent keys.
    assert([s key:0 characters:@"n" flags:0]);
    doc.failNextSetMarked = YES;
    doc.turnMutations = 0;
    assert(![s deliverTo:client]);
    assert(!s.clientMarked && !s.markedClientText && !s.raw.length && !doc.marked.length);
    type(s, doc, @"n");
    assert([doc.marked isEqual:@"n"] && s.clientMarked);
    assert([s key:kVK_Escape characters:@"" flags:0]);
    deliver(s, doc);
    assert(!doc.marked.length);

    // 1. Focus loss / deactivation / re-activation during markedRange query (keyboard & mouse paths).
    for (int mousePath = 0; mousePath <= 1; ++mousePath) {
        for (QueryLifecycleAction act = QueryActionDeactivate; act <= QueryActionDeactivateAndReactivate; ++act) {
            s.learning = [[LearnedWords alloc] initWithPath:@":memory:"];
            Document *focusDoc = [Document new];
            focusDoc.text = @"原框";
            Document *newDoc = [Document new];
            newDoc.text = @"新框";
            focusDoc.reactivateTarget = newDoc;
            focusDoc.reentrantSession = s;
            [s activateForClient:focusDoc];
            type(s, focusDoc, @"nihao");
            assert([focusDoc.marked isEqual:@"nihao"]);
            focusDoc.queryAction = act;
            focusDoc.turnMutations = 0;
            if (mousePath) {
                assert([s choose:0]);
            } else {
                assert([s key:0 characters:@" " flags:0]);
            }
            assert(![s deliverTo:(id<IMKTextInput>)focusDoc]);
            assert([focusDoc.text isEqual:@"原框"] && focusDoc.turnMutations == 0);
            assert(!s.raw.length && !s.inlinePrefix.length && !s.clientMarked);
            assert(![s.learning rank:@[] input:@"nihao"].count);
            // Subsequent typing in a newly activated field must not receive the aborted commit.
            [s activateForClient:newDoc];
            type(s, newDoc, @"shijie ");
            assert([newDoc.text isEqual:@"新框世界"] && !newDoc.marked.length);
        }
    }
    [s activateForClient:doc];

    // 2. Natural recovery on the next keystroke after insertText: failure WITHOUT manually clearing doc.marked.
    // 2a. Rejected before mutation: host still holds stale marked text "你hao", next word replaces it cleanly.
    s.learning = [[LearnedWords alloc] initWithPath:@":memory:"];
    type(s, doc, @"ni'hao");
    NSUInteger niIdx = [[s.items valueForKey:@"text"] indexOfObject:@"你"];
    assert(niIdx != NSNotFound && [s choose:niIdx]);
    deliver(s, doc);
    assert([doc.marked isEqual:@"你hao"]);
    assert(![s.learning rank:@[] input:@"ni"].count);
    assert([s key:0 characters:@" " flags:0]);
    NSString *beforeFailedInsert = doc.text;
    doc.failNextInsert = YES;
    doc.turnMutations = 0;
    assert(![s deliverTo:client]);
    assert([doc.text isEqual:beforeFailedInsert] && [doc.marked isEqual:@"你hao"]);
    assert(!s.clientMarked && !s.inlinePrefix.length && !s.raw.length);
    assert(![s.learning rank:@[] input:@"ni"].count && ![s.learning rank:@[] input:@"nihao"].count);
    // Do NOT touch doc.marked; type the next word directly and verify clean recovery.
    type(s, doc, @"shijie ");
    assert([doc.text isEqual:[beforeFailedInsert stringByAppendingString:@"世界"]] && !doc.marked.length);
    assert(![s.learning rank:@[] input:@"ni"].count && [s.learning rank:@[] input:@"shijie"].count == 1);

    // 2b. Mutated document then threw on IPC return: must never auto-resend on next keystroke or clear a new field.
    type(s, doc, @"nihao");
    NSString *beforeLateThrow = doc.text;
    assert([s key:0 characters:@" " flags:0]);
    doc.failAfterMutatingInsert = YES;
    doc.turnMutations = 0;
    assert(![s deliverTo:client]);
    assert([doc.text isEqual:[beforeLateThrow stringByAppendingString:@"你好"]] && !doc.marked.length);
    type(s, doc, @"shijie ");
    assert([doc.text isEqual:[beforeLateThrow stringByAppendingString:@"你好世界"]] && !doc.marked.length);

    // 3a. Exact 127, 128, and 129 UTF-16 inlinePrefix boundaries with remaining editable pinyin, single mutation per turn.
    for (NSNumber *targetLen in @[@127, @128, @129]) {
        NSUInteger want = targetLen.unsignedIntegerValue;
        Document *bdoc = [Document new];
        bdoc.text = @"头:";
        Session *bs = [[Session alloc] initWithEngine:engine];
        NSMutableString *expectedPrefix = [NSMutableString string];
        type(bs, bdoc, @"ni");
        while (expectedPrefix.length + 2 < want) {
            type(bs, bdoc, @"haoni");
            NSUInteger idx2 = [[bs.items valueForKey:@"text"] indexOfObject:@"你好"];
            assert(idx2 != NSNotFound && [bs choose:idx2]);
            deliver(bs, bdoc);
            [expectedPrefix appendString:@"你好"];
        }
        NSUInteger rem = want - expectedPrefix.length;
        assert(rem == 1 || rem == 2);
        type(bs, bdoc, rem == 1 ? @"hao" : @"haoma");
        NSString *lastPiece = rem == 1 ? @"你" : @"你好";
        NSUInteger pIdx = [[bs.items valueForKey:@"text"] indexOfObject:lastPiece];
        assert(pIdx != NSNotFound && [bs choose:pIdx]);
        deliver(bs, bdoc);
        [expectedPrefix appendString:lastPiece];
        assert(bs.inlinePrefix.length == want);
        assert([bdoc.text isEqual:@"头:"]); // Prefix has NOT been prematurely committed via insertText:.
        // Remaining pinyin ("hao" or "ma") stays editable (backspace + retype + final confirm).
        NSString *remKey = bs.raw;
        assert(remKey.length >= 2);
        NSString *lastChar = [remKey substringFromIndex:remKey.length - 1];
        assert([bs key:kVK_Delete characters:@"" flags:0]);
        deliver(bs, bdoc);
        type(bs, bdoc, lastChar);
        NSString *tailExpected = bs.items.firstObject.text;
        type(bs, bdoc, @" ");
        assert(!bdoc.marked.length && !bs.clientMarked);
        NSString *fullExpected = [NSString stringWithFormat:@"头:%@%@", expectedPrefix, tailExpected];
        assert([bdoc.text isEqual:fullExpected]);
    }

    // 3b. Continuous non-pinyin key repeat across 5x MaxInput preserves 100% of characters without silent drops,
    // keeping marked length <= MaxInlinePrefix + MaxInput and <= 1 host mutation per keystroke.
    NSString *longRun = [@"" stringByPaddingToLength:MaxInput * 5 + 10 withString:@"v" startingAtIndex:0];
    NSString *beforeLong = doc.text;
    for (NSUInteger i = 0; i < longRun.length; ++i) {
        assert([s key:0 characters:@"v" flags:0]);
        deliver(s, doc);
        assert(doc.marked.length <= MaxInlinePrefix + MaxInput);
    }
    assert(s.raw.length > 0);
    assert([s key:kVK_Return characters:@"\r" flags:0]);
    deliver(s, doc);
    assert(!doc.marked.length && !s.clientMarked);
    assert([[doc.text substringFromIndex:beforeLong.length] isEqual:longRun]);

    NSString *beforeLongEsc = doc.text;
    for (NSUInteger i = 0; i < longRun.length; ++i) {
        assert([s key:0 characters:@"v" flags:0]);
        deliver(s, doc);
        assert(doc.marked.length <= MaxInlinePrefix + MaxInput);
    }
    NSUInteger tailPending = s.raw.length;
    assert(tailPending > 0);
    assert([s key:kVK_Escape characters:@"" flags:0]);
    deliver(s, doc);
    assert(!doc.marked.length && !s.clientMarked);
    assert(doc.text.length - beforeLongEsc.length == longRun.length - tailPending);

    // 3c. Continuous valid pinyin hitting MaxInlinePrefix + MaxInput signals onLimitReached, never mutates > 1x,
    // and cleanly commits and accepts the next word.
    __block NSUInteger limitAlerts = 0;
    s.onLimitReached = ^{ ++limitAlerts; };
    NSString *beforePinyinCap = doc.text;
    for (NSUInteger i = 0; i < 250; ++i) {
        assert([s key:0 characters:@"a" flags:0]);
        deliver(s, doc);
        assert(doc.marked.length <= MaxInlinePrefix + MaxInput);
    }
    assert(limitAlerts > 0);
    type(s, doc, @" ");
    assert(!doc.marked.length && !s.clientMarked && doc.text.length > beforePinyinCap.length);
    type(s, doc, @"nihao ");
    assert([doc.text hasSuffix:@"你好"] && !doc.marked.length);
    s.onLimitReached = nil;

    // 4. Post-insert selectedRange query (when markedRange is unavailable and smart ranker is active):
    // verifies both normal context chaining and focus-loss generation checks strictly before context/SQLite updates.
    for (int noMark = 0; noMark <= 1; ++noMark) {
        Session *rs = [[Session alloc] initWithEngine:engine];
        rs.ranker = (SmartRanker *)[StubRanker new];
        rs.learning = [[LearnedWords alloc] initWithPath:@":memory:"];
        Document *rdoc = [Document new];
        rdoc.omitMarkedRange = (noMark == 1);
        rdoc.text = @"草稿";
        [rs activateForClient:rdoc];
        type(rs, rdoc, @"dandu ");
        assert([rdoc.text isEqual:@"草稿单独"] && [rs.context isEqual:@"单独"]);
        type(rs, rdoc, @"nihao ");
        assert([rdoc.text isEqual:@"草稿单独你好"] && [rs.context isEqual:@"单独你好"]);
    }
    for (QueryLifecycleAction act = QueryActionDeactivate; act <= QueryActionDeactivateAndReactivate; ++act) {
        Session *rs = [[Session alloc] initWithEngine:engine];
        rs.ranker = (SmartRanker *)[StubRanker new];
        rs.learning = [[LearnedWords alloc] initWithPath:@":memory:"];
        Document *oldDoc = [Document new];
        oldDoc.omitMarkedRange = YES;
        oldDoc.text = @"旧框";
        oldDoc.reentrantSession = rs;
        [rs activateForClient:oldDoc];
        type(rs, oldDoc, @"dandu");
        oldDoc.selectedRangeAction = act;
        oldDoc.turnMutations = 0;
        assert([rs key:0 characters:@" " flags:0]);
        assert(![rs deliverTo:(id<IMKTextInput>)oldDoc]);
        assert([oldDoc.text isEqual:@"旧框单独"] && oldDoc.turnMutations == 1);
        assert(!rs.context.length && !rs.raw.length && !rs.clientMarked);
        assert(![rs.learning rank:@[] input:@"dandu"].count);
        Document *nextDoc = [Document new];
        nextDoc.omitMarkedRange = YES;
        nextDoc.text = @"新框";
        [rs activateForClient:nextDoc];
        type(rs, nextDoc, @"nihao ");
        assert([nextDoc.text isEqual:@"新框你好"] && [rs.context isEqual:@"你好"]);
        assert(![rs.learning rank:@[] input:@"dandu"].count && [rs.learning rank:@[] input:@"nihao"].count == 1);
    }

    // 5. Unannounced client switch (Field A has active pinyin + staged pick; Field B sends Space without activateServer:;
    // stale Field A event arrives late).
    {
        Session *cs = [[Session alloc] initWithEngine:engine];
        cs.ranker = (SmartRanker *)[StubRanker new];
        cs.learning = [[LearnedWords alloc] initWithPath:@":memory:"];
        Document *docA = [Document new];
        docA.text = @"A:";
        Document *docB = [Document new];
        docB.text = @"B:";
        [cs activateForClient:docA];
        type(cs, docA, @"shijie ");
        assert([cs.context isEqual:@"世界"]);
        type(cs, docA, @"ni'hao");
        NSUInteger pickNi = [[cs.items valueForKey:@"text"] indexOfObject:@"你"];
        assert(pickNi != NSNotFound && [cs choose:pickNi]);
        deliver(cs, docA);
        assert([docA.marked isEqual:@"你hao"]);
        // Field B arrives directly on handleEvent:client: without activateServer:.
        assert(![cs isBoundToClient:docB]);
        [cs activateForClient:docB];
        assert([cs isBoundToClient:docB]);
        assert(!cs.raw.length && !cs.inlinePrefix.length && !cs.items.count && !cs.context.length && !cs.clientMarked);
        // Space in Field B is NOT consumed as Field A's candidate commit.
        assert(![cs key:0 characters:@" " flags:0]);
        assert([docB.text isEqual:@"B:"]);
        // Late delivery targeted at stale Field A is rejected.
        assert(![cs deliverTo:(id<IMKTextInput>)docA]);
        type(cs, docB, @"dandu ");
        assert([docB.text isEqual:@"B:单独"] && [cs.context isEqual:@"单独"]);
        assert(![cs.learning rank:@[] input:@"ni"].count);
    }

    // 6. Unified secure-input cleanup on mouse click + immediate focus loss (whole-word & partial preedit).
    for (int partial = 0; partial <= 1; ++partial) {
        for (int clickBeforeBlur = 0; clickBeforeBlur <= 1; ++clickBeforeBlur) {
            Session *ss = [[Session alloc] initWithEngine:engine];
            ss.ranker = (SmartRanker *)[StubRanker new];
            ss.learning = [[LearnedWords alloc] initWithPath:@":memory:"];
            Document *sdoc = [Document new];
            sdoc.text = @"框:";
            [ss activateForClient:sdoc];
            type(ss, sdoc, @"shijie ");
            assert([ss.context isEqual:@"世界"]);
            if (partial) {
                type(ss, sdoc, @"ce'shi");
                NSUInteger ceIdx = [[ss.items valueForKey:@"text"] indexOfObject:@"测"];
                assert(ceIdx != NSNotFound && [ss choose:ceIdx]);
                deliver(ss, sdoc);
                assert([sdoc.marked isEqual:@"测shi"]);
            } else {
                type(ss, sdoc, @"ceshi");
                assert([sdoc.marked isEqual:@"ceshi"]);
            }
            if (clickBeforeBlur) {
                sdoc.turnMutations = 0;
                assert([ss clearIfSecure:YES inClient:(id<IMKTextInput>)sdoc]);
                assert(!sdoc.marked.length && sdoc.turnMutations == 1);
                assert(!ss.raw.length && !ss.inlinePrefix.length && !ss.items.count && !ss.context.length);
            }
            sdoc.turnMutations = 0;
            [ss finishIn:(id<IMKTextInput>)sdoc secure:YES];
            // Never commit residual preedit, and always leave the original editor's marked text empty.
            assert([sdoc.text isEqual:@"框:世界"]);
            assert(!sdoc.marked.length);
            assert(!ss.raw.length && !ss.inlinePrefix.length && !ss.items.count && !ss.context.length && !ss.clientMarked);
            assert(![ss.learning rank:@[] input:@"ce"].count && ![ss.learning rank:@[] input:@"ceshi"].count);
        }
    }
    // Cross-field guard: secure cleanup targeting a different field must never send setMarkedText:@"" to the new field.
    {
        Session *ss = [[Session alloc] initWithEngine:engine];
        Document *origDoc = [Document new];
        origDoc.text = @"原框";
        Document *otherDoc = [Document new];
        otherDoc.text = @"新框";
        [ss activateForClient:origDoc];
        type(ss, origDoc, @"ceshi");
        assert([origDoc.marked isEqual:@"ceshi"]);
        assert([ss clearIfSecure:YES inClient:(id<IMKTextInput>)otherDoc]);
        assert(otherDoc.setMarkedCalls == 0 && otherDoc.insertCalls == 0);
    }

    // Direct punctuation when idle (no active markedText) must NOT query markedRange or emit empty setMarkedText!
    s.learning = [[LearnedWords alloc] initWithPath:@":memory:"];
    NSUInteger prevSetMarked = doc.setMarkedCalls;
    NSUInteger prevMarkedRange = doc.markedRangeCalls;
    type(s, doc, @",");
    assert([doc.text hasSuffix:@"，"]);
    assert(doc.setMarkedCalls == prevSetMarked && doc.markedRangeCalls == prevMarkedRange);
}

static void checkLayout(void) {
    CGFloat widths[GridSize] = {1500,500,170,17,34,30,40,30};
    NSRect screen = NSMakeRect(-1000, 20, 980, 720);
    for (NSInteger i = 0; i < 3; ++i) {
        CandidateLayout layout = positionCandidates(screen, NSMakeRect(-28,22,1,20), widths, i*PageSize, 18, 80, NO);
        assert(NSContainsRect(screen, layout.frame));
        assert(NSMinY(layout.frame) > 42);
        assert(layout.count == (i == 2 ? 2 : PageSize));
        assert(layout.canGoBack == (i > 0) && layout.canGoForward == (i < 2));
        for (NSInteger j = 0; j < layout.count; ++j) {
            NSRect box = layout.choices[j];
            assert(NSWidth(box) >= 45 && NSMaxX(box) <= NSWidth(layout.frame));
            assert(choiceAtPoint(layout, NSMakePoint(NSMidX(box),20)) == j);
        }
        assert(choiceAtPoint(layout, NSMakePoint(NSMidX(layout.previous),20)) ==
               (layout.canGoBack ? PreviousPage : NSNotFound));
        assert(choiceAtPoint(layout, NSMakePoint(NSMidX(layout.next),20)) ==
               (layout.canGoForward ? NextPage : NSNotFound));
    }
    CandidateLayout grid = positionCandidates(screen,NSMakeRect(-35,37,1,19),widths,0,26,80,YES);
    assert(grid.count == 24 && grid.canGoForward && NSContainsRect(screen,grid.frame));
    for (int j = 0; j < GridSize; ++j)
        assert(choiceAtPoint(grid,NSMakePoint(NSMidX(grid.choices[j]),NSMidY(grid.choices[j]))) == j);
    CandidateLayout page = positionCandidates(screen,NSMakeRect(-600,700,1,20), widths, 0, 2, 0, NO);
    assert(NSMaxY(page.frame) < 700 && NSContainsRect(screen, page.frame));
    assert(!page.canGoBack && !page.canGoForward);
}

static NSEvent *keyDownEvent(NSUInteger keyCode, NSString *chars, NSEventModifierFlags flags, NSTimeInterval ts) {
    return [NSEvent keyEventWithType:NSEventTypeKeyDown
                            location:NSZeroPoint
                       modifierFlags:flags
                           timestamp:ts
                        windowNumber:0
                             context:nil
                          characters:chars
         charactersIgnoringModifiers:chars
                           isARepeat:NO
                             keyCode:(unsigned short)keyCode];
}

static NSEvent *flagsEvent(NSUInteger keyCode, NSEventModifierFlags flags, NSTimeInterval ts) {
    return [NSEvent keyEventWithType:NSEventTypeFlagsChanged
                            location:NSZeroPoint
                       modifierFlags:flags
                           timestamp:ts
                        windowNumber:0
                             context:nil
                          characters:@""
         charactersIgnoringModifiers:@""
                           isARepeat:NO
                             keyCode:(unsigned short)keyCode];
}

static NSTimeInterval gSimEventClock = 1.0;

static void controllerType(QingInputController *ctl, Document *doc, NSString *keys) {
    for (NSUInteger i = 0; i < keys.length; ++i) {
        NSString *ch = [keys substringWithRange:NSMakeRange(i, 1)];
        doc.turnMutations = 0;
        gSimEventClock += 0.03;
        NSEvent *ev = keyDownEvent(0, ch, 0, gSimEventClock);
        if ([ctl handleEvent:ev client:doc]) {
            assert(doc.turnMutations <= 1u);
        } else {
            doc.text = [doc.text stringByAppendingString:ch];
        }
    }
}

static void checkServerRouting(Engine *engine) {
    // A web editor may expose only the selection, even during live preedit.
    for (int action = 0; action < 7; ++action) {
        Document *a = [Document new], *b = [Document new];
        a.text = @"A:";
        b.text = @"B";
        a.omitMarkedRange = b.omitMarkedRange = YES;
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = a;
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
            ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id)client];
        [ctl setSimulatesServerClientTracking:YES];
        [ctl activateServer:client];
        for (NSString *key in @[@"d",@"a",@"n",@"d",@"u"]) {
            a.turnMutations = 0;
            assert([ctl handleEvent:keyDownEvent(0,key,0,1) client:client]);
        }
        a.turnMutations = 0;
        void (^click)(NSInteger) = ctl.candidateClickHandler;
        assert(click);
        if (action == 0 || action == 5) {
            if (action == 5) {
                a.useOverrideSelectedRange = YES;
                a.overrideSelectedRange = NSMakeRange(NSNotFound,0);
                assert(![ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,2) client:client]);
                assert(a.insertCalls == 0 && [a.marked isEqual:@"dandu"]);
                a.useOverrideSelectedRange = NO;
                assert([ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,3) client:client]);
            }
            click(0);
            assert([a.text isEqual:@"A:单独"]);
        } else {
            client.target = b;
            if (action == 1) click(0);
            if (action == 2) assert(![ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,2) client:client]);
            if (action == 3) {
                assert([ctl handleEvent:keyDownEvent(0,@"n",0,2) client:client]);
                assert([b.marked isEqual:@"n"]);
            }
            if (action == 4) {
                b.omitMarkedRange = NO;
                b.marked = @"other";
                click(0);
                assert([b.marked isEqual:@"other"]);
            }
            if (action == 6) {
                b.useOverrideSelectedRange = YES;
                b.overrideSelectedRange = NSMakeRange(a.text.length + a.marked.length,2);
                click(0);
            }
            assert(b.insertCalls == 0 && b.setMarkedCalls == (action == 3 ? 1u : 0u));
        }
        [ctl inputControllerWillClose];
    }
    for (int action = 0; action < 9; ++action) {
        Document *old = [Document new], *current = [Document new];
        old.text = @"A:";
        current.text = @"B:";
        _IPMDServerClientWrapperTestMock *a = [_IPMDServerClientWrapperTestMock new];
        _IPMDServerClientWrapperTestMock *b = [_IPMDServerClientWrapperTestMock new];
        a.target = old;
        b.target = current;
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
            ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id)a];
        [ctl setSimulatesServerClientTracking:YES];
        [ctl activateServer:a];
        [ctl deactivateServer:a];
        [ctl activateServer:b];
        for (NSString *c in @[@"d",@"a",@"n",@"d",@"u"]) {
            current.turnMutations = 0;
            assert([ctl handleEvent:keyDownEvent(0,c,0,1) client:b]);
        }
        void (^choose)(NSInteger) = ctl.candidateClickHandler;
        assert(choose);
        current.turnMutations = 0;
        if (action < 3) {
            NSEvent *late = action == 0 ? flagsEvent(kVK_Shift,NSEventModifierFlagShift,2) :
                keyDownEvent(0,action == 1 ? @"n" : @" ",0,2);
            assert(![ctl handleEvent:late client:a]);
            assert(ctl.candidatesVisible && [ctl.session.raw isEqual:@"dandu"]);
            choose(0);
            assert([current.text isEqual:@"B:单独"] && !current.marked.length);
        } else {
            // The same IMK object can serve a different editor without an activation.
            b.target = old;
            if (action == 3) old.marked = @"other";
            if (action == 4) [ctl commitComposition:b];
            else if (action == 5) [ctl deactivateServer:b];
            else if (action == 6) choose(0);
            else if (action == 7) {
                assert([ctl handleEvent:keyDownEvent(0,@"n",0,2) client:b]);
                assert([old.marked isEqual:@"n"] && [ctl.session.raw isEqual:@"n"]);
            } else [ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,2) client:b];
            if (action == 3) assert([old.marked isEqual:@"other"]);
        }
        assert(old.insertCalls == 0 && old.setMarkedCalls == (action == 7 ? 1u : 0u));
        [ctl inputControllerWillClose];
    }
}

static void checkWebMarkReadback(Engine *engine) {
    for (int scenario = 0; scenario < 7; ++scenario) {
        Document *doc = [Document new];
        doc.text = @"";
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = doc;
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
            ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id)client];
        [ctl setSimulatesServerClientTracking:YES];
        [ctl activateServer:client];
        assert([ctl handleEvent:keyDownEvent(0,@"a",0,1) client:client]);
        doc.turnMutations = 0;
        if (scenario == 0) doc.truncatedSubstringCount = 1;
        if (scenario == 1) doc.nilAttributedSubstringCount = 1;
        assert([ctl handleEvent:keyDownEvent(0,@"n",0,2) client:client]);
        assert(ctl.candidatesVisible && [doc.marked isEqual:@"an"]);
        doc.turnMutations = 0;
        if (scenario == 2) doc.truncatedSubstringCount = 1;
        if (scenario == 3) doc.nilAttributedSubstringCount = 1;
        if (scenario == 4) doc.truncatedSubstringCount = 2;
        if (scenario >= 5) {
            Document *other = [Document new];
            other.text = @"";
            other.marked = scenario == 5 ? @"shi" : @"ni";
            doc.truncatedSubstringCount = 1;
            doc.onAttributedSubstringQuery = ^{ client.target = other; };
            assert(![ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,3) client:client]);
            assert(!doc.turnMutations && !other.turnMutations);
            assert(other.attributedSubstringCalls == (scenario == 5 ? 0u : 1u));
        } else {
            if (scenario == 4) {
                assert(![ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,3) client:client]);
                assert(!doc.turnMutations && [doc.marked isEqual:@"an"]);
            }
            assert([ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,4) client:client]);
            assert([doc.text isEqual:@"安"] && doc.insertCalls == 1 && !doc.marked.length);
        }
        [ctl inputControllerWillClose];
    }
}

static void checkStaleMarkReadback(Engine *engine) {
    for (int scenario = 0; scenario < 13; ++scenario) {
        Document *doc = [Document new];
        doc.text = @"前文";
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = doc;
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
            ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id)client];
        [ctl setSimulatesServerClientTracking:YES];
        [ctl activateServer:client];
        doc.staleSubstring = scenario < 8 || scenario >= 10;
        if (scenario >= 10) {
            doc.useOverrideSelectedRange = YES;
            doc.overrideSelectedRange = NSMakeRange(scenario == 10 ? 0 : 120, 0);
        }
        for (NSString *key in @[@"a", @"n"]) {
            if (scenario == 8 && [key isEqual:@"n"]) {
                __weak Document *weakDoc = doc;
                doc.onSetMarkedText = ^{ weakDoc.staleSubstring = YES; };
            }
            doc.turnMutations = 0;
            assert([ctl handleEvent:keyDownEvent(0,key,0,1) client:client]);
        }
        assert(ctl.candidatesVisible && [doc.marked isEqual:@"an"]);
        doc.turnMutations = 0;
        if (scenario == 12) doc.overrideSelectedRange = NSMakeRange(2,2);
        if (scenario == 9) {
            doc.staleSubstring = YES;
            assert(![ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,1.5) client:client]);
            assert([ctl.session.raw isEqual:@"an"] && !doc.turnMutations);
            doc.staleSubstring = NO;
        }
        if (scenario < 3 || scenario >= 8) {
            if (scenario == 2) {
                ++ctl.simulatedMouseDownCount;
                ctl.candidateClickHandler(0);
            } else {
                BOOL digit = scenario == 1;
                assert([ctl handleEvent:keyDownEvent(digit ? kVK_ANSI_1 : kVK_Space,
                    digit ? @"1" : @" ",0,2) client:client]);
            }
            assert([doc.text isEqual:@"前文安"] && doc.insertCalls == 1);
            if (scenario >= 10) {
                doc.overrideSelectedRange = NSMakeRange(120,0);
                for (NSString *key in @[@"n", @"i", @"h", @"a", @"o", @" "]) {
                    doc.turnMutations = 0;
                    assert([ctl handleEvent:keyDownEvent([key isEqual:@" "] ? kVK_Space : 0,key,0,3) client:client]);
                }
                assert([doc.text isEqual:@"前文安你好"] && doc.insertCalls == 2);
            }
        } else {
            Document *other = [Document new];
            other.text = @"后文";
            other.marked = @"ni";
            if (scenario == 3) ++ctl.simulatedMouseDownCount;
            if (scenario == 4) other.text = @"";
            if (scenario == 5) {
                other.useOverrideSelectedRange = YES;
                other.overrideSelectedRange = NSMakeRange(3,0);
            }
            if (scenario == 6) {
                other.marked = @"shi";
                doc.onSelectedRangeQuery = ^{ client.target = other; };
            } else {
                client.target = other;
            }
            if (scenario == 7) [ctl commitComposition:client];
            else assert(![ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,2) client:client]);
            assert(!doc.turnMutations && !other.turnMutations);
        }
        [ctl inputControllerWillClose];
    }
}

static void checkIndependentWebSelection(Engine *engine) {
    // A document selection or an autocomplete suffix can outlive the first key.
    // The host's marked span still follows every edit, but its text cache lags.
    typedef NS_ENUM(int, Selection) { QuoteBefore, QuoteAfter, Completion, OnlyAtCommit };
    for (Selection selection = QuoteBefore; selection <= OnlyAtCommit; ++selection) {
        for (int choice = 0; choice < 3; ++choice) {
            Document *doc = [Document new];
            doc.text = @"前文";
            doc.staleSubstring = YES;
            _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
            client.target = doc;
            QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id)client];
            [ctl setSimulatesServerClientTracking:YES];
            [ctl activateServer:client];
            NSTimeInterval time = 1;
            for (NSString *raw in @[@"an", @"nihao"]) {
                for (NSUInteger i = 0; i <= raw.length; ++i) {
                    BOOL commit = i == raw.length;
                    doc.useOverrideSelectedRange = selection != OnlyAtCommit || commit;
                    doc.overrideSelectedRange = selection == QuoteBefore ? NSMakeRange(0, 2) :
                        selection == Completion ? NSMakeRange(doc.text.length + doc.marked.length, 7) :
                        NSMakeRange(100, 20);
                    doc.turnMutations = 0;
                    if (!commit) {
                        NSString *key = [raw substringWithRange:NSMakeRange(i, 1)];
                        assert([ctl handleEvent:keyDownEvent(0, key, 0, time) client:client]);
                        assert(ctl.candidatesVisible && [ctl.session.raw isEqual:[raw substringToIndex:i + 1]]);
                    } else if (choice == 2) {
                        ++ctl.simulatedMouseDownCount;
                        ctl.candidateClickHandler(0);
                    } else {
                        assert([ctl handleEvent:keyDownEvent(choice ? kVK_ANSI_1 : kVK_Space,
                            choice ? @"1" : @" ", 0, time) client:client]);
                    }
                    time += 0.1;
                    assert(doc.turnMutations == 1);
                }
                assert(!doc.marked.length && !ctl.session.raw.length);
            }
            assert([doc.text isEqual:@"前文安你好"] && doc.insertCalls == 2);
            [ctl inputControllerWillClose];
        }
    }
}

static void checkWebSelectionGuards(Engine *engine) {
    typedef NS_ENUM(int, Guard) { PartialOverlap, InvalidRange, ChangedMark, ClickDuringRead };
    for (Guard guard = PartialOverlap; guard <= ClickDuringRead; ++guard) {
        Document *doc = [Document new];
        doc.text = @"前文";
        doc.staleSubstring = YES;
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = doc;
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
            ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id)client];
        [ctl setSimulatesServerClientTracking:YES];
        [ctl activateServer:client];
        assert([ctl handleEvent:keyDownEvent(0, @"a", 0, 1) client:client]);
        doc.turnMutations = 0;
        assert([ctl handleEvent:keyDownEvent(0, @"n", 0, 2) client:client]);
        doc.turnMutations = 0;
        doc.useOverrideSelectedRange = YES;
        doc.overrideSelectedRange = NSMakeRange(4, 7);
        Document *other = [Document new];
        other.text = doc.text;
        other.marked = guard == ChangedMark ? @"shi" : @"ni";
        if (guard == PartialOverlap) doc.overrideSelectedRange = NSMakeRange(3, 2);
        else if (guard == InvalidRange) doc.overrideSelectedRange = NSMakeRange(NSNotFound - 1, 3);
        else doc.onSelectedRangeQuery = ^{
            if (guard == ClickDuringRead) ++ctl.simulatedMouseDownCount;
            client.target = other;
        };
        assert(![ctl handleEvent:keyDownEvent(kVK_Space, @" ", 0, 3) client:client]);
        assert(!doc.turnMutations && !other.turnMutations);
        if (client.target == doc) {
            doc.overrideSelectedRange = NSMakeRange(4, 7);
            assert([ctl handleEvent:keyDownEvent(kVK_Space, @" ", 0, 4) client:client]);
            assert([doc.text isEqual:@"前文安"] && doc.insertCalls == 1);
        }
        [ctl inputControllerWillClose];
    }
}

static void checkServerFailures(Engine *engine) {
    // A failed read is not a focus change. Repeated failures must not turn
    // the next letter into a replacement for a mark we cannot verify.
    for (int failure = 0; failure < 3; ++failure) {
        Document *doc = [Document new];
        doc.text = @"";
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = doc;
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
            ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id)client];
        [ctl setSimulatesServerClientTracking:YES];
        [ctl activateServer:client];
        assert([ctl handleEvent:keyDownEvent(0,@"n",0,1) client:client]);
        doc.unavailableMarkedRange = failure == 0;
        doc.throwMarkedRangeCount = failure == 1 ? 100 : 0;
        doc.nilAttributedSubstringCount = failure == 2 ? 100 : 0;
        for (int i = 0; i < 50; ++i) {
            doc.turnMutations = 0;
            assert(![ctl handleEvent:keyDownEvent(0,@"a",0,2+i) client:client]);
            assert([doc.marked isEqual:@"n"] && doc.setMarkedCalls == 1 && !doc.insertCalls);
        }
        doc.unavailableMarkedRange = NO;
        doc.throwMarkedRangeCount = doc.nilAttributedSubstringCount = 0;
        for (NSString *key in @[@"i",@"h",@"a",@"o",@" "]) {
            doc.turnMutations = 0;
            assert([ctl handleEvent:keyDownEvent(0,key,0,55) client:client]);
        }
        assert([doc.text isEqual:@"你好"] && doc.insertCalls == 1);
        [ctl inputControllerWillClose];
    }
    for (int action = 0; action < 6; ++action) {
        Document *doc = [Document new];
        doc.text = @"";
        doc.noCaret = YES;
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = doc;
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
            ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id)client];
        [ctl setSimulatesServerClientTracking:YES];
        [ctl activateServer:client];
        doc.failNextSetMarked = action == 0 || action == 2;
        doc.failAfterMark = action == 1;
        if (action == 2) doc.unavailableMarkedRange = YES;
        if (action == 4) {
            __weak Document *weakDoc = doc;
            doc.onCaretQuery = ^{
                weakDoc.marked = @"";
                [ctl commitComposition:client];
            };
        }
        if (action == 5) doc.onCaretQuery = ^{ ++ctl.simulatedMouseDownCount; };
        assert([ctl handleEvent:keyDownEvent(0,@"d",0,1) client:client]);
        if (action == 5) {
            assert(!doc.marked.length && !doc.setMarkedCalls && !doc.insertCalls && !ctl.candidatesVisible);
            assert([ctl handleEvent:keyDownEvent(0,@"d",0,2) client:client]);
        }
        if (action == 1 || action == 2) {
            assert(doc.setMarkedCalls == (action == 1 ? 1u : 0u) && !doc.insertCalls);
            assert(!ctl.session.raw.length);
        } else {
            assert([doc.marked isEqual:@"d"] && doc.setMarkedCalls == 1);
            for (NSString *key in @[@"a",@"n",@"d",@"u"]) {
                doc.turnMutations = 0;
                assert([ctl handleEvent:keyDownEvent(0,key,0,2) client:client]);
            }
            assert(doc.caretQueryCalls == (action == 5 ? 2u : 1u));
            doc.turnMutations = 0;
            doc.failAfterMutatingInsert = action == 3;
            ctl.candidateClickHandler(0);
            assert([doc.text isEqual:@"单独"] && doc.insertCalls == 1);
        }
        [ctl inputControllerWillClose];
    }
}

static void checkController(Engine *engine) {
    QPTestSecureInputHook = readSimulatedSecureInput;
    simulatedSecureInput = NO;
    checkServerRouting(engine);
    checkWebMarkReadback(engine);
    checkStaleMarkReadback(engine);
    checkIndependentWebSelection(engine);
    checkWebSelectionGuards(engine);
    checkServerFailures(engine);

    {
        Document *doc = [Document new];
        doc.text = @"";
        InputModes *modes = [[InputModes alloc] initWithDefaults:nil];
        [modes enter:@"example.editor"];
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                 ranker:(SmartRanker *)[StubRanker new]
                                                                               learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                  modes:modes
                                                                                 client:(id<IMKTextInput>)doc];
        [ctl activateServer:doc];
        NSMenu *rules = [[ctl menu] itemWithTitle:@"当前应用 · example.editor"].submenu;
        NSMenuItem *marks = [rules itemWithTitle:@"英文标点 ,.!?"];
        NSMenuItem *english = [rules itemWithTitle:@"进入时用英文"];
        assert(marks.target == ctl && english.target == ctl);
        void (*apply)(id, SEL, id) = (void (*)(id, SEL, id))[ctl methodForSelector:marks.action];
        apply(ctl, marks.action, @{(NSString *)kIMKCommandMenuItemName:marks});
        assert(modes.usesEnglishPunctuation);
        controllerType(ctl, doc, @"nihao!");
        assert([doc.text isEqual:@"你好!"] && !doc.marked.length && doc.insertCalls == 1);
        controllerType(ctl, doc, @"shi.");
        assert(ctl.session.selection == PageSize && doc.insertCalls == 1);
        void (^oldPageClick)(NSInteger) = ctl.candidateClickHandler;
        assert(oldPageClick);
        controllerType(ctl, doc, @",");
        oldPageClick(0);
        assert(!ctl.session.selection && [ctl.session.raw isEqual:@"shi"] && doc.insertCalls == 1);
        assert([ctl handleEvent:keyDownEvent(kVK_Escape, @"", 0, 2.0) client:doc]);
        apply(ctl, english.action, english);
        assert(modes.useEnglish);
        NSString *literal = @"v1.0 user@example.org https://example.org/a?q=2";
        controllerType(ctl, doc, literal);
        assert([doc.text hasSuffix:literal] && !doc.marked.length);
        doc.text = @"";
        [modes enter:@"example.other"];
        apply(ctl, english.action, english);
        assert(!modes.useEnglish && !modes.usesEnglishPunctuation);

        // A chord handed to the host during focus loss must not become a Shift tap.
        assert(![ctl handleEvent:flagsEvent(kVK_Shift, NSEventModifierFlagShift, 2.1) client:doc]);
        [ctl setSimulatedFocusedClient:nil];
        assert(![ctl handleEvent:keyDownEvent(kVK_ANSI_A, @"A", NSEventModifierFlagShift, 2.2) client:doc]);
        [ctl setSimulatedFocusedClient:(id<IMKTextInput>)doc];
        assert(![ctl handleEvent:flagsEvent(kVK_Shift, 0, 2.3) client:doc]);
        assert(!modes.useEnglish);
        controllerType(ctl, doc, @"nihao ");
        assert([doc.text isEqual:@"你好"] && !doc.marked.length);
        controllerType(ctl, doc, @"3.14 09:30");
        assert([doc.text isEqual:@"你好3.14 09:30"]);
    }

    // Navigation changes the panel only. Switching the preset must reach the same controller.
    {
        Document *doc = [Document new];
        doc.text = @"";
        InputModes *modes = [[InputModes alloc] initWithDefaults:nil];
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                 ranker:(SmartRanker *)[StubRanker new]
                                                                               learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                  modes:modes
                                                                                 client:(id<IMKTextInput>)doc];
        [ctl activateServer:doc];
        NSMenu *menu = [[ctl menu] itemWithTitle:@"候选翻页"].submenu;
        assert([menu itemWithTitle:@"快捷翻页（默认）"].state == NSControlStateValueOn);
        controllerType(ctl, doc, @"shi");
        assert(ctl.session.items.count > PageSize + 1);
        NSString *tenth = ctl.session.items[PageSize + 1].text;
        NSUInteger marks = doc.setMarkedCalls;
        controllerType(ctl, doc, @".,][");
        assert(!ctl.session.selection && !doc.insertCalls && doc.setMarkedCalls == marks);
        assert([ctl handleEvent:keyDownEvent(kVK_DownArrow, @"", 0, gSimEventClock + 0.01) client:doc]);
        assert(ctl.session.selection == PageSize && doc.setMarkedCalls == marks);
        controllerType(ctl, doc, @"2");
        assert([doc.text isEqual:tenth] && !doc.marked.length && doc.insertCalls == 1);

        NSMenuItem *original = [menu itemWithTitle:@"字在原操作"];
        assert(original.target == ctl && original.action);
        void (*selectPreset)(id, SEL, id) = (void (*)(id, SEL, id))[ctl methodForSelector:original.action];
        selectPreset(ctl, original.action, original);
        assert(modes.pagingKeys == QPPageOriginal);
        controllerType(ctl, doc, @"shi");
        assert([ctl handleEvent:keyDownEvent(kVK_DownArrow, @"", 0, gSimEventClock + 0.01) client:doc]);
        assert(ctl.session.expanded && !ctl.session.selection);
        controllerType(ctl, doc, @".");
        assert([doc.text hasSuffix:@"。"] && !doc.marked.length);
    }

    // 1. Controller-level secure input: whole-word & partial preedit, direct blur vs click-then-blur,
    // cross-field non-clearing, and first-key recovery upon returning to the original editor.
    for (int partial = 0; partial <= 1; ++partial) {
        for (int clickBeforeBlur = 0; clickBeforeBlur <= 1; ++clickBeforeBlur) {
            Document *doc = [Document new];
            doc.text = @"框:";
            LearnedWords *learn = [[LearnedWords alloc] initWithPath:@":memory:"];
            SmartRanker *rk = (SmartRanker *)[StubRanker new];
            InputModes *im = [[InputModes alloc] initWithDefaults:nil];
            QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                      ranker:rk
                                                                                    learning:learn
                                                                                       modes:im
                                                                                      client:(id<IMKTextInput>)doc];
            simulatedSecureInput = NO;
            [ctl activateServer:doc];
            controllerType(ctl, doc, @"shijie ");
            assert([doc.text isEqual:@"框:世界"] && [ctl.session.context isEqual:@"世界"]);
            if (partial) {
                controllerType(ctl, doc, @"ce'shi");
                NSUInteger ceIdx = [[ctl.session.items valueForKey:@"text"] indexOfObject:@"测"];
                assert(ceIdx != NSNotFound && ceIdx < PageSize && ctl.candidateClickHandler);
                doc.turnMutations = 0;
                ctl.candidateClickHandler((NSInteger)ceIdx);
                assert([doc.marked isEqual:@"测shi"] && doc.turnMutations == 1);
                // Uncommitted partial prefix must NOT overwrite committed context ("世界") before final commit!
                assert([ctl.session.context isEqual:@"世界"]);
            } else {
                controllerType(ctl, doc, @"ceshi");
                assert([doc.marked isEqual:@"ceshi"]);
            }
            assert(ctl.candidatesVisible && ctl.candidateClickHandler != nil);
            simulatedSecureInput = YES;
            if (clickBeforeBlur) {
                doc.turnMutations = 0;
                ctl.candidateClickHandler(0);
                assert(!doc.marked.length && doc.turnMutations == 1);
                assert(!ctl.candidatesVisible);
            }
            doc.turnMutations = 0;
            [ctl deactivateServer:doc];
            assert([doc.text isEqual:@"框:世界"]);
            assert(!doc.marked.length);
            assert(!ctl.candidatesVisible && !ctl.session.clientMarked);
            assert(!ctl.session.raw.length && !ctl.session.inlinePrefix.length && !ctl.session.context.length);
            assert(![learn rank:@[] input:@"ce"].count && ![learn rank:@[] input:@"ceshi"].count);

            // Return to the original editor with secure input off: first key and full commit must work cleanly.
            simulatedSecureInput = NO;
            [ctl activateServer:doc];
            controllerType(ctl, doc, @"n");
            assert([doc.marked isEqual:@"n"] && ctl.candidatesVisible);
            controllerType(ctl, doc, @"ihao ");
            assert([doc.text isEqual:@"框:世界你好"] && !doc.marked.length && !ctl.candidatesVisible);
        }
    }
    // Switching to another field before secure click/blur must NOT send empty setMarkedText to the new field.
    {
        Document *docA = [Document new];
        docA.text = @"原框";
        Document *docB = [Document new];
        docB.text = @"密码框";
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                  ranker:(SmartRanker *)[StubRanker new]
                                                                                learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                   modes:nil
                                                                                  client:(id<IMKTextInput>)docA];
        simulatedSecureInput = NO;
        [ctl activateServer:docA];
        controllerType(ctl, docA, @"ceshi");
        assert([docA.marked isEqual:@"ceshi"]);
        [ctl activateServer:docB];
        simulatedSecureInput = YES;
        [ctl handleEvent:keyDownEvent(0, @"a", 0, 2.0) client:docB];
        [ctl deactivateServer:docB];
        assert(docB.setMarkedCalls == 0 && docB.insertCalls == 0 && [docB.text isEqual:@"密码框"]);
        simulatedSecureInput = NO;
    }
    // Secure input turning ON synchronously inside markedRange, insertText:, or post-insert selectedRange
    // (without changing client or clientGeneration) must purge context and skip SQLite learning!
    for (int stage = 0; stage < 3; ++stage) {
        Document *sdoc = [Document new];
        sdoc.text = @"初:";
        sdoc.omitMarkedRange = (stage == 2);
        LearnedWords *learn = [[LearnedWords alloc] initWithPath:@":memory:"];
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                  ranker:(SmartRanker *)[StubRanker new]
                                                                                learning:learn
                                                                                   modes:nil
                                                                                  client:(id<IMKTextInput>)sdoc];
        simulatedSecureInput = NO;
        [ctl activateServer:sdoc];
        controllerType(ctl, sdoc, @"shijie ");
        assert([ctl.session.context isEqual:@"世界"]);
        controllerType(ctl, sdoc, @"ni'hao");
        NSUInteger niIdx = [[ctl.session.items valueForKey:@"text"] indexOfObject:@"你"];
        assert(niIdx != NSNotFound && niIdx < PageSize);
        sdoc.turnMutations = 0;
        ctl.candidateClickHandler((NSInteger)niIdx);
        assert([sdoc.marked isEqual:@"你hao"]);
        if (stage == 0) {
            sdoc.onMarkedRangeQuery = ^{ simulatedSecureInput = YES; };
        } else if (stage == 1) {
            sdoc.onInsertText = ^{ simulatedSecureInput = YES; };
        } else {
            sdoc.onSelectedRangeQuery = ^{ simulatedSecureInput = YES; };
        }
        controllerType(ctl, sdoc, @" ");
        assert([sdoc.text isEqual:@"初:世界你好"]);
        assert(!ctl.session.context.length);
        assert(![learn rank:@[] input:@"ni"].count && ![learn rank:@[] input:@"hao"].count &&
               ![learn rank:@[] input:@"nihao"].count);
        simulatedSecureInput = NO;
    }
    // Secure input turning ON inside setMarkedText: (both initial preedit and partial-pick preedit)
    // WITHOUT a subsequent key or focus loss: must retract the original editor's mark, hide candidates,
    // clear session memory, and never send setMarkedText:@"" to a different editor if focus also moved.
    for (int partialPick = 0; partialPick <= 1; ++partialPick) {
        Document *pdoc = [Document new];
        pdoc.text = @"原:";
        LearnedWords *learn = [[LearnedWords alloc] initWithPath:@":memory:"];
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                  ranker:(SmartRanker *)[StubRanker new]
                                                                                learning:learn
                                                                                   modes:nil
                                                                                  client:(id<IMKTextInput>)pdoc];
        simulatedSecureInput = NO;
        [ctl activateServer:pdoc];
        controllerType(ctl, pdoc, @"shijie ");
        assert([ctl.session.context isEqual:@"世界"]);
        if (partialPick) {
            controllerType(ctl, pdoc, @"ce'shi");
            NSUInteger ceIdx = [[ctl.session.items valueForKey:@"text"] indexOfObject:@"测"];
            assert(ceIdx != NSNotFound && ceIdx < PageSize);
            pdoc.onSetMarkedText = ^{ simulatedSecureInput = YES; };
            pdoc.turnMutations = 0;
            ctl.candidateClickHandler((NSInteger)ceIdx);
        } else {
            pdoc.onSetMarkedText = ^{ simulatedSecureInput = YES; };
            pdoc.turnMutations = 0;
            assert([ctl handleEvent:keyDownEvent(0, @"c", 0, 3.0) client:pdoc]);
        }
        assert(!pdoc.marked.length && [pdoc.text isEqual:@"原:世界"]);
        assert(!ctl.candidatesVisible && !ctl.session.clientMarked);
        assert(!ctl.session.raw.length && !ctl.session.inlinePrefix.length && !ctl.session.context.length);
        assert(![learn rank:@[] input:@"ce"].count);
        simulatedSecureInput = NO;
    }
    {
        // If focus ALSO moved to another field inside setMarkedText: when secure input turned on,
        // neither field keeps stale session state and the new field receives zero setMarkedText:@"" calls.
        Document *orig = [Document new];
        orig.text = @"原:";
        Document *other = [Document new];
        other.text = @"新:";
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                  ranker:(SmartRanker *)[StubRanker new]
                                                                                learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                   modes:nil
                                                                                  client:(id<IMKTextInput>)orig];
        simulatedSecureInput = NO;
        [ctl activateServer:orig];
        __weak QingInputController *weakCtl = ctl;
        orig.onSetMarkedText = ^{
            simulatedSecureInput = YES;
            [weakCtl activateServer:other];
        };
        orig.turnMutations = 0;
        assert([ctl handleEvent:keyDownEvent(0, @"c", 0, 3.2) client:orig]);
        // Focus already switched to `other` (`clientGeneration` changed): zero post-switch writes to `orig` OR `other`!
        assert(orig.setMarkedCalls == 1 && orig.insertCalls == 0 && orig.turnMutations == 1);
        assert(other.setMarkedCalls == 0 && other.insertCalls == 0);
        assert([orig.text isEqual:@"原:"]);
        assert(!ctl.candidatesVisible && !ctl.session.raw.length && !ctl.session.clientMarked);
        simulatedSecureInput = NO;
        controllerType(ctl, other, @"dandu ");
        assert([other.text isEqual:@"新:单独"] && !other.marked.length);
        // Returning to `orig` naturally overwrites any host-retained mark on the first keystroke without duplicates.
        [ctl activateServer:orig];
        controllerType(ctl, orig, @"shijie ");
        assert([orig.text isEqual:@"原:世界"] && !orig.marked.length);
    }
    // M2: Switching focus (activateServer:doc2), closing controller (inputControllerWillClose), deactivating,
    // or switching internal edit target on the SAME client object (mode == 3, e.g. Chromium/WebKit single-view web page)
    // inside setMarkedText:: zero post-invalidation mutations to original or new target, staged learning discarded,
    // and clean immediate recovery upon returning to original field.
    for (int mode = 0; mode < 4; ++mode) {
        Document *orig = [Document new];
        orig.text = @"原:";
        Document *other = [Document new];
        other.text = @"新:";
        LearnedWords *learn = [[LearnedWords alloc] initWithPath:@":memory:"];
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                  ranker:(SmartRanker *)[StubRanker new]
                                                                                learning:learn
                                                                                   modes:nil
                                                                                  client:(id<IMKTextInput>)orig];
        [ctl activateServer:orig];
        controllerType(ctl, orig, @"ce'shi");
        NSUInteger ceIdx = [[ctl.session.items valueForKey:@"text"] indexOfObject:@"测"];
        assert(ceIdx != NSNotFound && ceIdx < PageSize);
        NSUInteger callsBeforeClick = orig.setMarkedCalls;
        __weak QingInputController *weakCtl = ctl;
        __weak Document *weakOrig = orig;
        orig.onSetMarkedText = ^{
            QingInputController *c = weakCtl;
            Document *d = weakOrig;
            if (mode == 0) {
                [c deactivateServer:d];
            } else if (mode == 1) {
                [c inputControllerWillClose];
            } else if (mode == 2) {
                [c activateServer:other];
            } else {
                // Single IMKTextInput proxy switching internal web editable element with a fresh mark/selection:
                // returning from the old setMarkedText: must NOT send setMarkedText:@"" that wipes the new target!
                [c deactivateServer:d];
                d.marked = @"新选区";
                [c activateServer:d];
            }
        };
        orig.turnMutations = 0;
        ctl.candidateClickHandler((NSInteger)ceIdx);
        assert(orig.setMarkedCalls == callsBeforeClick + 1 && orig.insertCalls == 0 && orig.turnMutations == 1);
        assert([orig.text isEqual:@"原:"]);
        if (mode == 3) {
            assert([orig.marked isEqual:@"新选区"]);
        }
        assert(other.setMarkedCalls == 0 && other.insertCalls == 0 && !other.marked.length);
        assert(!ctl.candidatesVisible && !ctl.session.raw.length && !ctl.session.clientMarked);
        assert(![ctl.session hasPendingLearningForCommit:YES] && ![learn rank:@[] input:@"ce"].count);
        if (mode == 2) {
            controllerType(ctl, other, @"dandu ");
            assert([other.text isEqual:@"新:单独"] && !other.marked.length);
        }
        [ctl activateServer:orig];
        controllerType(ctl, orig, @"shijie ");
        assert([orig.text isEqual:@"原:世界"] && !orig.marked.length && ![learn rank:@[] input:@"ce"].count);
    }

    // 2. Caret rectangle query (attributesForCharacterIndex:lineHeightRectangle:) triggering blur, close, reactivation,
    // secure input, or same-client web target switch: zero nested insertText:, zero post-blur writes (while active
    // secure-input transition retracts mark cleanly), and clean recovery on both fields.
    for (int mode = 0; mode < 5; ++mode) {
        Document *doc1 = [Document new];
        doc1.text = @"初:";
        Document *doc2 = [Document new];
        doc2.text = @"次:";
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                  ranker:(SmartRanker *)[StubRanker new]
                                                                                learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                   modes:nil
                                                                                  client:(id<IMKTextInput>)doc1];
        simulatedSecureInput = NO;
        [ctl activateServer:doc1];
        __weak QingInputController *weakCtl = ctl;
        __weak Document *weakDoc1 = doc1;
        doc1.onCaretQuery = ^{
            QingInputController *c = weakCtl;
            Document *d1 = weakDoc1;
            if (mode == 0) {
                [c deactivateServer:d1];
            } else if (mode == 1) {
                [c inputControllerWillClose];
            } else if (mode == 2) {
                [c deactivateServer:d1];
                [c activateServer:doc2];
            } else if (mode == 3) {
                simulatedSecureInput = YES;
            } else {
                [c deactivateServer:d1];
                d1.marked = @"网页新焦点";
                [c activateServer:d1];
            }
        };
        doc1.turnMutations = 0;
        assert([ctl handleEvent:keyDownEvent(0, @"n", 0, 1.0) client:doc1]);
        if (mode == 3) {
            // Active same-generation secure-input transition retracts the live mark on doc1:
            assert(doc1.setMarkedCalls == 2 && doc1.insertCalls == 0 && doc1.turnMutations == 2);
            assert(!doc1.marked.length);
        } else {
            // Blur / close / switch / same-client target switch: zero post-invalidation mutations!
            assert(doc1.setMarkedCalls == 1 && doc1.insertCalls == 0 && doc1.turnMutations == 1);
            if (mode == 4) assert([doc1.marked isEqual:@"网页新焦点"]);
        }
        assert([doc1.text isEqual:@"初:"] && !ctl.candidatesVisible);
        assert(!ctl.session.raw.length && !ctl.session.clientMarked);
        simulatedSecureInput = NO;
        if (mode == 2) {
            assert(doc2.setMarkedCalls == 0 && doc2.insertCalls == 0 && !doc2.marked.length);
            controllerType(ctl, doc2, @"dandu ");
            assert([doc2.text isEqual:@"次:单独"] && !doc2.marked.length);
        }
        [ctl activateServer:doc1];
        controllerType(ctl, doc1, @"dandu ");
        assert([doc1.text isEqual:@"初:单独"] && !doc1.marked.length);
    }
    // Full-word commit with no remaining candidates skips caret query altogether.
    {
        Document *cdoc = [Document new];
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                  ranker:(SmartRanker *)[StubRanker new]
                                                                                learning:nil
                                                                                   modes:nil
                                                                                  client:(id<IMKTextInput>)cdoc];
        [ctl activateServer:cdoc];
        controllerType(ctl, cdoc, @"dandu");
        NSUInteger queriesBeforeCommit = cdoc.caretQueryCalls;
        assert(queriesBeforeCommit == 1);
        controllerType(ctl, cdoc, @" ");
        assert([cdoc.text isEqual:@"单独"] && cdoc.caretQueryCalls == queriesBeforeCommit);
    }

    // 3. Same controller: Field B is half-way through typing "dan" when stale events from retired Field A
    // (KeyDown, Shift tap FlagsChanged, commitComposition:, deactivateServer:) arrive late.
    {
        Document *docA = [Document new];
        docA.text = @"A:";
        Document *docB = [Document new];
        docB.text = @"B:";
        InputModes *im = [[InputModes alloc] initWithDefaults:nil];
        im.tapEnabled = YES;
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                  ranker:(SmartRanker *)[StubRanker new]
                                                                                learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                   modes:im
                                                                                  client:(id<IMKTextInput>)docA];
        [ctl activateServer:docA];
        controllerType(ctl, docA, @"ni");
        assert([docA.marked isEqual:@"ni"]);

        // Switch to Field B and type half a word ("dan").
        [ctl activateServer:docB];
        controllerType(ctl, docB, @"dan");
        assert([docB.marked isEqual:@"dan"] && [ctl.session.raw isEqual:@"dan"] && ctl.candidatesVisible);

        // Late KeyDown events from retired Field A must not rebind or clear Field B's pinyin.
        assert(![ctl handleEvent:keyDownEvent(0, @"x", 0, 5.0) client:docA]);
        assert(![ctl handleEvent:keyDownEvent(0, @" ", 0, 5.02) client:docA]);
        assert([docB.marked isEqual:@"dan"] && [ctl.session.raw isEqual:@"dan"]);
        assert([docA.text isEqual:@"A:"]);

        // Late Shift tap (FlagsChanged) from Field A must neither toggle English mode nor touch Field B.
        assert(![ctl handleEvent:flagsEvent(kVK_Shift, NSEventModifierFlagShift, 5.10) client:docA]);
        assert(![ctl handleEvent:flagsEvent(kVK_Shift, 0, 5.15) client:docA]);
        assert(!im.useEnglish && [docB.marked isEqual:@"dan"] && [ctl.session.raw isEqual:@"dan"]);

        // Late commitComposition: and deactivateServer: from Field A must not commit Field B's text into Field A.
        [ctl commitComposition:docA];
        [ctl deactivateServer:docA];
        assert([docA.text isEqual:@"A:"] && docA.insertCalls == 0);
        assert([docB.marked isEqual:@"dan"] && [ctl.session.raw isEqual:@"dan"] && ctl.candidatesVisible);

        // Field B's preedit remains fully editable (Backspace + complete "dandu ").
        docB.turnMutations = 0;
        assert([ctl handleEvent:keyDownEvent(kVK_Delete, @"", 0, 5.30) client:docB]);
        assert([docB.marked isEqual:@"da"] && [ctl.session.raw isEqual:@"da"]);
        controllerType(ctl, docB, @"ndu ");
        assert([docB.text isEqual:@"B:单独"] && !docB.marked.length && [docA.text isEqual:@"A:"]);

        // 3b. Unannounced switch A -> C (first entry into brand-new C without activateServer:C):
        // host focus is now C (`currentClient == docC`); A's candidate is dropped on C's Space, C accepts "shijie ".
        Document *docC = [Document new];
        docC.text = @"C:";
        [ctl activateServer:docA];
        controllerType(ctl, docA, @"nihao");
        assert([docA.marked isEqual:@"nihao"]);
        [ctl setSimulatedFocusedClient:(id<IMKTextInput>)docC];
        assert(![ctl handleEvent:keyDownEvent(0, @" ", 0, 6.0) client:docC]);
        assert([docC.text isEqual:@"C:"]);
        controllerType(ctl, docC, @"sh");
        assert([docC.marked isEqual:@"sh"]);
        assert(![ctl handleEvent:keyDownEvent(0, @"z", 0, 6.2) client:docA]);
        [ctl deactivateServer:docA];
        assert([docC.marked isEqual:@"sh"] && [docA.text isEqual:@"A:"]);
        controllerType(ctl, docC, @"ijie ");
        assert([docC.text isEqual:@"C:世界"] && !docC.marked.length && [docA.text isEqual:@"A:"]);

        // 3c. Unannounced return A -> previously used B (without activateServer:B):
        // host focus returns to B (`currentClient == docB`); B must NOT stay stuck rejecting pinyin,
        // while A's late events remain blocked once focus is on B!
        [ctl activateServer:docA];
        controllerType(ctl, docA, @"nihao");
        assert([docA.marked isEqual:@"nihao"]);
        [ctl setSimulatedFocusedClient:(id<IMKTextInput>)docB];
        assert(![ctl handleEvent:keyDownEvent(0, @" ", 0, 7.0) client:docB]);
        assert([docB.text isEqual:@"B:单独"]);
        controllerType(ctl, docB, @"sh");
        assert([docB.marked isEqual:@"sh"] && [ctl.session.raw isEqual:@"sh"]);
        assert(![ctl handleEvent:keyDownEvent(0, @"q", 0, 7.2) client:docA]);
        [ctl commitComposition:docA];
        [ctl deactivateServer:docA];
        assert([docB.marked isEqual:@"sh"] && [docA.text isEqual:@"A:"]);
        controllerType(ctl, docB, @"ijie ");
        assert([docB.text isEqual:@"B:单独世界"] && !docB.marked.length && [docA.text isEqual:@"A:"]);

        // 3d. Focus already moved to B (`currentClient == docB`, no activateServer:B yet),
        // and A's residual Space, letter, and Shift arrive BEFORE B's first key:
        // A must not commit text, must not learn, and must not toggle English mode; B's first key then works!
        LearnedWords *raceLearn = [[LearnedWords alloc] initWithPath:@":memory:"];
        ctl.session.learning = raceLearn;
        [ctl activateServer:docA];
        controllerType(ctl, docA, @"nihao");
        assert([docA.marked isEqual:@"nihao"]);
        NSUInteger aInsertsBefore = docA.insertCalls;
        NSUInteger aSetMarkedBefore = docA.setMarkedCalls;
        [ctl setSimulatedFocusedClient:(id<IMKTextInput>)docB];
        assert(![ctl handleEvent:keyDownEvent(0, @" ", 0, 8.0) client:docA]);
        assert(![ctl handleEvent:keyDownEvent(0, @"a", 0, 8.02) client:docA]);
        assert(![ctl handleEvent:flagsEvent(kVK_Shift, NSEventModifierFlagShift, 8.05) client:docA]);
        assert(![ctl handleEvent:flagsEvent(kVK_Shift, 0, 8.10) client:docA]);
        assert([docA.text isEqual:@"A:"] && docA.insertCalls == aInsertsBefore && docA.setMarkedCalls == aSetMarkedBefore);
        assert(![raceLearn rank:@[] input:@"nihao"].count && !im.useEnglish);
        controllerType(ctl, docB, @"d");
        assert([docB.marked isEqual:@"d"] && [ctl.session.raw isEqual:@"d"]);
        controllerType(ctl, docB, @"andu ");
        assert([docB.text isEqual:@"B:单独世界单独"] && !docB.marked.length);

        // 3e (M1). Focus temporarily nil (`currentClient == nil`) — verify all three audit cases without any magic time threshold:
        // (i) Fast switch A (still mid-pinyin "nihao") -> B at 100ms, 249ms, 250ms, and 251ms:
        //     B's first key `'s'` ALWAYS enters pinyin preedit (never leaked as English), B can keep typing `'h'` while
        //     focus is still nil, and A's late Space/digit/letter(+20ms & +400ms)/Shift are rejected!
        const NSTimeInterval switchGaps[] = { 0.100, 0.249, 0.250, 0.251 };
        for (size_t gi = 0; gi < sizeof(switchGaps) / sizeof(switchGaps[0]); ++gi) {
            docA.text = @"A:";
            docA.marked = @"";
            docB.text = @"B:";
            docB.marked = @"";
            LearnedWords *m1Learn = [[LearnedWords alloc] initWithPath:@":memory:"];
            ctl.session.learning = m1Learn;
            [ctl activateServer:docA];
            controllerType(ctl, docA, @"nihao");
            assert([docA.marked isEqual:@"nihao"]);
            [ctl setSimulatedFocusedClient:nil];
            gSimEventClock += switchGaps[gi];
            docB.turnMutations = 0;
            assert([ctl handleEvent:keyDownEvent(0, @"s", 0, gSimEventClock) client:docB]);
            assert([docB.marked isEqual:@"s"] && [ctl.session.raw isEqual:@"s"] && ctl.candidatesVisible);
            // B can even type a second letter `'h'` while `currentClient` is STILL transiently nil!
            docB.turnMutations = 0;
            assert([ctl handleEvent:keyDownEvent(0, @"h", 0, gSimEventClock + 0.03) client:docB]);
            assert([docB.marked isEqual:@"sh"] && [ctl.session.raw isEqual:@"sh"]);
            // Displaced A's late Space, digit, letter (+20ms and +400ms), and Shift cannot hijack or wipe B!
            assert(![ctl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.04) client:docA]);
            assert(![ctl handleEvent:keyDownEvent(0, @"1", 0, gSimEventClock + 0.05) client:docA]);
            assert(![ctl handleEvent:keyDownEvent(0, @"x", 0, gSimEventClock + 0.06) client:docA]);
            assert(![ctl handleEvent:keyDownEvent(0, @"x", 0, gSimEventClock + 0.40) client:docA]);
            assert(![ctl handleEvent:flagsEvent(kVK_Shift, NSEventModifierFlagShift, gSimEventClock + 0.07) client:docA]);
            assert(![ctl handleEvent:flagsEvent(kVK_Shift, 0, gSimEventClock + 0.12) client:docA]);
            assert([docB.marked isEqual:@"sh"] && [ctl.session.raw isEqual:@"sh"] && !im.useEnglish);
            assert([docA.text isEqual:@"A:"] && ![m1Learn rank:@[] input:@"nihao"].count);
            [ctl setSimulatedFocusedClient:(id<IMKTextInput>)docB];
            controllerType(ctl, docB, @"ijie ");
            assert([docB.text isEqual:@"B:世界"] && !docB.marked.length && !ctl.session.raw.length);
        }

        // (ii) Ordering B: A ALREADY finished committing ("nihao "), focus drops to nil, B starts typing `'s'` (at 100ms),
        //      focus stays nil, and A sends a late letter `'x'` 20ms, 50ms, AND 400ms after B's `'s'` (plus Space & digit):
        //      displaced A MUST NOT rebind or clear B's pinyin even though A had no active composition when focus left!
        docA.text = @"A:";
        docA.marked = @"";
        docB.text = @"B:";
        docB.marked = @"";
        [ctl activateServer:docA];
        controllerType(ctl, docA, @"nihao ");
        assert([docA.text isEqual:@"A:你好"] && !docA.marked.length && !ctl.session.hasActiveComposition);
        [ctl setSimulatedFocusedClient:nil];
        gSimEventClock += 0.10;
        docB.turnMutations = 0;
        assert([ctl handleEvent:keyDownEvent(0, @"s", 0, gSimEventClock) client:docB]);
        assert([docB.marked isEqual:@"s"] && [ctl.session.raw isEqual:@"s"]);
        assert(![ctl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:docA]);
        assert(![ctl handleEvent:keyDownEvent(0, @"1", 0, gSimEventClock + 0.03) client:docA]);
        assert(![ctl handleEvent:keyDownEvent(0, @"x", 0, gSimEventClock + 0.05) client:docA]);
        assert(![ctl handleEvent:keyDownEvent(0, @"x", 0, gSimEventClock + 0.40) client:docA]); // 400ms late letter on already-committed A!
        assert([docB.marked isEqual:@"s"] && [ctl.session.raw isEqual:@"s"] && [docA.text isEqual:@"A:你好"]);
        [ctl setSimulatedFocusedClient:(id<IMKTextInput>)docB];
        controllerType(ctl, docB, @"hijie ");
        assert([docB.text isEqual:@"B:世界"] && !docB.marked.length);
        // Genuinely returning to A (even while focus is temporarily nil, now that B finished) works on first key!
        [ctl setSimulatedFocusedClient:nil];
        gSimEventClock += 0.10;
        controllerType(ctl, docA, @"d");
        assert([docA.marked isEqual:@"d"] && [ctl.session.raw isEqual:@"d"]);
        [ctl setSimulatedFocusedClient:(id<IMKTextInput>)docA];
        controllerType(ctl, docA, @"andu ");
        assert([docA.text isEqual:@"A:你好单独"] && !docA.marked.length);

        // (iii) Real blur while A is mid-pinyin ("nihao") and B has NOT sent any key yet (`currentClient` drops A -> nil):
        //       compare Space, Digit `'1'`, and Mouse candidate click side-by-side — ALL THREE must hide the candidate panel,
        //       refuse writing into blurred background A, and record zero learning; then verify both direct refocus to A
        //       AND switching to B followed by returning to A!
        for (int trigger = 0; trigger < 3; ++trigger) {
            docA.text = @"A:";
            docA.marked = @"";
            docB.text = @"B:";
            docB.marked = @"";
            LearnedWords *blurLearn = [[LearnedWords alloc] initWithPath:@":memory:"];
            ctl.session.learning = blurLearn;
            [ctl activateServer:docA];
            controllerType(ctl, docA, @"nihao");
            assert([docA.marked isEqual:@"nihao"] && ctl.candidatesVisible);
            NSUInteger aInsertsBeforeBlur = docA.insertCalls;
            [ctl setSimulatedFocusedClient:nil]; // real window blur (A had focus, now nil)
            if (trigger == 0) {
                assert(![ctl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.05) client:docA]);
            } else if (trigger == 1) {
                assert(![ctl handleEvent:keyDownEvent(0, @"1", 0, gSimEventClock + 0.05) client:docA]);
            } else {
                ctl.candidateClickHandler(0);
            }
            gSimEventClock += 0.10;
            // Identical post-blur state across Space, Digit 1, and Mouse click!
            assert(!ctl.candidatesVisible);
            assert([docA.text isEqual:@"A:"] && docA.insertCalls == aInsertsBeforeBlur);
            assert([docA.marked isEqual:@"nihao"] && [ctl.session.raw isEqual:@"nihao"]);
            assert(![blurLearn rank:@[] input:@"nihao"].count);

            if (trigger < 2) {
                // Direct focus restoration to A: first key works cleanly without duplicate or lost preedit!
                [ctl setSimulatedFocusedClient:(id<IMKTextInput>)docA];
                controllerType(ctl, docA, @" ");
                assert([docA.text isEqual:@"A:你好"] && !docA.marked.length && !ctl.session.raw.length);
            } else {
                // Focus instead moves to B (100ms fast entry under nil focus), then returns to A (`"dandu "`):
                docB.turnMutations = 0;
                assert([ctl handleEvent:keyDownEvent(0, @"s", 0, gSimEventClock + 0.10) client:docB]);
                [ctl setSimulatedFocusedClient:(id<IMKTextInput>)docB];
                controllerType(ctl, docB, @"hijie ");
                assert([docB.text isEqual:@"B:世界"] && [docA.text isEqual:@"A:"]);
                [ctl setSimulatedFocusedClient:(id<IMKTextInput>)docA];
                controllerType(ctl, docA, @"dandu ");
                assert([docA.text isEqual:@"A:单独"] && !docA.marked.length && ![blurLearn rank:@[] input:@"nihao"].count);
            }
        }
        // Reset docA.text baseline for subsequent 3e-extra & 3g assertions
        // (iv) M1a & M1b follow-up audit cases:
        //  - M1a host mark preserved vs host cancelled mark vs host moved cursor/inserted text while `currentClient == nil`:
        //    never commits stale candidate to a new position after focus resumes!
        //  - M1a secure input turning ON while `currentClient == nil` on previously focused A purges local state immediately
        //    with zero writes to unavailable A!
        //  - M1a keyboard vs mouse consistency when B started under `currentClient == nil` and never confirmed focus yet!
        //  - M1b focus flicker `nil -> B -> nil` mid-composition (`"s"` -> `"sh"`): A's late `'x'` still cannot wipe B's `"sh"`!
        {
            // M1a-1: Host cancelled mark while `currentClient == nil` (e.g. web editor cancelled composition on Esc/blur),
            // then focus returns to A and user presses Space -> must NOT commit stale "但" from old "dan"!
            docA.text = @"A:";
            docA.marked = @"";
            [ctl activateServer:docA];
            controllerType(ctl, docA, @"dan");
            assert([docA.marked isEqual:@"dan"]);
            [ctl setSimulatedFocusedClient:nil];
            assert(![ctl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.03) client:docA]);
            docA.marked = @""; // host itself cancelled the mark on unhandled Esc
            [ctl setSimulatedFocusedClient:(id<IMKTextInput>)docA];
            controllerType(ctl, docA, @" "); // must NOT commit stale "但" OR leak a stray space!
            assert([docA.text isEqual:@"A:"] && !docA.marked.length);
            controllerType(ctl, docA, @"shijie ");
            assert([docA.text isEqual:@"A:世界"] && !docA.marked.length && !ctl.session.raw.length);

            // M1a-2: Host handled unhandled keys (`controllerType`) shifting text/cursor while `currentClient == nil`,
            // then focus returns to A and user presses Space -> must discard stale "dan" (and retract any shifted orphan mark)
            // instead of committing old candidate at the new cursor position!
            docA.text = @"A:";
            docA.marked = @"";
            [ctl activateServer:docA];
            controllerType(ctl, docA, @"dan");
            assert([docA.marked isEqual:@"dan"]);
            [ctl setSimulatedFocusedClient:nil];
            controllerType(ctl, docA, @"d"); // handleEvent returns NO; host appends 'd' (`docA.text == @"A:d"`, mark shifted 2 -> 3)
            assert([docA.text isEqual:@"A:d"]);
            [ctl setSimulatedFocusedClient:(id<IMKTextInput>)docA];
            controllerType(ctl, docA, @" "); // must NOT commit "但" into "A:d"!
            assert([docA.text isEqual:@"A:d "] && !docA.marked.length && !ctl.session.raw.length);

            // M1a-3: Secure input turns ON while previously focused A has `currentClient == nil`:
            // immediately purges local raw/context/pendingChoices with ZERO writes to unavailable A!
            docA.text = @"A:";
            docA.marked = @"";
            [ctl activateServer:docA];
            controllerType(ctl, docA, @"shijie ");
            assert([ctl.session.context isEqual:@"世界"]);
            controllerType(ctl, docA, @"dan");
            assert([ctl.session.raw isEqual:@"dan"]);
            [ctl setSimulatedFocusedClient:nil];
            simulatedSecureInput = YES;
            docA.turnMutations = 0;
            NSUInteger setMarkedBeforeSec = docA.setMarkedCalls;
            assert(![ctl handleEvent:keyDownEvent(0, @"u", 0, gSimEventClock + 0.03) client:docA]);
            assert(docA.turnMutations == 0 && docA.setMarkedCalls == setMarkedBeforeSec);
            assert(!ctl.session.raw.length && !ctl.session.context.length && !ctl.candidatesVisible);
            simulatedSecureInput = NO;

            // M1a-4: Keyboard vs Mouse consistency when B starts under `currentClient == nil` and has NEVER confirmed focus yet:
            // clicking candidate 0 with the mouse on B works consistently with keyboard Space/digit!
            docA.text = @"A:";
            docA.marked = @"";
            docB.text = @"B:";
            docB.marked = @"";
            [ctl activateServer:docA];
            [ctl setSimulatedFocusedClient:nil];
            docB.turnMutations = 0;
            assert([ctl handleEvent:keyDownEvent(0, @"s", 0, gSimEventClock + 0.05) client:docB]);
            controllerType(ctl, docB, @"hijie");
            assert([docB.marked isEqual:@"shijie"] && ctl.candidatesVisible);
            docB.turnMutations = 0;
            ctl.candidateClickHandler(0);
            assert([docB.text isEqual:@"B:世界"] && !docB.marked.length && !ctl.session.raw.length);

            // M1b: Focus flickers `nil -> B -> nil` while B is mid-composition (`"s"` -> `"sh"`):
            // A's late letter `'x'` arriving during the second `nil` gap MUST NOT wipe B's `"sh"`,
            // B finishes `"ijie "` -> `"世界"` once, and genuinely returning to A afterwards works on first key!
            docA.text = @"A:";
            docA.marked = @"";
            docB.text = @"B:";
            docB.marked = @"";
            [ctl activateServer:docA];
            controllerType(ctl, docA, @"ni");
            [ctl setSimulatedFocusedClient:nil];
            gSimEventClock += 0.05;
            docB.turnMutations = 0;
            assert([ctl handleEvent:keyDownEvent(0, @"s", 0, gSimEventClock) client:docB]);
            assert([docB.marked isEqual:@"s"] && [ctl.session.raw isEqual:@"s"]);
            [ctl setSimulatedFocusedClient:(id<IMKTextInput>)docB];
            docB.turnMutations = 0;
            assert([ctl handleEvent:keyDownEvent(0, @"h", 0, gSimEventClock + 0.03) client:docB]);
            assert([docB.marked isEqual:@"sh"] && [ctl.session.raw isEqual:@"sh"]);
            // Focus transiently drops to nil again while B still has `"sh"`!
            [ctl setSimulatedFocusedClient:nil];
            assert(![ctl handleEvent:keyDownEvent(0, @"x", 0, gSimEventClock + 0.08) client:docA]);
            assert([docB.marked isEqual:@"sh"] && [ctl.session.raw isEqual:@"sh"]);
            [ctl setSimulatedFocusedClient:(id<IMKTextInput>)docB];
            controllerType(ctl, docB, @"ijie ");
            assert([docB.text isEqual:@"B:世界"] && !docB.marked.length);
            // Genuinely returning to A works on the very first key!
            [ctl setSimulatedFocusedClient:(id<IMKTextInput>)docA];
            controllerType(ctl, docA, @"dandu ");
            assert([docA.text isEqual:@"A:单独"] && !docA.marked.length);

            // (v) Audit follow-up 1 (M1a-InitialNoLoc): Initial markedRange unavailable (`omitMarkedRange` throughout
            // typing, `omitMarkedRange` on 1st key only, or throwing on 1st key, for both "dan" and 1-char "d"):
            // verify mark vanished, mark shifted, and mark still intact on focus resume.
            for (int initMode = 0; initMode < 3; ++initMode) {
                for (int singleKey = 0; singleKey <= 1; ++singleKey) {
                    NSString *typed = singleKey ? @"d" : @"dan";
                    for (int resumeState = 0; resumeState < 3; ++resumeState) {
                        Document *initDoc = [Document new];
                        initDoc.text = @"A:";
                        LearnedWords *initLearn = [[LearnedWords alloc] initWithPath:@":memory:"];
                        QingInputController *initCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                      ranker:(SmartRanker *)[StubRanker new]
                                                                                                    learning:initLearn
                                                                                                       modes:nil
                                                                                                      client:(id<IMKTextInput>)initDoc];
                        [initCtl activateServer:initDoc];
                        if (initMode == 0) {
                            initDoc.omitMarkedRange = YES;
                        } else if (initMode == 1) {
                            // Genuinely omit ONLY the 1st markedRange query!
                            initDoc.omitMarkedRangeCount = 1;
                        } else {
                            initDoc.throwNextMarkedRange = YES;
                        }
                        controllerType(initCtl, initDoc, typed);
                        if (initMode == 1 && singleKey) {
                            assert(!initCtl.session.markedClientRangeSupported);
                        } else if (initMode == 1 && !singleKey) {
                            assert(initCtl.session.markedClientRangeSupported);
                        }
                        assert([initDoc.marked isEqual:typed]);
                        NSString *expectedTop = initCtl.session.items.firstObject.text;
                        assert(expectedTop.length > 0);
                        BOOL hadRangeSupportBeforeBlur = initCtl.session.markedClientRangeSupported;

                        [initCtl setSimulatedFocusedClient:nil];
                        assert(![initCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.03) client:initDoc]);
                        if (resumeState == 0) {
                            // Host handled Esc and cancelled mark
                            initDoc.marked = @"";
                        } else if (resumeState == 1) {
                            // Mark shifted to a new offset due to host text mutation while focus was nil
                            initDoc.text = @"A:x";
                        }
                        // On focus resume, host reports markedRange normally
                        initDoc.omitMarkedRange = NO;
                        [initCtl setSimulatedFocusedClient:(id<IMKTextInput>)initDoc];
                        controllerType(initCtl, initDoc, @" ");
                        if (resumeState == 0) {
                            assert(![initLearn rank:@[] input:typed].count);
                            // Empty range on resume is Unknown (cannot distinguish in one turn from multi-query/multi-key empty):
                            // Space refuses blind commit without leaking stray space, and next word recovers cleanly!
                            assert([initDoc.text isEqual:@"A:"] && !initDoc.marked.length);
                            (void)hadRangeSupportBeforeBlur;
                            controllerType(initCtl, initDoc, @"shijie ");
                            assert([initDoc.text isEqual:@"A:世界"] && !initDoc.marked.length && !initCtl.session.raw.length);
                        } else if (resumeState == 1) {
                            assert([initDoc.text isEqual:@"A:x "] && !initDoc.marked.length && !initCtl.session.raw.length);
                            assert(![initLearn rank:@[] input:typed].count);
                            controllerType(initCtl, initDoc, @"shijie ");
                            assert([initDoc.text isEqual:@"A:x 世界"] && !initDoc.marked.length);
                        } else {
                            NSString *wantCommitted = [@"A:" stringByAppendingString:expectedTop];
                            assert([initDoc.text isEqual:wantCommitted] && !initDoc.marked.length && !initCtl.session.raw.length);
                            controllerType(initCtl, initDoc, @"shijie ");
                            assert([initDoc.text isEqual:[wantCommitted stringByAppendingString:@"世界"]] && !initDoc.marked.length);
                        }
                    }
                }
            }

            // (vi) Audit follow-up 2 (M1a-MouseAndSystemCallbacks): Host cancelled mark while focus was nil;
            // test mouse click under nil focus -> Space on resume, late mouse callback first on resume,
            // keyboard key first on resume, commitComposition: first (under nil focus AND after resume),
            // and deactivateServer: first (under nil focus AND after resume), across full & partial-pick preedits!
            for (int partial = 0; partial <= 1; ++partial) {
                for (int order = 0; order < 7; ++order) {
                    Document *cbDoc = [Document new];
                    cbDoc.text = @"A:";
                    LearnedWords *cbLearn = [[LearnedWords alloc] initWithPath:@":memory:"];
                    QingInputController *cbCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                ranker:(SmartRanker *)[StubRanker new]
                                                                                              learning:cbLearn
                                                                                                 modes:nil
                                                                                                client:(id<IMKTextInput>)cbDoc];
                    [cbCtl activateServer:cbDoc];
                    if (partial) {
                        controllerType(cbCtl, cbDoc, @"ni'hao");
                        NSUInteger niIdx = [[cbCtl.session.items valueForKey:@"text"] indexOfObject:@"你"];
                        assert(niIdx != NSNotFound && niIdx < PageSize);
                        cbDoc.turnMutations = 0;
                        cbCtl.candidateClickHandler((NSInteger)niIdx);
                        assert([cbDoc.marked isEqual:@"你hao"]);
                    } else {
                        controllerType(cbCtl, cbDoc, @"dan");
                        assert([cbDoc.marked isEqual:@"dan"]);
                    }
                    void (^savedClick)(NSInteger) = cbCtl.candidateClickHandler;
                    assert(savedClick != nil);

                    [cbCtl setSimulatedFocusedClient:nil];
                    cbDoc.marked = @""; // Host cancelled composition mark while focus was nil

                    if (order == 0) {
                        // Only click candidate while focus is nil -> must arm deferred check so Space on resume does NOT commit old word!
                        cbDoc.turnMutations = 0;
                        savedClick(0);
                        assert(!cbCtl.candidatesVisible && [cbDoc.text isEqual:@"A:"]);
                        [cbCtl setSimulatedFocusedClient:(id<IMKTextInput>)cbDoc];
                        controllerType(cbCtl, cbDoc, @" ");
                        assert([cbDoc.text isEqual:@"A:"] && !cbDoc.marked.length);
                        controllerType(cbCtl, cbDoc, @"shijie ");
                        assert([cbDoc.text isEqual:@"A:世界"] && !cbDoc.marked.length && !cbCtl.session.raw.length);
                    } else if (order == 1) {
                        // Deferred key under nil focus hides panel; stale click callback on hidden panel is ignored
                        // without disarming `_deferredUnderNilFocus`, and subsequent Space upon resume never commits old word!
                        assert(![cbCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.02) client:cbDoc]);
                        [cbCtl setSimulatedFocusedClient:(id<IMKTextInput>)cbDoc];
                        cbDoc.turnMutations = 0;
                        savedClick(0);
                        assert([cbDoc.text isEqual:@"A:"] && !cbDoc.marked.length && !cbCtl.candidatesVisible);
                        controllerType(cbCtl, cbDoc, @" ");
                        assert([cbDoc.text isEqual:@"A:"] && !cbDoc.marked.length);
                        controllerType(cbCtl, cbDoc, @"shijie ");
                        assert([cbDoc.text isEqual:@"A:世界"] && !cbDoc.marked.length && !cbCtl.session.raw.length);
                    } else if (order == 2) {
                        // Only mouse click under nil focus, then letter key arrives FIRST upon focus resume
                        savedClick(0);
                        [cbCtl setSimulatedFocusedClient:(id<IMKTextInput>)cbDoc];
                        controllerType(cbCtl, cbDoc, @"shijie ");
                        assert([cbDoc.text isEqual:@"A:世界"] && !cbDoc.marked.length);
                    } else if (order == 3) {
                        // commitComposition: arrives directly while focus is nil (without any prior key/mouse event)
                        cbDoc.turnMutations = 0;
                        [cbCtl commitComposition:cbDoc];
                        assert([cbDoc.text isEqual:@"A:"] && !cbDoc.marked.length && !cbCtl.session.raw.length);
                    } else if (order == 4) {
                        // Deferred key/click under nil focus, focus resumes, then commitComposition: arrives BEFORE any key
                        savedClick(0);
                        [cbCtl setSimulatedFocusedClient:(id<IMKTextInput>)cbDoc];
                        cbDoc.turnMutations = 0;
                        [cbCtl commitComposition:cbDoc];
                        assert([cbDoc.text isEqual:@"A:"] && !cbDoc.marked.length && !cbCtl.session.raw.length);
                    } else if (order == 5) {
                        // deactivateServer: arrives directly while focus is nil
                        cbDoc.turnMutations = 0;
                        [cbCtl deactivateServer:cbDoc];
                        assert([cbDoc.text isEqual:@"A:"] && !cbDoc.marked.length && !cbCtl.session.raw.length);
                    } else {
                        // Deferred key under nil focus, focus resumes, then deactivateServer: arrives BEFORE any key
                        assert(![cbCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:cbDoc]);
                        [cbCtl setSimulatedFocusedClient:(id<IMKTextInput>)cbDoc];
                        cbDoc.turnMutations = 0;
                        [cbCtl deactivateServer:cbDoc];
                        assert([cbDoc.text isEqual:@"A:"] && !cbDoc.marked.length && !cbCtl.session.raw.length);
                    }
                    assert(![cbLearn rank:@[] input:@"dan"].count);
                    assert(![cbLearn rank:@[] input:@"ni"].count);
                    assert(![cbLearn rank:@[] input:@"hao"].count);
                    assert(![cbLearn rank:@[] input:@"nihao"].count);
                }
            }

            // (vii) Audit follow-up 3 (M1a-SwitchedTargetOwnMark): Same IMKTextInput proxy switches internal edit target A -> B
            // where B already holds its own active mark (different length/pos, different length/same pos, or SAME length & SAME pos!).
            // A's deferred cleanup (Shift tap, unhandled key, Space, commitComposition:, deactivateServer:) MUST NEVER delete or overwrite B's mark!
            for (int bShape = 0; bShape < 3; ++bShape) {
                for (int action = 0; action < 5; ++action) {
                    Document *proxyDoc = [Document new];
                    proxyDoc.text = @"A:";
                    InputModes *swModes = [[InputModes alloc] initWithDefaults:nil];
                    QingInputController *swCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                ranker:(SmartRanker *)[StubRanker new]
                                                                                              learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                 modes:swModes
                                                                                                client:(id<IMKTextInput>)proxyDoc];
                    [swCtl activateServer:proxyDoc];
                    controllerType(swCtl, proxyDoc, @"dan");
                    assert([proxyDoc.marked isEqual:@"dan"]);

                    [swCtl setSimulatedFocusedClient:nil];
                    assert(![swCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:proxyDoc]);
                    // Proxy switches internal editing target to B, which already has its own active mark:
                    NSString *bText = (bShape == 0) ? @"B:头" : @"B:";
                    NSString *bMark = (bShape == 0) ? @"shijie" : ((bShape == 1) ? @"ni" : @"shi");
                    proxyDoc.text = bText;
                    proxyDoc.marked = bMark;
                    NSUInteger setMarkedBefore = proxyDoc.setMarkedCalls;
                    NSUInteger insertBefore = proxyDoc.insertCalls;

                    [swCtl setSimulatedFocusedClient:(id<IMKTextInput>)proxyDoc];
                    proxyDoc.turnMutations = 0;
                    if (action == 0) {
                        // Shift tap (FlagsChanged)
                        gSimEventClock += 0.05;
                        [swCtl handleEvent:flagsEvent(kVK_Shift, NSEventModifierFlagShift, gSimEventClock) client:proxyDoc];
                        gSimEventClock += 0.04;
                        [swCtl handleEvent:flagsEvent(kVK_Shift, 0, gSimEventClock) client:proxyDoc];
                    } else if (action == 1) {
                        // Unhandled navigation key (LeftArrow)
                        assert(![swCtl handleEvent:keyDownEvent(kVK_LeftArrow, @"", 0, gSimEventClock + 0.03) client:proxyDoc]);
                    } else if (action == 2) {
                        // Space key: must NOT commit A's "但" over B's mark, and must NOT clear B's mark!
                        assert(![swCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.03) client:proxyDoc]);
                    } else if (action == 3) {
                        [swCtl commitComposition:proxyDoc];
                    } else {
                        [swCtl deactivateServer:proxyDoc];
                    }
                    assert([proxyDoc.text isEqual:bText]);
                    assert([proxyDoc.marked isEqual:bMark]);
                    assert(proxyDoc.setMarkedCalls == setMarkedBefore && proxyDoc.insertCalls == insertBefore);
                    assert(!swCtl.session.raw.length && !swCtl.session.clientMarked);
                }
            }

            // (viii) Audit follow-up 4 (M4-UnconfirmedFocusLeft): B starts typing while `currentClient == nil` (`!_boundClientHadFocus`).
            // Contrast "B still actively editing" vs "B already left editing (mark cleared without deactivateServer:) while B object stays alive"
            // across lateRanking, mouse click, Space (under nil focus & upon focus confirm), and learning!
            for (int bLeft = 0; bLeft <= 1; ++bLeft) {
                for (int op = 0; op < 4; ++op) {
                    Document *uDocA = [Document new];
                    uDocA.text = @"A:";
                    Document *uDocB = [Document new];
                    uDocB.text = @"B:";
                    LearnedWords *uLearn = [[LearnedWords alloc] initWithPath:@":memory:"];
                    QingInputController *uCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                               ranker:(SmartRanker *)[StubRanker new]
                                                                                             learning:uLearn
                                                                                                modes:nil
                                                                                               client:(id<IMKTextInput>)uDocA];
                    [uCtl activateServer:uDocA];
                    [uCtl setSimulatedFocusedClient:nil];
                    uDocB.turnMutations = 0;
                    assert([uCtl handleEvent:keyDownEvent(0, @"s", 0, gSimEventClock + 0.05) client:uDocB]);
                    controllerType(uCtl, uDocB, @"hijie");
                    assert([uDocB.marked isEqual:@"shijie"] && uCtl.candidatesVisible);
                    void (^bClick)(NSInteger) = uCtl.candidateClickHandler;
                    assert(bClick != nil);

                    if (bLeft) {
                        // B left editing without deactivateServer:, while uDocB stays strongly retained & alive!
                        uDocB.marked = @"";
                    }
                    uDocB.turnMutations = 0;
                    if (op == 0) {
                        // Late ranking callback under unconfirmed focus (`currentClient == nil`):
                        // dropped WITHOUT out-of-band host IPC, leaving B's active preedit editable!
                        NSUInteger callsBeforeLate = uDocB.markedRangeCalls;
                        __block BOOL lateApplied = NO;
                        uCtl.session.refreshCandidates(^{ lateApplied = YES; });
                        assert(!lateApplied && uDocB.markedRangeCalls == callsBeforeLate);
                        assert(uCtl.candidatesVisible && [uCtl.session.raw isEqual:@"shijie"]);
                        if (!bLeft) {
                            // Original pinyin remains editable after lateRanking was dropped!
                            assert([uCtl handleEvent:keyDownEvent(kVK_Delete, @"", 0, gSimEventClock + 0.04) client:uDocB]);
                            assert([uDocB.marked isEqual:@"shiji"]);
                            controllerType(uCtl, uDocB, @"e ");
                            assert([uDocB.text isEqual:@"B:世界"] && !uDocB.marked.length);
                        } else {
                            // Empty range is treated as unconfirmed: Space pauses without committing stale "世界" or learning,
                            // and Esc / next word recovers cleanly!
                            BOOL handled = [uCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.04) client:uDocB];
                            assert(handled && [uDocB.text isEqual:@"B:"] && uDocB.insertCalls == 0);
                            assert(![uLearn rank:@[] input:@"shijie"].count);
                            assert([uCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.06) client:uDocB]);
                            assert(!uCtl.candidatesVisible && !uCtl.session.raw.length);
                        }
                    } else if (op == 1) {
                        // Mouse candidate click
                        bClick(0);
                        if (!bLeft) {
                            assert([uDocB.text isEqual:@"B:世界"] && !uDocB.marked.length);
                            assert([uLearn rank:@[] input:@"shijie"].count == 1);
                        } else {
                            assert([uDocB.text isEqual:@"B:"] && uDocB.insertCalls == 0);
                            assert(![uLearn rank:@[] input:@"shijie"].count);
                            assert([uCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.05) client:uDocB]);
                            assert(!uCtl.candidatesVisible && !uCtl.session.raw.length);
                        }
                    } else if (op == 2) {
                        // Space while focus is still nil
                        BOOL handled = [uCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.05) client:uDocB];
                        if (!bLeft) {
                            assert(handled && [uDocB.text isEqual:@"B:世界"] && !uDocB.marked.length);
                            assert([uLearn rank:@[] input:@"shijie"].count == 1);
                        } else {
                            assert(handled && [uDocB.text isEqual:@"B:"] && uDocB.insertCalls == 0);
                            assert(![uLearn rank:@[] input:@"shijie"].count);
                            assert([uCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.07) client:uDocB]);
                            assert(!uCtl.candidatesVisible && !uCtl.session.raw.length);
                        }
                    } else {
                        // Space right as focus confirms to uDocB
                        [uCtl setSimulatedFocusedClient:(id<IMKTextInput>)uDocB];
                        BOOL handled = [uCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.05) client:uDocB];
                        if (!bLeft) {
                            assert(handled && [uDocB.text isEqual:@"B:世界"] && !uDocB.marked.length);
                            assert([uLearn rank:@[] input:@"shijie"].count == 1);
                        } else {
                            assert(handled && [uDocB.text isEqual:@"B:"] && uDocB.insertCalls == 0);
                            assert(![uLearn rank:@[] input:@"shijie"].count);
                            controllerType(uCtl, uDocB, @"nihao ");
                            assert([uDocB.text isEqual:@"B:你好"] && !uDocB.marked.length && !uCtl.session.raw.length);
                        }
                    }
                }
            }

            // (ix) Audit M1 Three-State Recovery Matrix:
            // Profile 0: Single transient failure (`throwMarkedRangeCount = 1`)
            // Profile 1: Repeated query failures (`throwMarkedRangeCount = 99`)
            // Profile 2: Host NEVER reports markedRange (`omitMarkedRange = YES` permanently, including AFTER focus resume — LLDB case!)
            // Verify Space, Digit 1, Mouse click, Backspace, Esc, and Next Word ("shijie "):
            // - Never blindly commits unconfirmed "dan", never leaks stray space/digit while mark is active,
            //   and NEVER leaves behind orphaned "dan" on the host that QingPin can no longer manage!
            for (int profile = 0; profile < 3; ++profile) {
                for (int act = 0; act < 6; ++act) {
                    Document *mDoc = [Document new];
                    mDoc.text = @"A:";
                    if (profile == 2) mDoc.omitMarkedRange = YES; // stays YES permanently!
                    LearnedWords *mLearn = [[LearnedWords alloc] initWithPath:@":memory:"];
                    QingInputController *mCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                               ranker:(SmartRanker *)[StubRanker new]
                                                                                             learning:mLearn
                                                                                                modes:nil
                                                                                               client:(id<IMKTextInput>)mDoc];
                    [mCtl activateServer:mDoc];
                    controllerType(mCtl, mDoc, @"dan");
                    assert([mDoc.marked isEqual:@"dan"]);
                    NSString *wantDan = mCtl.session.items.firstObject.text;

                    [mCtl setSimulatedFocusedClient:nil];
                    assert(![mCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.03) client:mDoc]);
                    // Host retains mark "dan"; focus returns to mDoc (profile == 2 keeps omitMarkedRange == YES!)
                    if (profile == 0) mDoc.throwMarkedRangeCount = 1;
                    else if (profile == 1) mDoc.throwMarkedRangeCount = 99;
                    [mCtl setSimulatedFocusedClient:(id<IMKTextInput>)mDoc];

                    if (act == 0) {
                        // Space
                        controllerType(mCtl, mDoc, @" ");
                        assert([mDoc.text isEqual:@"A:"] && mDoc.insertCalls == 0 && [mDoc.marked isEqual:@"dan"]);
                        assert([mCtl.session.raw isEqual:@"dan"]); // still managed, NOT orphaned!
                        if (profile == 0) {
                            // Transient failure recovered on 2nd Space -> commits "但"!
                            controllerType(mCtl, mDoc, @" ");
                            assert([mDoc.text isEqual:[@"A:" stringByAppendingString:wantDan]] && !mDoc.marked.length);
                        } else {
                            // Persistent Unknown: Esc or next word recovers cleanly with zero orphan "dan"!
                            controllerType(mCtl, mDoc, @"shijie ");
                            assert([mDoc.text isEqual:@"A:世界"] && !mDoc.marked.length && !mCtl.session.raw.length);
                        }
                    } else if (act == 1) {
                        // Digit 1
                        controllerType(mCtl, mDoc, @"1");
                        assert([mDoc.text isEqual:@"A:"] && mDoc.insertCalls == 0 && [mDoc.marked isEqual:@"dan"]);
                        if (profile == 0) {
                            controllerType(mCtl, mDoc, @"1");
                            assert([mDoc.text isEqual:[@"A:" stringByAppendingString:wantDan]] && !mDoc.marked.length);
                        } else {
                            assert([mCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.03) client:mDoc]);
                            assert([mDoc.text isEqual:@"A:"] && !mDoc.marked.length && !mCtl.session.raw.length);
                        }
                    } else if (act == 2) {
                        // First press Space (arms candidate window on resume), then Mouse click
                        controllerType(mCtl, mDoc, @" ");
                        assert(mCtl.candidatesVisible && mCtl.candidateClickHandler != nil);
                        mDoc.turnMutations = 0;
                        mCtl.candidateClickHandler(0);
                        if (profile == 0) {
                            // Space consumed the 1st failure, so Mouse click #2 succeeds!
                            assert([mDoc.text isEqual:[@"A:" stringByAppendingString:wantDan]] && !mDoc.marked.length);
                        } else {
                            assert([mDoc.text isEqual:@"A:"] && mDoc.insertCalls == 0 && [mDoc.marked isEqual:@"dan"]);
                            assert([mCtl handleEvent:keyDownEvent(kVK_Delete, @"", 0, gSimEventClock + 0.03) client:mDoc]);
                            assert([mDoc.text isEqual:@"A:"] && !mDoc.marked.length && !mCtl.session.raw.length);
                        }
                    } else if (act == 3) {
                        // Backspace
                        mDoc.turnMutations = 0;
                        assert([mCtl handleEvent:keyDownEvent(kVK_Delete, @"", 0, gSimEventClock + 0.03) client:mDoc]);
                        assert([mDoc.text isEqual:@"A:"] && !mDoc.marked.length && !mCtl.session.raw.length);
                        controllerType(mCtl, mDoc, @"shijie ");
                        assert([mDoc.text isEqual:@"A:世界"] && !mDoc.marked.length);
                    } else if (act == 4) {
                        // Esc
                        mDoc.turnMutations = 0;
                        assert([mCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.03) client:mDoc]);
                        assert([mDoc.text isEqual:@"A:"] && !mDoc.marked.length && !mCtl.session.raw.length);
                        controllerType(mCtl, mDoc, @"shijie ");
                        assert([mDoc.text isEqual:@"A:世界"] && !mDoc.marked.length);
                    } else {
                        // Direct Next Word ("shijie ", and also test same starting letter "dandu ")
                        controllerType(mCtl, mDoc, @"dandu ");
                        assert([mDoc.text isEqual:@"A:单独"] && !mDoc.marked.length && !mCtl.session.raw.length);
                    }
                }
            }

            // (x) Audit M2-1: Generation change mid-query inside finishIn: (`commitComposition:`, `deactivateServer:`,
            // and `changeLanguage:`) across `onMarkedRangeQuery` and `onAttributedSubstringQuery`:
            // immediately aborts stale write/retract so neither old nor newly activated session is mutated!
            for (int finishEntry = 0; finishEntry < 3; ++finishEntry) {
                for (int whichHook = 0; whichHook <= 1; ++whichHook) {
                    for (int transition = 0; transition < 3; ++transition) {
                        Document *fDocA = [Document new];
                        fDocA.text = @"A:";
                        Document *fDocB = [Document new];
                        fDocB.text = @"B:";
                        InputModes *fModes = [[InputModes alloc] initWithDefaults:nil];
                        QingInputController *fCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                   ranker:(SmartRanker *)[StubRanker new]
                                                                                                 learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                    modes:fModes
                                                                                                   client:(id<IMKTextInput>)fDocA];
                        [fCtl activateServer:fDocA];
                        controllerType(fCtl, fDocA, @"dan");
                        assert([fDocA.marked isEqual:@"dan"]);
                        [fCtl setSimulatedFocusedClient:nil];
                        NSUInteger aSetBefore = fDocA.setMarkedCalls;
                        NSUInteger aInsBefore = fDocA.insertCalls;

                        __weak QingInputController *weakFCtl = fCtl;
                        __weak Document *weakFDocA = fDocA;
                        void (^switchBlock)(void) = ^{
                            QingInputController *c = weakFCtl;
                            Document *da = weakFDocA;
                            if (transition == 0) {
                                [c activateServer:fDocB];
                            } else if (transition == 1) {
                                // Same proxy switches to new internal target holding its own mark
                                da.marked = @"新选区";
                                [c activateServer:da];
                            } else {
                                [c inputControllerWillClose];
                            }
                        };
                        if (whichHook == 0) fDocA.onMarkedRangeQuery = switchBlock;
                        else fDocA.onAttributedSubstringQuery = switchBlock;

                        fDocA.turnMutations = 0;
                        if (finishEntry == 0) {
                            [fCtl commitComposition:fDocA];
                        } else if (finishEntry == 1) {
                            [fCtl deactivateServer:fDocA];
                        } else {
                            [fCtl performSelector:@selector(changeLanguageForClient:) withObject:fDocA];
                        }
                        assert(fDocA.insertCalls == aInsBefore && fDocA.setMarkedCalls == aSetBefore);
                        assert(fDocB.insertCalls == 0 && fDocB.setMarkedCalls == 0);
                        if (whichHook == 0) assert(fDocA.attributedSubstringCalls == 0);
                        if (transition == 1) assert([fDocA.marked isEqual:@"新选区"]);
                    }
                }
            }

            // (xi) Audit M2-2: Same proxy switches from A ("dan" at {2,3}) to B ("shi" at {2,3}) when
            // attributedSubstringFromRange: is unsupported, returns nil, throws, or returns "shi":
            // A must NEVER commit "但"/"dan" or clear/replace B's "shi" across system callbacks, Shift,
            // LeftArrow, Space, Esc, Backspace, Letter, or sequential combinations!
            for (int subMode = 0; subMode < 4; ++subMode) {
                for (int op = 0; op < 9; ++op) {
                    Document *backing = [Document new];
                    backing.text = @"A:";
                    NoSubstringClientProxy *noSubProxy = [NoSubstringClientProxy new];
                    noSubProxy.target = backing;
                    id clientObj = (subMode == 0) ? (id)noSubProxy : (id)backing;
                    QingInputController *pCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                               ranker:(SmartRanker *)[StubRanker new]
                                                                                             learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                modes:nil
                                                                                               client:(id<IMKTextInput>)clientObj];
                    [pCtl activateServer:clientObj];
                    for (NSUInteger i = 0; i < 3; ++i) {
                        backing.turnMutations = 0;
                        NSString *ch = [@"dan" substringWithRange:NSMakeRange(i, 1)];
                        assert([pCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:clientObj]);
                    }
                    assert([backing.marked isEqual:@"dan"]);
                    [pCtl setSimulatedFocusedClient:nil];
                    assert(![pCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:clientObj]);

                    // Switch internal target on same proxy to B ("B:", mark "shi" — identical {2, 3} range!)
                    backing.text = @"B:";
                    backing.marked = @"shi";
                    if (subMode == 1) backing.nilAttributedSubstringCount = 99;
                    else if (subMode == 2) backing.throwAttributedSubstringCount = 99;

                    NSUInteger setBefore = backing.setMarkedCalls;
                    NSUInteger insBefore = backing.insertCalls;
                    [pCtl setSimulatedFocusedClient:(id<IMKTextInput>)clientObj];
                    backing.turnMutations = 0;
                    if (op == 0) {
                        [pCtl commitComposition:clientObj];
                    } else if (op == 1) {
                        [pCtl deactivateServer:clientObj];
                    } else if (op == 2) {
                        [pCtl handleEvent:flagsEvent(kVK_Shift, NSEventModifierFlagShift, gSimEventClock + 0.03) client:clientObj];
                        [pCtl handleEvent:flagsEvent(kVK_Shift, 0, gSimEventClock + 0.06) client:clientObj];
                    } else if (op == 3) {
                        [pCtl handleEvent:keyDownEvent(kVK_LeftArrow, @"", 0, gSimEventClock + 0.03) client:clientObj];
                    } else if (op == 4) {
                        [pCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.03) client:clientObj];
                    } else if (op == 5) {
                        assert(![pCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.03) client:clientObj]);
                    } else if (op == 6) {
                        assert(![pCtl handleEvent:keyDownEvent(kVK_Delete, @"", 0, gSimEventClock + 0.03) client:clientObj]);
                    } else if (op == 7) {
                        assert(![pCtl handleEvent:keyDownEvent(0, @"x", 0, gSimEventClock + 0.03) client:clientObj]);
                    } else {
                        // Sequential Space -> Esc -> Backspace -> Letters while B owns "shi"
                        [pCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:clientObj];
                        assert(![pCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.04) client:clientObj]);
                        assert(![pCtl handleEvent:keyDownEvent(kVK_Delete, @"", 0, gSimEventClock + 0.06) client:clientObj]);
                        assert(![pCtl handleEvent:keyDownEvent(0, @"x", 0, gSimEventClock + 0.08) client:clientObj]);
                        assert(![pCtl handleEvent:keyDownEvent(0, @"y", 0, gSimEventClock + 0.10) client:clientObj]);
                    }
                    assert([backing.text isEqual:@"B:"] && [backing.marked isEqual:@"shi"]);
                    assert(backing.setMarkedCalls == setBefore && backing.insertCalls == insBefore);
                    if (op == 8) {
                        // Once B finishes its own mark, normal typing in B resumes cleanly!
                        backing.marked = @"";
                        backing.nilAttributedSubstringCount = 0;
                        backing.throwAttributedSubstringCount = 0;
                        for (NSString *ch in @[@"n", @"i", @"h", @"a", @"o", @" "]) {
                            backing.turnMutations = 0;
                            assert([pCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:clientObj]);
                        }
                        assert([backing.text isEqual:@"B:你好"] && !backing.marked.length);
                    }
                }
            }

            // (xii) Audit M2-3: Secure input or target switch occurring during `markedRange` MUST immediately stop
            // before issuing `attributedSubstringFromRange:` (`attributedSubstringCalls == 0`) and never wipe a new target!
            for (int secOrSwitch = 0; secOrSwitch < 2; ++secOrSwitch) {
                Document *sDocA = [Document new];
                sDocA.text = @"A:";
                Document *sDocB = [Document new];
                sDocB.text = @"B:";
                sDocB.marked = @"shi";
                QingInputController *sCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                           ranker:(SmartRanker *)[StubRanker new]
                                                                                         learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                            modes:nil
                                                                                           client:(id<IMKTextInput>)sDocA];
                simulatedSecureInput = NO;
                [sCtl activateServer:sDocA];
                controllerType(sCtl, sDocA, @"dan");
                [sCtl setSimulatedFocusedClient:nil];
                assert(![sCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:sDocA]);
                [sCtl setSimulatedFocusedClient:(id<IMKTextInput>)sDocA];
                sDocA.attributedSubstringCalls = 0;
                __weak QingInputController *weakSCtl = sCtl;
                sDocA.onMarkedRangeQuery = ^{
                    if (secOrSwitch == 0) {
                        simulatedSecureInput = YES;
                    } else {
                        [weakSCtl activateServer:sDocB];
                    }
                };
                sDocA.turnMutations = 0;
                assert(![sCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.04) client:sDocA]);
                assert(sDocA.attributedSubstringCalls == 0);
                if (secOrSwitch == 0) {
                    assert(!sDocA.marked.length && !sCtl.session.raw.length);
                    simulatedSecureInput = NO;
                } else {
                    assert([sDocB.marked isEqual:@"shi"] && sDocB.setMarkedCalls == 0);
                }
            }

            // (xiii) Audit M4 Three-Group Comparison (No Ranker vs Sync Ranker vs Dropped Late Ranking) under unconfirmed focus
            // even when `omitMarkedRange = YES`: lateRanking makes 0 host IPC calls and preserves editable pinyin!
            for (int rGroup = 0; rGroup < 3; ++rGroup) {
                Document *m4DocA = [Document new];
                m4DocA.text = @"A:";
                Document *m4DocB = [Document new];
                m4DocB.text = @"B:";
                m4DocB.omitMarkedRange = YES;
                StubRanker *m4Ranker = [StubRanker new];
                m4Ranker.enabled = (rGroup != 0);
                QingInputController *m4Ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                            ranker:(SmartRanker *)m4Ranker
                                                                                          learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                             modes:nil
                                                                                            client:(id<IMKTextInput>)m4DocA];
                [m4Ctl activateServer:m4DocA];
                [m4Ctl setSimulatedFocusedClient:nil];
                assert([m4Ctl handleEvent:keyDownEvent(0, @"s", 0, gSimEventClock + 0.03) client:m4DocB]);
                m4DocB.omitMarkedRange = NO; // allow active mark inspection on keystrokes while lateRanking stays 0-IPC
                controllerType(m4Ctl, m4DocB, @"hijie");
                assert([m4DocB.marked isEqual:@"shijie"] && m4Ctl.candidatesVisible);
                if (rGroup == 2) {
                    m4DocB.omitMarkedRange = YES; // even if range is unavailable when lateRanking fires, pinyin is NOT wiped!
                    NSUInteger mrBefore = m4DocB.markedRangeCalls;
                    __block BOOL lateRan = NO;
                    m4Ctl.session.refreshCandidates(^{ lateRan = YES; });
                    assert(!lateRan && m4DocB.markedRangeCalls == mrBefore);
                    assert([m4Ctl.session.raw isEqual:@"shijie"] && [m4DocB.marked isEqual:@"shijie"]);
                    m4DocB.omitMarkedRange = NO;
                }
                controllerType(m4Ctl, m4DocB, @" ");
                assert([m4DocB.text isEqual:@"B:世界"] && !m4DocB.marked.length);
            }

            // (xiv) Audit M1 Continuous Multi-Key Unconfirmed Focus × Range Matrix:
            // Independently schedule focus confirmation (`focusStage`: 0 = 2nd key 'h', 1 = mid-word 4th key 'j',
            // 2 = before selection, 3 = never) and markedRange availability (`rangeStage`: 0 = 2nd key, 1 = mid-word,
            // 2 = before selection, 3 = never), across ranker OFF (LLDB case) & ON, and Space / Digit 1 / Mouse click.
            // Verify host mark, session raw, candidates, and document text on EVERY keystroke: continuous typing in B
            // must NEVER overwrite previous letters ("shijie" -> "e"), never write to A, and recover or cancel cleanly!
            NSString *shijieWord = @"shijie";
            for (int rkOn = 0; rkOn <= 1; ++rkOn) {
                for (int focusStage = 0; focusStage < 4; ++focusStage) {
                    for (int rangeStage = 0; rangeStage < 4; ++rangeStage) {
                        for (int selKind = 0; selKind < 3; ++selKind) {
                            Document *cDocA = [Document new];
                            cDocA.text = @"A:";
                            Document *cDocB = [Document new];
                            cDocB.text = @"B:";
                            cDocB.omitMarkedRange = YES;
                            StubRanker *cRanker = [StubRanker new];
                            cRanker.enabled = (rkOn != 0);
                            QingInputController *cCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                       ranker:(SmartRanker *)cRanker
                                                                                                     learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                        modes:nil
                                                                                                       client:(id<IMKTextInput>)cDocA];
                            [cCtl activateServer:cDocA];
                            [cCtl setSimulatedFocusedClient:nil];

                            for (NSUInteger idx = 0; idx < shijieWord.length; ++idx) {
                                if ((idx == 1 && focusStage == 0) || (idx == 3 && focusStage == 1)) {
                                    [cCtl setSimulatedFocusedClient:(id<IMKTextInput>)cDocB];
                                }
                                if ((idx == 1 && rangeStage == 0) || (idx == 3 && rangeStage == 1)) {
                                    cDocB.omitMarkedRange = NO;
                                }
                                if (idx == 2 && focusStage != 0) {
                                    // Interleaved stale keys from displaced A must never affect A or B!
                                    assert(![cCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.01) client:cDocA]);
                                    assert(![cCtl handleEvent:keyDownEvent(0, @"z", 0, gSimEventClock + 0.02) client:cDocA]);
                                    assert([cDocA.text isEqual:@"A:"] && !cDocA.marked.length && cDocA.insertCalls == 0);
                                }
                                NSString *letter = [shijieWord substringWithRange:NSMakeRange(idx, 1)];
                                NSString *expectPrefix = [shijieWord substringToIndex:idx + 1];
                                cDocB.turnMutations = 0;
                                gSimEventClock += 0.02;
                                assert([cCtl handleEvent:keyDownEvent(0, letter, 0, gSimEventClock) client:cDocB]);
                                assert([cDocB.marked isEqual:expectPrefix]);
                                assert([cCtl.session.raw isEqual:expectPrefix]);
                                assert(cCtl.session.items.count > 0 && cCtl.candidatesVisible);
                                assert([cDocB.text isEqual:@"B:"] && cDocB.insertCalls == 0);
                            }
                            assert(cDocB.setMarkedCalls == 6);
                            assert([cCtl.session.items.firstObject.text isEqual:@"世界"]);

                            if (focusStage == 2) [cCtl setSimulatedFocusedClient:(id<IMKTextInput>)cDocB];
                            if (rangeStage == 2) cDocB.omitMarkedRange = NO;

                            cDocB.turnMutations = 0;
                            gSimEventClock += 0.03;
                            if (selKind == 0) {
                                assert([cCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock) client:cDocB]);
                            } else if (selKind == 1) {
                                assert([cCtl handleEvent:keyDownEvent(0, @"1", 0, gSimEventClock) client:cDocB]);
                            } else {
                                assert(cCtl.candidateClickHandler != nil);
                                cCtl.candidateClickHandler(0);
                            }

                            if (focusStage < 3 || rangeStage < 3) {
                                assert([cDocB.text isEqual:@"B:世界"] && !cDocB.marked.length && cDocB.insertCalls == 1);
                                assert(!cCtl.session.raw.length && [cDocA.text isEqual:@"A:"] && cDocA.insertCalls == 0);
                                controllerType(cCtl, cDocB, @"nihao ");
                                assert([cDocB.text isEqual:@"B:世界你好"] && !cDocB.marked.length);
                            } else {
                                // Both focus and markedRange stayed unavailable: intact "shijie" (NOT "e"), 0 blind commits!
                                assert([cDocB.text isEqual:@"B:"] && cDocB.insertCalls == 0);
                                assert([cDocB.marked isEqual:@"shijie"] && [cCtl.session.raw isEqual:@"shijie"]);
                                assert([cDocA.text isEqual:@"A:"] && cDocA.insertCalls == 0);

                                if (selKind == 0) {
                                    // Delayed recovery (range OR focus) continues the intact "shijie" and commits once!
                                    if (rkOn == 0) cDocB.omitMarkedRange = NO;
                                    else [cCtl setSimulatedFocusedClient:(id<IMKTextInput>)cDocB];
                                    controllerType(cCtl, cDocB, @" ");
                                    assert([cDocB.text isEqual:@"B:世界"] && !cDocB.marked.length && cDocB.insertCalls == 1);
                                    controllerType(cCtl, cDocB, @"nihao ");
                                    assert([cDocB.text isEqual:@"B:世界你好"] && !cDocB.marked.length);
                                } else if (selKind == 1) {
                                    // Explicit Esc cancel while still permanently unconfirmed, then type next word cleanly
                                    cDocB.turnMutations = 0;
                                    assert([cCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.02) client:cDocB]);
                                    assert(!cDocB.marked.length && !cCtl.session.raw.length && [cDocB.text isEqual:@"B:"]);
                                    controllerType(cCtl, cDocB, @"dandu");
                                    assert([cDocB.marked isEqual:@"dandu"] && [cCtl.session.raw isEqual:@"dandu"]);
                                    [cCtl setSimulatedFocusedClient:(id<IMKTextInput>)cDocB];
                                    controllerType(cCtl, cDocB, @" ");
                                    assert([cDocB.text isEqual:@"B:单独"] && !cDocB.marked.length);
                                } else {
                                    // Step-by-step Backspace edits "shijie" -> "shiji" -> ... -> "" cleanly while unconfirmed
                                    for (NSInteger rem = 5; rem >= 0; --rem) {
                                        cDocB.turnMutations = 0;
                                        assert([cCtl handleEvent:keyDownEvent(kVK_Delete, @"", 0, gSimEventClock + 0.02) client:cDocB]);
                                        NSString *wantRem = [shijieWord substringToIndex:(NSUInteger)rem];
                                        assert([cDocB.marked isEqual:wantRem] && [cCtl.session.raw isEqual:wantRem]);
                                    }
                                    cDocB.omitMarkedRange = NO;
                                    controllerType(cCtl, cDocB, @"dandu ");
                                    assert([cDocB.text isEqual:@"B:单独"] && !cDocB.marked.length);
                                }
                            }
                        }
                    }
                }
            }

            // (xv) Audit M1 Five-Condition Empty/Exception/Cancel Matrix on Resume:
            // 0 = empty range once (`omitMarkedRangeCount = 1`)
            // 1 = empty range twice in the SAME key (`omitMarkedRangeCount = 2` — LLDB reproduction!)
            // 2 = empty range across MULTIPLE keys (`omitMarkedRange = YES` across Space, Digit 1, Mouse, ';', then recover / Esc / Backspace)
            // 3 = throwing `markedRange` (`throwMarkedRangeCount = 2`)
            // 4 = host genuinely cancelled (`marked = @""`, testing both direct next word and explicit Esc cancel)
            for (int cond = 0; cond < 5; ++cond) {
                int subLim = (cond == 2) ? 3 : ((cond == 4) ? 2 : 1);
                for (int sub = 0; sub < subLim; ++sub) {
                    Document *tDoc = [Document new];
                    tDoc.text = @"A:";
                    LearnedWords *tLearn = [[LearnedWords alloc] initWithPath:@":memory:"];
                    QingInputController *tCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                               ranker:(SmartRanker *)[StubRanker new]
                                                                                             learning:tLearn
                                                                                                modes:nil
                                                                                               client:(id<IMKTextInput>)tDoc];
                    [tCtl activateServer:tDoc];
                    controllerType(tCtl, tDoc, @"dan");
                    assert(tCtl.session.markedClientRangeSupported && [tDoc.marked isEqual:@"dan"]);
                    NSString *wantDan = tCtl.session.items.firstObject.text;

                    [tCtl setSimulatedFocusedClient:nil];
                    assert(![tCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:tDoc]);
                    if (cond == 0) {
                        tDoc.omitMarkedRangeCount = 1;
                    } else if (cond == 1) {
                        tDoc.omitMarkedRangeCount = 2;
                    } else if (cond == 2) {
                        tDoc.omitMarkedRange = YES;
                    } else if (cond == 3) {
                        tDoc.throwMarkedRangeCount = 2;
                    } else {
                        tDoc.marked = @"";
                    }
                    [tCtl setSimulatedFocusedClient:(id<IMKTextInput>)tDoc];
                    controllerType(tCtl, tDoc, @" ");
                    if (cond == 0) {
                        assert([tDoc.text isEqual:[@"A:" stringByAppendingString:wantDan]] && !tDoc.marked.length && !tCtl.session.raw.length);
                        controllerType(tCtl, tDoc, @"shijie ");
                        assert([tDoc.text isEqual:[[@"A:" stringByAppendingString:wantDan] stringByAppendingString:@"世界"]]);
                    } else if (cond == 1 || cond == 3) {
                        // NEVER leaks a stray space into "A: " or wipes local "dan"!
                        assert([tDoc.text isEqual:@"A:"] && tDoc.insertCalls == 0);
                        assert([tDoc.marked isEqual:@"dan"] && [tCtl.session.raw isEqual:@"dan"]);
                        controllerType(tCtl, tDoc, @" ");
                        if (cond == 3) {
                            // 2nd throw consumed on 2nd Space; 3rd Space recovers and commits once with 0 extra spaces!
                            assert([tDoc.text isEqual:@"A:"] && [tDoc.marked isEqual:@"dan"] && [tCtl.session.raw isEqual:@"dan"]);
                            controllerType(tCtl, tDoc, @" ");
                        }
                        assert([tDoc.text isEqual:[@"A:" stringByAppendingString:wantDan]] && !tDoc.marked.length && !tCtl.session.raw.length);
                        controllerType(tCtl, tDoc, @"shijie ");
                        assert([tDoc.text isEqual:[[@"A:" stringByAppendingString:wantDan] stringByAppendingString:@"世界"]]);
                    } else if (cond == 2) {
                        // Across multiple keys (Space -> Digit 1 -> Mouse click -> ';'): all pause with 0 extra spaces!
                        controllerType(tCtl, tDoc, @"1;");
                        if (tCtl.candidateClickHandler) tCtl.candidateClickHandler(0);
                        assert([tDoc.text isEqual:@"A:"] && tDoc.insertCalls == 0);
                        assert([tDoc.marked isEqual:@"dan"] && [tCtl.session.raw isEqual:@"dan"]);
                        if (sub == 0) {
                            tDoc.omitMarkedRange = NO;
                            controllerType(tCtl, tDoc, @" ");
                            assert([tDoc.text isEqual:[@"A:" stringByAppendingString:wantDan]] && !tDoc.marked.length && !tCtl.session.raw.length);
                            controllerType(tCtl, tDoc, @"shijie ");
                            assert([tDoc.text isEqual:[[@"A:" stringByAppendingString:wantDan] stringByAppendingString:@"世界"]]);
                        } else {
                            NSUInteger cancelKey = (sub == 1) ? kVK_Escape : kVK_Delete;
                            NSString *cancelCh = (sub == 1) ? @"\x1b" : @"";
                            tDoc.turnMutations = 0;
                            assert([tCtl handleEvent:keyDownEvent(cancelKey, cancelCh, 0, gSimEventClock + 0.03) client:tDoc]);
                            assert([tDoc.text isEqual:@"A:"] && !tDoc.marked.length && !tCtl.session.raw.length);
                            tDoc.omitMarkedRange = NO;
                            controllerType(tCtl, tDoc, @"shijie ");
                            assert([tDoc.text isEqual:@"A:世界"] && !tDoc.marked.length);
                        }
                    } else {
                        // Genuine host cancellation: Space neither commits stale "但" nor leaks a stray space
                        assert([tDoc.text isEqual:@"A:"] && !tDoc.marked.length && tDoc.insertCalls == 0);
                        assert(![tLearn rank:@[] input:@"dan"].count);
                        if (sub == 0) {
                            controllerType(tCtl, tDoc, @"shijie ");
                            assert([tDoc.text isEqual:@"A:世界"] && !tDoc.marked.length && !tCtl.session.raw.length);
                        } else {
                            tDoc.turnMutations = 0;
                            assert([tCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.03) client:tDoc]);
                            assert(!tCtl.session.raw.length && !tCtl.candidatesVisible && [tDoc.text isEqual:@"A:"]);
                            controllerType(tCtl, tDoc, @" shijie ");
                            assert([tDoc.text isEqual:@"A: 世界"] && !tDoc.marked.length);
                        }
                    }
                }
            }

            // (xvi) Audit M1 System Finish Under `Unknown` (`commitComposition:` / `deactivateServer:` / `changeLanguage:`)
            // when host retains mark "dan": returning to original editor supports Backspace, Esc, and starting next word!
            for (int sysOp = 0; sysOp < 3; ++sysOp) {
                for (int brokenMode = 0; brokenMode < 3; ++brokenMode) {
                    for (int recoverAct = 0; recoverAct < 3; ++recoverAct) {
                        Document *uDoc = [Document new];
                        uDoc.text = @"A:";
                        if (brokenMode == 2) uDoc.omitMarkedRange = YES; // host never reports markedRange
                        InputModes *uModes = [[InputModes alloc] initWithDefaults:nil];
                        QingInputController *uCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                   ranker:(SmartRanker *)[StubRanker new]
                                                                                                 learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                    modes:uModes
                                                                                                   client:(id<IMKTextInput>)uDoc];
                        [uCtl activateServer:uDoc];
                        controllerType(uCtl, uDoc, @"dan");
                        assert([uDoc.marked isEqual:@"dan"]);

                        [uCtl setSimulatedFocusedClient:nil];
                        if (brokenMode == 0) uDoc.throwMarkedRangeCount = 1;
                        else if (brokenMode == 1) uDoc.throwMarkedRangeCount = 99;

                        uDoc.turnMutations = 0;
                        if (sysOp == 0) {
                            [uCtl commitComposition:uDoc];
                        } else if (sysOp == 1) {
                            [uCtl deactivateServer:uDoc];
                        } else {
                            [uCtl performSelector:@selector(changeLanguageForClient:) withObject:uDoc];
                            assert(uModes.useEnglish);
                        }
                        // finishIn: saw Unknown and neither committed nor cleared; host retained "dan"!
                        assert([uDoc.text isEqual:@"A:"] && [uDoc.marked isEqual:@"dan"] && !uCtl.session.raw.length);

                        // User returns to original editor uDoc
                        if (sysOp == 1) [uCtl activateServer:uDoc];
                        else [uCtl setSimulatedFocusedClient:(id<IMKTextInput>)uDoc];

                        if (recoverAct == 0) {
                            // Backspace erases lingering "dan" (even right after changeLanguage:!)
                            uDoc.turnMutations = 0;
                            assert([uCtl handleEvent:keyDownEvent(kVK_Delete, @"", 0, gSimEventClock + 0.03) client:uDoc]);
                            assert(!uDoc.marked.length && [uDoc.text isEqual:@"A:"]);
                            if (uModes.useEnglish) uModes.useEnglish = NO;
                            controllerType(uCtl, uDoc, @"shijie ");
                            assert([uDoc.text isEqual:@"A:世界"] && !uDoc.marked.length);
                        } else if (recoverAct == 1) {
                            // Esc cancels lingering "dan"
                            uDoc.turnMutations = 0;
                            assert([uCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.03) client:uDoc]);
                            assert(!uDoc.marked.length && [uDoc.text isEqual:@"A:"]);
                            if (uModes.useEnglish) uModes.useEnglish = NO;
                            controllerType(uCtl, uDoc, @"shijie ");
                            assert([uDoc.text isEqual:@"A:世界"] && !uDoc.marked.length);
                        } else {
                            // Directly start next word (in Chinese mode, or English key right after changeLanguage:)
                            if (uModes.useEnglish) {
                                controllerType(uCtl, uDoc, @"ok");
                                assert([uDoc.text isEqual:@"A:ok"] && !uDoc.marked.length);
                                uModes.useEnglish = NO;
                                controllerType(uCtl, uDoc, @"shijie ");
                                assert([uDoc.text isEqual:@"A:ok世界"] && !uDoc.marked.length);
                            } else {
                                controllerType(uCtl, uDoc, @"shijie ");
                                assert([uDoc.text isEqual:@"A:世界"] && !uDoc.marked.length);
                            }
                        }
                    }
                }
            }

            // (xvii) Audit M2 Foreign-Mark Protection Under Query Faults & Mid-Query Secure Input:
            // Cover single empty range, same-turn double empty range (LLDB reproduction!), cross-key persistent empty range,
            // throwing markedRange, recovery to readable, genuine mark completion (both cancel and commit),
            // mid-query client switch, and mid-query Secure Event Input: B's "shi" MUST NEVER be overwritten!
            for (int fault = 0; fault < 7; ++fault) {
                Document *fDoc = [Document new];
                fDoc.text = @"A:";
                Document *otherDoc = [Document new];
                otherDoc.text = @"C:";
                LearnedWords *fLearn = [[LearnedWords alloc] initWithPath:@":memory:"];
                QingInputController *fCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                           ranker:(SmartRanker *)[StubRanker new]
                                                                                         learning:fLearn
                                                                                            modes:nil
                                                                                           client:(id<IMKTextInput>)fDoc];
                simulatedSecureInput = NO;
                [fCtl activateServer:fDoc];
                for (NSString *ch in @[@"d", @"a", @"n"]) {
                    fDoc.turnMutations = 0;
                    assert([fCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:fDoc]);
                }
                [fCtl setSimulatedFocusedClient:nil];
                assert(![fCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:fDoc]);
                // Same proxy switches to B ("B:", mark "shi" at identical {2,3})
                fDoc.text = @"B:";
                fDoc.marked = @"shi";
                [fCtl setSimulatedFocusedClient:(id<IMKTextInput>)fDoc];
                NSUInteger setBefore = fDoc.setMarkedCalls;
                NSUInteger insBefore = fDoc.insertCalls;
                // Identify foreign mark and walk Space -> Esc -> Backspace just like (xi) subMode=3, op=8
                assert(![fCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:fDoc]);
                assert(![fCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.04) client:fDoc]);
                assert(![fCtl handleEvent:keyDownEvent(kVK_Delete, @"", 0, gSimEventClock + 0.06) client:fDoc]);

                if (fault == 0) {
                    fDoc.throwMarkedRangeCount = 4; // throwing markedRange across multiple keys
                } else if (fault == 1) {
                    fDoc.omitMarkedRangeCount = 1; // single empty markedRange on 'x', 2nd read recovers {2,3}
                } else if (fault == 2) {
                    fDoc.omitMarkedRangeCount = 2; // LLDB reproduction: BOTH markedRange reads in 'x' are empty while "shi" remains!
                } else if (fault == 3 || fault == 4) {
                    fDoc.omitMarkedRange = YES; // cross-key persistent empty markedRange across Space, Esc, Backspace, 'x', 'y', 'z'
                } else if (fault == 5) {
                    __weak QingInputController *weakFCtl = fCtl;
                    fDoc.onMarkedRangeQuery = ^{
                        [weakFCtl activateServer:otherDoc];
                    };
                } else {
                    // Mac Static High: Secure Event Input turns ON inside foreign-mark markedRange query!
                    fDoc.onMarkedRangeQuery = ^{
                        simulatedSecureInput = YES;
                    };
                }
                fDoc.turnMutations = 0;
                assert(![fCtl handleEvent:keyDownEvent(0, @"x", 0, gSimEventClock + 0.08) client:fDoc]);
                if (fault <= 4) {
                    fDoc.turnMutations = 0;
                    assert(![fCtl handleEvent:keyDownEvent(0, @"y", 0, gSimEventClock + 0.10) client:fDoc]);
                    if (fault == 3 || fault == 4) {
                        // Still persistently empty across additional keys, then recovers readable while "shi" is still active:
                        assert(![fCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.12) client:fDoc]);
                        assert(![fCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.14) client:fDoc]);
                        assert(![fCtl handleEvent:keyDownEvent(kVK_Delete, @"", 0, gSimEventClock + 0.16) client:fDoc]);
                        assert(![fCtl handleEvent:keyDownEvent(0, @"z", 0, gSimEventClock + 0.18) client:fDoc]);
                        fDoc.omitMarkedRange = NO;
                        assert(![fCtl handleEvent:keyDownEvent(0, @"w", 0, gSimEventClock + 0.20) client:fDoc]);
                    }
                }
                assert([fDoc.text isEqual:@"B:"] && [fDoc.marked isEqual:@"shi"]);
                assert(fDoc.setMarkedCalls == setBefore && fDoc.insertCalls == insBefore);
                assert(!fCtl.session.raw.length);
                assert(![fLearn rank:@[] input:@"dan"].count && ![fLearn rank:@[] input:@"x"].count);
                if (fault == 6) {
                    assert(!fCtl.session.raw.length && !fCtl.session.context.length);
                    simulatedSecureInput = NO;
                } else if (fault <= 4) {
                    // Once B's foreign mark genuinely ends (either cancelled to "" or committed to "B:是"),
                    // the very next word "nihao " types and commits cleanly!
                    fDoc.throwMarkedRangeCount = 0;
                    fDoc.omitMarkedRangeCount = 0;
                    if (fault == 4) {
                        fDoc.text = @"B:是";
                        fDoc.marked = @"";
                    } else {
                        fDoc.marked = @"";
                    }
                    NSString *expectPrefix = (fault == 4) ? @"B:是" : @"B:";
                    for (NSString *ch in @[@"n", @"i", @"h", @"a", @"o", @" "]) {
                        fDoc.turnMutations = 0;
                        assert([fCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:fDoc]);
                    }
                    assert([fDoc.text isEqual:[expectPrefix stringByAppendingString:@"你好"]] && !fDoc.marked.length);
                }
            }

            // (xvii-b) Audit Full Foreign-Mark State x Host-Capability x Host-Condition Cross-Matrix (2+ consecutive keys each):
            // Cross-test BOTH host capabilities:
            //   hasMarkAPI = 1 (`NSTextInputClient` supporting `-hasMarkedText`)
            //   hasMarkAPI = 0 (`IMKTextInput` XPC proxy `NoHasMarkedTextClientProxy`, NO `-hasMarkedText`)
            // across ALL 6 actual target states:
            //   0 = mark still active, body unchanged ("B:" + mark "shi")
            //   1 = mark still active, body edited ("B:!" + mark "shi" — total length changed 5 -> 6)
            //   2 = cancelled ("B:", mark "")
            //   3 = equal-length Hanzi commit ("B:一二三", mark "" — total length stays 5)
            //   4 = equal-length raw-English commit ("B:shi", mark "" — total length stays 5)
            //   5 = variable-length commit ("B:是" cursor at 3, and "B:是的呢啊" cursor at 6)
            // against ALL 8 host conditions:
            //   0 = normal markedRange
            //   1 = 1-shot transient empty markedRange (`omitMarkedRangeCount = 1`)
            //   2 = consecutive empty markedRange (`omitMarkedRange = YES`, double `{NSNotFound, 0}`)
            //   3 = markedRange throws exception (`throwMarkedRangeCount = 8`)
            //   4 = markedRange returns unavailable `{NSNotFound, NSNotFound}` (`unavailableMarkedRange = YES`)
            //   5 = length unavailable (`omitLength = YES` + `omitMarkedRange = YES`)
            //   6 = re-activated (`activateServer:` + `nil -> focus`, stacked with `omitLength = YES` + `omitMarkedRange = YES`)
            //   7 = idle timeout expired (`0.02s` timeout + `0.035s` wait, stacked with normal/double-empty or throwing)
            for (int hasMarkAPI = 0; hasMarkAPI <= 1; ++hasMarkAPI) {
                for (int markState = 0; markState < 6; ++markState) {
                    for (int hostCond = 0; hostCond < 8; ++hostCond) {
                        for (int subCase = 0; subCase < ((markState == 5 || hostCond == 7) ? 2 : 1); ++subCase) {
                            Document *mDoc = [Document new];
                            mDoc.text = @"A:";
                            NoHasMarkedTextClientProxy *xpcProxy = nil;
                            id<IMKTextInput> clientObj = (id<IMKTextInput>)mDoc;
                            if (!hasMarkAPI) {
                                xpcProxy = [NoHasMarkedTextClientProxy new];
                                xpcProxy.target = mDoc;
                                clientObj = (id<IMKTextInput>)xpcProxy;
                            }
                            LearnedWords *mLearn = [[LearnedWords alloc] initWithPath:@":memory:"];
                            QingInputController *mCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                       ranker:(SmartRanker *)[StubRanker new]
                                                                                                     learning:mLearn
                                                                                                        modes:nil
                                                                                                       client:clientObj];
                            if (hostCond == 7) {
                                mCtl.session.contextIdleTimeout = 0.02;
                            }
                            [mCtl activateServer:clientObj];
                            for (NSString *ch in @[@"d", @"a", @"n"]) {
                                mDoc.turnMutations = 0;
                                assert([mCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:clientObj]);
                            }
                            [mCtl setSimulatedFocusedClient:nil];
                            assert(![mCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:clientObj]);

                            // Same proxy switches to B ("B:", active preedit "shi" at {2, 3}, total length 5)
                            mDoc.clientIdentifier = @"field-B";
                            mDoc.text = @"B:";
                            mDoc.marked = @"shi";
                            if (markState == 5 && subCase == 0) {
                                mDoc.useOverrideSelectedRange = YES;
                                mDoc.overrideSelectedRange = NSMakeRange(3, 0);
                            }
                            [mCtl setSimulatedFocusedClient:clientObj];
                            NSUInteger setBefore = mDoc.setMarkedCalls;
                            NSUInteger insBefore = mDoc.insertCalls;
                            assert(![mCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:clientObj]);
                            assert(mDoc.setMarkedCalls == setBefore && mDoc.insertCalls == insBefore);

                            BOOL markStillActive = (markState <= 1);
                            NSString *expectBody = @"B:";
                            if (markState == 0) {
                                mDoc.text = @"B:";
                                mDoc.marked = @"shi";
                                expectBody = @"B:";
                                mDoc.useOverrideSelectedRange = YES;
                                mDoc.overrideSelectedRange = NSMakeRange(4, 0);
                            } else if (markState == 1) {
                                mDoc.text = @"B:!";
                                mDoc.marked = @"shi";
                                expectBody = @"B:!";
                            } else if (markState == 2) {
                                mDoc.text = @"B:";
                                mDoc.marked = @"";
                                expectBody = @"B:";
                            } else if (markState == 3) {
                                mDoc.text = @"B:一二三";
                                mDoc.marked = @"";
                                expectBody = @"B:一二三";
                            } else if (markState == 4) {
                                mDoc.text = @"B:shi";
                                mDoc.marked = @"";
                                expectBody = @"B:shi";
                            } else {
                                if (subCase == 0) {
                                    mDoc.text = @"B:是";
                                    mDoc.marked = @"";
                                    expectBody = @"B:是";
                                    mDoc.useOverrideSelectedRange = YES;
                                    mDoc.overrideSelectedRange = NSMakeRange(3, 0);
                                } else {
                                    mDoc.text = @"B:是的呢啊";
                                    mDoc.marked = @"";
                                    expectBody = @"B:是的呢啊";
                                }
                            }

                            BOOL rangeThrows = NO;
                            if (hostCond == 1) {
                                mDoc.omitMarkedRangeCount = 1;
                            } else if (hostCond == 2) {
                                mDoc.omitMarkedRange = YES;
                            } else if (hostCond == 3) {
                                mDoc.throwMarkedRangeCount = 8;
                                rangeThrows = YES;
                            } else if (hostCond == 4) {
                                mDoc.unavailableMarkedRange = YES;
                            } else if (hostCond == 5) {
                                mDoc.omitLength = YES;
                                mDoc.omitMarkedRange = YES;
                            } else if (hostCond == 6) {
                                mDoc.omitLength = YES;
                                mDoc.omitMarkedRange = YES;
                                [mCtl setSimulatedFocusedClient:nil];
                                [mCtl setSimulatedFocusedClient:clientObj];
                                [mCtl activateServer:clientObj];
                            } else if (hostCond == 7) {
                                [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.035]];
                                if (subCase == 1) {
                                    mDoc.throwMarkedRangeCount = 8;
                                    rangeThrows = YES;
                                } else if (markStillActive) {
                                    mDoc.omitMarkedRange = YES;
                                }
                            }

                            // Empty mark is only auto-confirmed without explicit session-end callback when
                            // markedRange did not throw AND `-hasMarkedText` is available to confirm NO.
                            BOOL autoConfirmedEmpty = (!markStillActive && hasMarkAPI == 1 && !rangeThrows);
                            if (!autoConfirmedEmpty) {
                                NSString *expectMark = markStillActive ? @"shi" : @"";
                                mDoc.turnMutations = 0;
                                BOOL r1 = [mCtl handleEvent:keyDownEvent(0, @"n", 0, gSimEventClock + 0.04) client:clientObj];
                                mDoc.turnMutations = 0;
                                BOOL r2 = [mCtl handleEvent:keyDownEvent(0, @"i", 0, gSimEventClock + 0.06) client:clientObj];
                                assert(!r1 && !r2);
                                assert([mDoc.text isEqual:expectBody] && [mDoc.marked isEqual:expectMark]);
                                assert(mDoc.setMarkedCalls == setBefore && mDoc.insertCalls == insBefore);
                                assert(!mCtl.session.raw.length);

                                // When B genuinely ended on a proxy lacking `-hasMarkedText` (or throwing range),
                                // explicit IMK session end (`commitComposition:`) must recover from the 1st key!
                                if (!markStillActive) {
                                    [mCtl commitComposition:clientObj];
                                    mDoc.turnMutations = 0;
                                    assert([mCtl handleEvent:keyDownEvent(0, @"n", 0, gSimEventClock + 0.08) client:clientObj]);
                                    assert([mDoc.text isEqual:expectBody] && [mDoc.marked isEqual:@"n"]);
                                    assert(mDoc.setMarkedCalls == setBefore + 1 && mDoc.insertCalls == insBefore);
                                    mDoc.turnMutations = 0;
                                    assert([mCtl handleEvent:keyDownEvent(0, @"i", 0, gSimEventClock + 0.10) client:clientObj]);
                                    assert([mDoc.text isEqual:expectBody] && [mDoc.marked isEqual:@"ni"]);
                                    assert(mDoc.setMarkedCalls == setBefore + 2 && mDoc.insertCalls == insBefore);
                                    for (NSString *ch in @[@"h", @"a", @"o", @" "]) {
                                        mDoc.turnMutations = 0;
                                        assert([mCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.12) client:clientObj]);
                                    }
                                    assert([mDoc.text isEqual:[expectBody stringByAppendingString:@"你好"]] && !mDoc.marked.length);
                                    assert(mDoc.insertCalls == insBefore + 1);
                                }
                            } else {
                                mDoc.turnMutations = 0;
                                BOOL r1 = [mCtl handleEvent:keyDownEvent(0, @"n", 0, gSimEventClock + 0.04) client:clientObj];
                                assert(r1 && [mDoc.text isEqual:expectBody] && [mDoc.marked isEqual:@"n"]);
                                assert(mDoc.setMarkedCalls == setBefore + 1 && mDoc.insertCalls == insBefore);

                                mDoc.turnMutations = 0;
                                BOOL r2 = [mCtl handleEvent:keyDownEvent(0, @"i", 0, gSimEventClock + 0.06) client:clientObj];
                                assert(r2 && [mDoc.text isEqual:expectBody] && [mDoc.marked isEqual:@"ni"]);
                                assert(mDoc.setMarkedCalls == setBefore + 2 && mDoc.insertCalls == insBefore);

                                for (NSString *ch in @[@"h", @"a", @"o", @" "]) {
                                    mDoc.turnMutations = 0;
                                    assert([mCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.08) client:clientObj]);
                                }
                                assert([mDoc.text isEqual:[expectBody stringByAppendingString:@"你好"]] && !mDoc.marked.length);
                                assert(mDoc.insertCalls == insBefore + 1);
                            }
                        }
                    }
                }
            }

            // Target-identifier switch B -> C ("target-B" -> "target-C") & out-of-order end-callback cross-matrix:
            // Changing `uniqueClientIdentifierString` or receiving an end callback from an earlier session MUST NEVER
            // authorize overwriting target C's active preedit ("hao"), while confirmed-empty C composes from key 1.
            // Cross-test:
            //   hasMarkAPI = 0 / 1
            //   cUnavailable = 0 (normal markedRange) / 1 ({NSNotFound, NSNotFound})
            //   cHasMark = 0 ("C:") / 1 ("C:" + mark "hao")
            //   cbKind = 0 (none), 1 (commitComposition:), 2 (deactivateServer: + activateServer:)
            //   cbTiming = 0 (before B->C switch), 1 (during switch under nil focus),
            //              2 (during switch with throwing clientIdentifier), 3 (after B->C switch before 1st key)
            for (int hasMarkAPI = 0; hasMarkAPI <= 1; ++hasMarkAPI) {
                for (int cUnavailable = 0; cUnavailable <= 1; ++cUnavailable) {
                    for (int cHasMark = 0; cHasMark <= 1; ++cHasMark) {
                        for (int cbKind = 0; cbKind < 3; ++cbKind) {
                            int timingCount = (cbKind == 0) ? 1 : 4;
                            for (int cbTiming = 0; cbTiming < timingCount; ++cbTiming) {
                                Document *cDoc = [Document new];
                                cDoc.text = @"A:";
                                cDoc.clientIdentifier = @"target-A";
                                NoHasMarkedTextClientProxy *cProxy = nil;
                                id<IMKTextInput> cClient = (id<IMKTextInput>)cDoc;
                                if (!hasMarkAPI) {
                                    cProxy = [NoHasMarkedTextClientProxy new];
                                    cProxy.target = cDoc;
                                    cClient = (id<IMKTextInput>)cProxy;
                                }
                                QingInputController *cCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                           ranker:(SmartRanker *)[StubRanker new]
                                                                                                         learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                            modes:nil
                                                                                                           client:cClient];
                                [cCtl activateServer:cClient];
                                for (NSString *ch in @[@"d", @"a", @"n"]) {
                                    cDoc.turnMutations = 0;
                                    assert([cCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:cClient]);
                                }
                                [cCtl setSimulatedFocusedClient:nil];
                                assert(![cCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:cClient]);
                                cDoc.text = @"B:";
                                cDoc.marked = @"shi";
                                cDoc.clientIdentifier = @"target-B";
                                [cCtl setSimulatedFocusedClient:cClient];
                                assert(![cCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:cClient]);

                                void (^fireEndCallback)(void) = ^{
                                    if (cbKind == 1) {
                                        [cCtl commitComposition:cClient];
                                    } else if (cbKind == 2) {
                                        [cCtl deactivateServer:cClient];
                                        [cCtl activateServer:cClient];
                                    }
                                };

                                if (cbKind != 0 && cbTiming == 0) {
                                    // Timing 0: End callback arrives BEFORE switching from B to C.
                                    fireEndCallback();
                                } else if (cbKind != 0 && cbTiming == 1) {
                                    // Timing 1: End callback arrives DURING switch while focus is nil.
                                    [cCtl setSimulatedFocusedClient:nil];
                                    fireEndCallback();
                                } else if (cbKind != 0 && cbTiming == 2) {
                                    // Timing 2: End callback arrives DURING switch while target ID throws.
                                    cDoc.throwClientIdentifier = YES;
                                    fireEndCallback();
                                    cDoc.throwClientIdentifier = NO;
                                }

                                // Proxy now points to target C ("target-C"), either empty or already holding "hao":
                                cDoc.text = @"C:";
                                cDoc.marked = cHasMark ? @"hao" : @"";
                                cDoc.clientIdentifier = @"target-C";
                                cDoc.unavailableMarkedRange = (cUnavailable != 0);
                                [cCtl setSimulatedFocusedClient:cClient];

                                if (cbKind != 0 && cbTiming == 3) {
                                    // Timing 3: End callback arrives AFTER switching to C, right before 1st key!
                                    fireEndCallback();
                                }

                                NSUInteger setBefore = cDoc.setMarkedCalls;
                                NSUInteger insBefore = cDoc.insertCalls;

                                if (cHasMark || !hasMarkAPI) {
                                    // NEVER overwrite C's "hao", and NEVER let B's/unverified callback unlock C without `-hasMarkedText`!
                                    cDoc.turnMutations = 0;
                                    BOOL r1 = [cCtl handleEvent:keyDownEvent(0, @"n", 0, gSimEventClock + 0.04) client:cClient];
                                    cDoc.turnMutations = 0;
                                    BOOL r2 = [cCtl handleEvent:keyDownEvent(0, @"i", 0, gSimEventClock + 0.06) client:cClient];
                                    assert(!r1 && !r2);
                                    assert([cDoc.text isEqual:@"C:"] && [cDoc.marked isEqual:(cHasMark ? @"hao" : @"")]);
                                    assert(cDoc.setMarkedCalls == setBefore && cDoc.insertCalls == insBefore);

                                    // Once C itself genuinely finishes ("C:") and emits its OWN commitComposition: while on "target-C",
                                    // C must recover cleanly from the 1st key!
                                    if (!cHasMark) {
                                        [cCtl commitComposition:cClient];
                                        cDoc.turnMutations = 0;
                                        assert([cCtl handleEvent:keyDownEvent(0, @"n", 0, gSimEventClock + 0.08) client:cClient]);
                                        assert([cDoc.marked isEqual:@"n"] && cDoc.setMarkedCalls == setBefore + 1);
                                        cDoc.turnMutations = 0;
                                        assert([cCtl handleEvent:keyDownEvent(0, @"i", 0, gSimEventClock + 0.10) client:cClient]);
                                        assert([cDoc.marked isEqual:@"ni"] && cDoc.setMarkedCalls == setBefore + 2);
                                    }
                                } else {
                                    // C is empty AND `-hasMarkedText` explicitly confirmed NO: compose from 1st key!
                                    cDoc.turnMutations = 0;
                                    assert([cCtl handleEvent:keyDownEvent(0, @"n", 0, gSimEventClock + 0.04) client:cClient]);
                                    assert([cDoc.marked isEqual:@"n"] && cDoc.setMarkedCalls == setBefore + 1);
                                    cDoc.turnMutations = 0;
                                    assert([cCtl handleEvent:keyDownEvent(0, @"i", 0, gSimEventClock + 0.06) client:cClient]);
                                    assert([cDoc.marked isEqual:@"ni"] && cDoc.setMarkedCalls == setBefore + 2);
                                }
                            }
                        }
                    }
                }
            }

            // Even on a proxy WITHOUT `uniqueClientIdentifierString` (`clientIdentifier == nil`), if a live mark ("hao")
            // is readable via `markedRange` or `hasMarkedText`, neither `commitComposition:`, `deactivateServer:` +
            // `activateServer:`, nor `recoverBlockedInput:` before key 1 may overwrite "hao"!
            for (int hasMarkAPI = 0; hasMarkAPI <= 1; ++hasMarkAPI) {
                for (int endAction = 0; endAction < 3; ++endAction) {
                    Document *pDoc = [Document new];
                    pDoc.text = @"A:";
                    NoHasMarkedTextClientProxy *pProxy = nil;
                    id<IMKTextInput> pClient = (id<IMKTextInput>)pDoc;
                    if (!hasMarkAPI) {
                        pProxy = [NoHasMarkedTextClientProxy new];
                        pProxy.target = pDoc;
                        pClient = (id<IMKTextInput>)pProxy;
                    }
                    QingInputController *pCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                               ranker:(SmartRanker *)[StubRanker new]
                                                                                             learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                modes:nil
                                                                                               client:pClient];
                    [pCtl activateServer:pClient];
                    for (NSString *ch in @[@"d", @"a", @"n"]) {
                        pDoc.turnMutations = 0;
                        assert([pCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:pClient]);
                    }
                    [pCtl setSimulatedFocusedClient:nil];
                    assert(![pCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:pClient]);
                    pDoc.text = @"C:";
                    pDoc.marked = @"hao";
                    [pCtl setSimulatedFocusedClient:pClient];
                    assert(![pCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:pClient]);

                    if (endAction == 0) {
                        [pCtl commitComposition:pClient];
                    } else if (endAction == 1) {
                        [pCtl deactivateServer:pClient];
                        [pCtl activateServer:pClient];
                    } else {
                        [pCtl recoverBlockedInput:nil];
                    }
                    NSUInteger setBefore = pDoc.setMarkedCalls;
                    NSUInteger insBefore = pDoc.insertCalls;
                    assert(![pCtl handleEvent:keyDownEvent(0, @"n", 0, gSimEventClock + 0.04) client:pClient]);
                    assert(![pCtl handleEvent:keyDownEvent(0, @"i", 0, gSimEventClock + 0.06) client:pClient]);
                    assert([pDoc.text isEqual:@"C:"] && [pDoc.marked isEqual:@"hao"]);
                    assert(pDoc.setMarkedCalls == setBefore && pDoc.insertCalls == insBefore);
                    NSMenu *stillBlockedMenu = [pCtl menu];
                    assert([stillBlockedMenu.itemArray.firstObject.title isEqual:@"恢复当前窗口输入"]);
                }
            }

            // External pinyin ended WITHOUT host end callback on a proxy lacking `-hasMarkedText`:
            //   1. Long period without callback (`contextIdleTimeout` expired, continuous empty range):
            //      stays fail-safe (never overwrites an active `omitMarkedRange` preedit by timeout alone)
            //      and exposes "恢复当前窗口输入" in the menu.
            //   2. Recovery via blur + deactivate + reactivate (`deactivateServer:` -> `activateServer:`)
            //      AND manual menu recovery (`recoverBlockedInput:`) across cancelled, equal-length, and variable-length bodies!
            for (int bodyCase = 0; bodyCase < 4; ++bodyCase) {
                for (int recoverViaMenu = 0; recoverViaMenu <= 1; ++recoverViaMenu) {
                    Document *nbDoc = [Document new];
                    nbDoc.text = @"A:";
                    NoHasMarkedTextClientProxy *nbProxy = [NoHasMarkedTextClientProxy new];
                    nbProxy.target = nbDoc;
                    id<IMKTextInput> nbClient = (id<IMKTextInput>)nbProxy;
                    QingInputController *nbCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                ranker:(SmartRanker *)[StubRanker new]
                                                                                              learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                 modes:nil
                                                                                                client:nbClient];
                    nbCtl.session.contextIdleTimeout = 0.02;
                    [nbCtl activateServer:nbClient];
                    for (NSString *ch in @[@"d", @"a", @"n"]) {
                        nbDoc.turnMutations = 0;
                        assert([nbCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:nbClient]);
                    }
                    [nbCtl setSimulatedFocusedClient:nil];
                    assert(![nbCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:nbClient]);
                    nbDoc.clientIdentifier = @"field-B";
                    nbDoc.text = @"B:";
                    nbDoc.marked = @"shi";
                    [nbCtl setSimulatedFocusedClient:nbClient];
                    assert(![nbCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:nbClient]);

                    // B's external pinyin finishes silently WITHOUT calling commitComposition: or deactivateServer:
                    NSString *expectBody = (bodyCase == 0) ? @"B:" :
                                           (bodyCase == 1) ? @"B:一二三" :
                                           (bodyCase == 2) ? @"B:shi" : @"B:是";
                    nbDoc.text = expectBody;
                    nbDoc.marked = @"";
                    NSUInteger setBefore = nbDoc.setMarkedCalls;
                    NSUInteger insBefore = nbDoc.insertCalls;

                    // Wait past idle timeout with zero callbacks: same proxy keeps focus, keys hand back to host safely.
                    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.04]];
                    assert(![nbCtl handleEvent:keyDownEvent(0, @"n", 0, gSimEventClock + 0.06) client:nbClient]);
                    assert(![nbCtl handleEvent:keyDownEvent(0, @"i", 0, gSimEventClock + 0.08) client:nbClient]);
                    assert(nbDoc.setMarkedCalls == setBefore && nbDoc.insertCalls == insBefore);
                    assert([[nbCtl menu].itemArray.firstObject.title isEqual:@"恢复当前窗口输入"]);

                    if (recoverViaMenu) {
                        [nbCtl recoverBlockedInput:nil];
                        assert(![[nbCtl menu].itemArray.firstObject.title isEqual:@"恢复当前窗口输入"]);
                    } else {
                        [nbCtl setSimulatedFocusedClient:nil];
                        [nbCtl deactivateServer:nbClient];
                        [nbCtl activateServer:nbClient];
                    }
                    nbDoc.turnMutations = 0;
                    assert([nbCtl handleEvent:keyDownEvent(0, @"n", 0, gSimEventClock + 0.10) client:nbClient]);
                    assert([nbDoc.marked isEqual:@"n"] && nbDoc.setMarkedCalls == setBefore + 1);
                    nbDoc.turnMutations = 0;
                    assert([nbCtl handleEvent:keyDownEvent(0, @"i", 0, gSimEventClock + 0.12) client:nbClient]);
                    assert([nbDoc.marked isEqual:@"ni"] && nbDoc.setMarkedCalls == setBefore + 2);
                    for (NSString *ch in @[@"h", @"a", @"o", @" "]) {
                        nbDoc.turnMutations = 0;
                        assert([nbCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.14) client:nbClient]);
                    }
                    assert([nbDoc.text isEqual:[expectBody stringByAppendingString:@"你好"]] && !nbDoc.marked.length);
                    assert(nbDoc.insertCalls == insBefore + 1);
                }
            }

            // Full 4 Target-ID states x 3 Range states x 2 Target-C mark states x 3 End/Recover actions cross-matrix:
            //   idMode:
            //     0 = missing on both B and C (`nil -> nil`: missing ID MUST NEVER prove same input field across boxes!)
            //     1 = same non-empty ID (`"target-B" -> "target-B"`)
            //     2 = changed ID (`"target-B" -> "target-C"`, plus sub-variants `nil -> "target-C"` and `"target-B" -> nil`)
            //     3 = throwing `uniqueClientIdentifierString` (`throwClientIdentifier = YES`)
            //   rangeMode:
            //     0 = readable (`markedRange` normal)
            //     1 = consecutive empty (`omitMarkedRange = YES`, double `{NSNotFound, 0}`)
            //     2 = unreadable (`unavailableMarkedRange = YES` `{NSNotFound, NSNotFound}` or throwing)
            //   actionMode:
            //     0 = `commitComposition:` on B before switching/typing
            //     1 = `deactivateServer:` + `activateServer:` on B before switching/typing
            //     2 = `recoverBlockedInput:` ("恢复当前窗口输入") on B before switching/typing
            //         (testing BOTH B still marked at click time AND B already cleared at click time, plus blur invalidation!)
            for (int hasMarkAPI = 0; hasMarkAPI <= 1; ++hasMarkAPI) {
                for (int idMode = 0; idMode < 4; ++idMode) {
                    int idSubCount = (idMode == 2) ? 3 : 1;
                    for (int idSub = 0; idSub < idSubCount; ++idSub) {
                        for (int rangeMode = 0; rangeMode < 3; ++rangeMode) {
                            for (int targetHasMark = 0; targetHasMark <= 1; ++targetHasMark) {
                                for (int actionMode = 0; actionMode < 3; ++actionMode) {
                                    int bClearedBeforeRecoverCount = (actionMode == 2) ? 2 : 1;
                                    for (int bClearedBeforeRecover = 0; bClearedBeforeRecover < bClearedBeforeRecoverCount; ++bClearedBeforeRecover) {
                                        int blurAfterRecoverCount = (actionMode == 2 && idMode <= 1) ? 2 : 1;
                                        for (int blurAfterRecover = 0; blurAfterRecover < blurAfterRecoverCount; ++blurAfterRecover) {
                                            Document *xDoc = [Document new];
                                            xDoc.text = @"A:";
                                            xDoc.clientIdentifier = @"target-A";
                                            NoHasMarkedTextClientProxy *xProxy = nil;
                                            id<IMKTextInput> xClient = (id<IMKTextInput>)xDoc;
                                            if (!hasMarkAPI) {
                                                xProxy = [NoHasMarkedTextClientProxy new];
                                                xProxy.target = xDoc;
                                                xClient = (id<IMKTextInput>)xProxy;
                                            }
                                            QingInputController *xCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                                       ranker:(SmartRanker *)[StubRanker new]
                                                                                                                     learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                                        modes:nil
                                                                                                                       client:xClient];
                                            [xCtl activateServer:xClient];
                                            for (NSString *ch in @[@"d", @"a", @"n"]) {
                                                xDoc.turnMutations = 0;
                                                assert([xCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:xClient]);
                                            }
                                            [xCtl setSimulatedFocusedClient:nil];
                                            assert(![xCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:xClient]);

                                            NSString *bID = (idMode == 0 || (idMode == 2 && idSub == 1)) ? nil : @"target-B";
                                            NSString *cID = (idMode == 0 || (idMode == 2 && idSub == 2)) ? nil :
                                                            (idMode == 1) ? @"target-B" : @"target-C";
                                            xDoc.text = @"B:";
                                            xDoc.marked = @"shi";
                                            xDoc.clientIdentifier = bID;
                                            [xCtl setSimulatedFocusedClient:xClient];
                                            assert(![xCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:xClient]);

                                            if (actionMode == 0) {
                                                [xCtl commitComposition:xClient];
                                            } else if (actionMode == 1) {
                                                [xCtl deactivateServer:xClient];
                                                [xCtl activateServer:xClient];
                                            } else {
                                                if (bClearedBeforeRecover) {
                                                    xDoc.marked = @"";
                                                    xDoc.omitMarkedRange = (rangeMode == 1);
                                                    xDoc.unavailableMarkedRange = (rangeMode == 2);
                                                }
                                                [xCtl recoverBlockedInput:nil];
                                                if (blurAfterRecover) {
                                                    [xCtl setSimulatedFocusedClient:nil];
                                                    assert(![xCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:xClient]);
                                                    [xCtl setSimulatedFocusedClient:xClient];
                                                }
                                            }

                                            xDoc.text = (idMode == 1) ? @"B:" : @"C:";
                                            xDoc.marked = targetHasMark ? @"hao" : @"";
                                            xDoc.clientIdentifier = cID;
                                            xDoc.throwClientIdentifier = (idMode == 3);
                                            xDoc.omitMarkedRange = (rangeMode == 1);
                                            xDoc.unavailableMarkedRange = (rangeMode == 2);

                                            NSUInteger setBefore = xDoc.setMarkedCalls;
                                            NSUInteger insBefore = xDoc.insertCalls;

                                            BOOL hostReportsLiveMark = targetHasMark && (rangeMode == 0 || hasMarkAPI == 1);
                                            BOOL hostConfirmsEmpty = (!targetHasMark && hasMarkAPI == 1);
                                            BOOL bReportedMarkAtRecover = (actionMode == 2) && (!bClearedBeforeRecover);
                                            BOOL authUnlocksUnknown = (actionMode < 2)
                                                                    ? (idMode == 1)
                                                                    : (!bReportedMarkAtRecover && !blurAfterRecover && idMode == 1);
                                            BOOL expectAccepted = !hostReportsLiveMark && (hostConfirmsEmpty || authUnlocksUnknown);
                                            // CRITICAL CROSS-BOX SAFETY INVARIANT:
                                            // Whenever switched to another field (`idMode != 1`, INCLUDING `idMode == 0` `nil -> nil`!)
                                            // and C has an active mark (`targetHasMark == 1`), `expectAccepted` MUST BE FALSE across
                                            // ALL `actionMode` (0, 1, AND 2), ALL `rangeMode` (0, 1, AND 2), and BOTH `hasMarkAPI`!
                                            if (targetHasMark && idMode != 1) {
                                                assert(!expectAccepted);
                                            }

                                            xDoc.turnMutations = 0;
                                            BOOL r1 = [xCtl handleEvent:keyDownEvent(0, @"n", 0, gSimEventClock + 0.04) client:xClient];
                                            xDoc.turnMutations = 0;
                                            BOOL r2 = [xCtl handleEvent:keyDownEvent(0, @"i", 0, gSimEventClock + 0.06) client:xClient];
                                            if (!expectAccepted) {
                                                assert(!r1 && !r2);
                                                assert([xDoc.marked isEqual:(targetHasMark ? @"hao" : @"")]);
                                                assert(xDoc.setMarkedCalls == setBefore && xDoc.insertCalls == insBefore);
                                            } else {
                                                assert(r1 && r2);
                                                assert([xDoc.marked isEqual:@"ni"]);
                                                assert(xDoc.setMarkedCalls == setBefore + 2 && xDoc.insertCalls == insBefore);
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // Anonymous input box (`uniqueClientIdentifierString == nil`) exhaustive verification:
            //   Covers equal-length & same-cursor ("B:一二三" / "B:shi", length 5 & caret {5, 0} == "C:" + "hao"),
            //   cancelled ("B:"), and variable-length ("B:是") across ALL 3 range conditions:
            //     rangeCond 0 = normal readable `markedRange`
            //     rangeCond 1 = `omitMarkedRange = YES` (consecutive empty `{NSNotFound, 0}` — exact Audit LLDB case!)
            //     rangeCond 2 = `unavailableMarkedRange = YES` (unreadable `{NSNotFound, NSNotFound}`)
            //   and ALL 3 end/recover actions (`commitComposition:`, `deactivateServer:`+`activateServer:`, `recoverBlockedInput:`):
            //   (1) Switched to anonymous C ("C:" + "hao", length 5, caret {5, 0}): ZERO writes to C in 100% of cases!
            //   (2) Stayed in original anonymous B after explicitly confirming cleared (`-hasMarkedText == NO`):
            //       resumes composition from key 1 and commits "你好" across ALL body shapes & ALL range conditions!
            for (int bodyCase = 0; bodyCase < 4; ++bodyCase) {
                for (int hasMarkAPI = 0; hasMarkAPI <= 1; ++hasMarkAPI) {
                    for (int rangeCond = 0; rangeCond < 3; ++rangeCond) {
                        for (int actionCond = 0; actionCond < 3; ++actionCond) {
                            for (int switchedToC = 0; switchedToC <= 1; ++switchedToC) {
                                Document *anonDoc = [Document new];
                                anonDoc.text = @"A:";
                                anonDoc.clientIdentifier = nil;
                                NoHasMarkedTextClientProxy *anonProxy = nil;
                                id<IMKTextInput> anonClient = (id<IMKTextInput>)anonDoc;
                                if (!hasMarkAPI) {
                                    anonProxy = [NoHasMarkedTextClientProxy new];
                                    anonProxy.target = anonDoc;
                                    anonClient = (id<IMKTextInput>)anonProxy;
                                }
                                QingInputController *anonCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                              ranker:(SmartRanker *)[StubRanker new]
                                                                                                            learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                               modes:nil
                                                                                                              client:anonClient];
                                [anonCtl activateServer:anonClient];
                                for (NSString *ch in @[@"d", @"a", @"n"]) {
                                    anonDoc.turnMutations = 0;
                                    assert([anonCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:anonClient]);
                                }
                                [anonCtl setSimulatedFocusedClient:nil];
                                assert(![anonCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:anonClient]);

                                // Anonymous field B triggers foreign-mark protection with "shi"
                                anonDoc.text = @"B:";
                                anonDoc.marked = @"shi";
                                anonDoc.clientIdentifier = nil;
                                [anonCtl setSimulatedFocusedClient:anonClient];
                                assert(![anonCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:anonClient]);

                                // B clears its mark (bodyCase 1 & 2 have total length 5 and caret {5, 0}, matching "C:" + "hao"!)
                                NSString *bClearedBody = (bodyCase == 0) ? @"B:" :
                                                         (bodyCase == 1) ? @"B:一二三" :
                                                         (bodyCase == 2) ? @"B:shi" : @"B:是";
                                anonDoc.text = bClearedBody;
                                anonDoc.marked = @"";
                                anonDoc.omitMarkedRange = (rangeCond == 1);
                                anonDoc.unavailableMarkedRange = (rangeCond == 2);

                                if (actionCond == 0) {
                                    [anonCtl commitComposition:anonClient];
                                } else if (actionCond == 1) {
                                    [anonCtl deactivateServer:anonClient];
                                    [anonCtl activateServer:anonClient];
                                } else {
                                    [anonCtl recoverBlockedInput:nil];
                                }

                                if (switchedToC) {
                                    // Silent switch to anonymous field C ("C:", active mark "hao", length 5, caret {5, 0})
                                    anonDoc.text = @"C:";
                                    anonDoc.marked = @"hao";
                                    anonDoc.clientIdentifier = nil;
                                    anonDoc.omitMarkedRange = (rangeCond == 1);
                                    anonDoc.unavailableMarkedRange = (rangeCond == 2);
                                    NSUInteger setBefore = anonDoc.setMarkedCalls;
                                    NSUInteger insBefore = anonDoc.insertCalls;
                                    anonDoc.turnMutations = 0;
                                    BOOL r1 = [anonCtl handleEvent:keyDownEvent(0, @"n", 0, gSimEventClock + 0.04) client:anonClient];
                                    anonDoc.turnMutations = 0;
                                    BOOL r2 = [anonCtl handleEvent:keyDownEvent(0, @"i", 0, gSimEventClock + 0.06) client:anonClient];
                                    assert(!r1 && !r2);
                                    assert([anonDoc.text isEqual:@"C:"] && [anonDoc.marked isEqual:@"hao"]);
                                    assert(anonDoc.setMarkedCalls == setBefore && anonDoc.insertCalls == insBefore);
                                } else if (hasMarkAPI) {
                                    // Original anonymous field B explicitly confirms cleared (`-hasMarkedText == NO`) -> must compose "你好"!
                                    NSUInteger setBefore = anonDoc.setMarkedCalls;
                                    NSUInteger insBefore = anonDoc.insertCalls;
                                    for (NSString *ch in @[@"n", @"i", @"h", @"a", @"o", @" "]) {
                                        anonDoc.turnMutations = 0;
                                        assert([anonCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.04) client:anonClient]);
                                    }
                                    assert([anonDoc.text isEqual:[bClearedBody stringByAppendingString:@"你好"]] && !anonDoc.marked.length);
                                    assert(anonDoc.setMarkedCalls == setBefore + 5 && anonDoc.insertCalls == insBefore + 1);
                                } else {
                                    // Anonymous field without `-hasMarkedText` cannot positively prove mark absence -> fails safe (0 writes).
                                    NSUInteger setBefore = anonDoc.setMarkedCalls;
                                    NSUInteger insBefore = anonDoc.insertCalls;
                                    anonDoc.turnMutations = 0;
                                    BOOL r1 = [anonCtl handleEvent:keyDownEvent(0, @"n", 0, gSimEventClock + 0.04) client:anonClient];
                                    anonDoc.turnMutations = 0;
                                    BOOL r2 = [anonCtl handleEvent:keyDownEvent(0, @"i", 0, gSimEventClock + 0.06) client:anonClient];
                                    assert(!r1 && !r2);
                                    assert([anonDoc.text isEqual:bClearedBody] && !anonDoc.marked.length);
                                    assert(anonDoc.setMarkedCalls == setBefore && anonDoc.insertCalls == insBefore);
                                }
                            }
                        }
                    }
                }
            }

            // Mid-probe target switch matrix (`B ("target-B") -> C` AFTER reading B's identifier and BEFORE/DURING mark/context probe):
            //   switchPoint:
            //     0 = immediately after pre-probe `uniqueClientIdentifierString` read, before `markedRange` (exact Audit LLDB scenario!)
            //     1 = inside `markedRange` query before post-probe `uniqueClientIdentifierString` check
            //     2 = inside `hasMarkedText` query before post-probe `uniqueClientIdentifierString` check
            //     3 = after `probeHostMarkInClient:` unlocked, inside `prepareContextIn:` (`selectedRange`) before `deliverTo:`
            //   cIDMode: 0 = `"target-C"`, 1 = `nil` (anonymous C), 2 = throwing `uniqueClientIdentifierString`
            //   cRangeMode: 0 = readable `"hao"`, 1 = `omitMarkedRange`, 2 = `unavailableMarkedRange` `{NSNotFound, NSNotFound}`
            //   endAct: 0 = `commitComposition:`, 1 = `deactivateServer:` + `activateServer:`, 2 = `recoverBlockedInput:`
            for (int hasMarkAPI = 0; hasMarkAPI <= 1; ++hasMarkAPI) {
                for (int switchPoint = 0; switchPoint < 4; ++switchPoint) {
                    if (switchPoint == 2 && !hasMarkAPI) continue;
                    for (int cIDMode = 0; cIDMode < 3; ++cIDMode) {
                        for (int cRangeMode = 0; cRangeMode < 3; ++cRangeMode) {
                            for (int endAct = 0; endAct < 3; ++endAct) {
                                Document *mpDoc = [Document new];
                                mpDoc.text = @"A:";
                                mpDoc.clientIdentifier = @"target-A";
                                NoHasMarkedTextClientProxy *mpProxy = nil;
                                id<IMKTextInput> mpClient = (id<IMKTextInput>)mpDoc;
                                if (!hasMarkAPI) {
                                    mpProxy = [NoHasMarkedTextClientProxy new];
                                    mpProxy.target = mpDoc;
                                    mpClient = (id<IMKTextInput>)mpProxy;
                                }
                                QingInputController *mpCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                            ranker:(SmartRanker *)[StubRanker new]
                                                                                                          learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                             modes:nil
                                                                                                            client:mpClient];
                                [mpCtl activateServer:mpClient];
                                if (switchPoint == 3) {
                                    // Seed in-memory context so `prepareContextIn:` executes `selectedRange` before `deliverTo:`!
                                    [mpCtl.session recordCommit:@"前置" at:0];
                                }
                                for (NSString *ch in @[@"d", @"a", @"n"]) {
                                    mpDoc.turnMutations = 0;
                                    assert([mpCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:mpClient]);
                                }
                                [mpCtl setSimulatedFocusedClient:nil];
                                assert(![mpCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:mpClient]);

                                mpDoc.text = @"B:";
                                mpDoc.marked = @"shi";
                                mpDoc.clientIdentifier = @"target-B";
                                [mpCtl setSimulatedFocusedClient:mpClient];
                                assert(![mpCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:mpClient]);

                                mpDoc.marked = @"";
                                if (endAct == 0) {
                                    [mpCtl commitComposition:mpClient];
                                } else if (endAct == 1) {
                                    [mpCtl deactivateServer:mpClient];
                                    [mpCtl activateServer:mpClient];
                                } else {
                                    [mpCtl recoverBlockedInput:nil];
                                }
                                if (switchPoint == 3) {
                                    // Seed in-memory context AFTER end/recovery action so `prepareContextIn:` executes `selectedRange` before `deliverTo:`!
                                    [mpCtl.session recordCommit:@"前置" at:0];
                                }

                                __weak Document *weakMPDoc = mpDoc;
                                void (^switchToC)(void) = ^{
                                    Document *d = weakMPDoc;
                                    if (!d) return;
                                    d.text = @"C:";
                                    d.marked = @"hao";
                                    d.clientIdentifier = (cIDMode == 0) ? @"target-C" : nil;
                                    d.throwClientIdentifier = (cIDMode == 2);
                                    d.omitMarkedRange = (cRangeMode == 1);
                                    d.unavailableMarkedRange = (cRangeMode == 2);
                                };
                                if (switchPoint == 0) {
                                    mpDoc.onTargetIDQuery = switchToC;
                                } else if (switchPoint == 1) {
                                    mpDoc.onMarkedRangeQuery = switchToC;
                                } else if (switchPoint == 2) {
                                    mpDoc.onHasMarkedTextQuery = switchToC;
                                } else {
                                    mpDoc.onSelectedRangeQuery = switchToC;
                                }

                                NSUInteger setBefore = mpDoc.setMarkedCalls;
                                NSUInteger insBefore = mpDoc.insertCalls;
                                mpDoc.turnMutations = 0;
                                BOOL r1 = [mpCtl handleEvent:keyDownEvent(0, @"n", 0, gSimEventClock + 0.04) client:mpClient];
                                mpDoc.turnMutations = 0;
                                BOOL r2 = [mpCtl handleEvent:keyDownEvent(0, @"i", 0, gSimEventClock + 0.06) client:mpClient];
                                assert(!r1 && !r2);
                                assert([mpDoc.text isEqual:@"C:"] && [mpDoc.marked isEqual:@"hao"]);
                                assert(mpDoc.setMarkedCalls == setBefore && mpDoc.insertCalls == insBefore);
                            }
                        }
                    }
                }
            }

            // Explicit session-end and user-controllable recovery paths when queries fail long-term:
            //   0 = query recovers (`unavailableMarkedRange` cleared on NSTextInputClient)
            //   1 = `commitComposition:` explicit session end
            //   2 = `deactivateServer:` + `activateServer:` (e.g. input-source switch)
            //   3 = user-controllable menu action `recoverBlockedInput:` (verifying menu item visibility too!)
            for (int recMode = 0; recMode < 4; ++recMode) {
                Document *iDoc = [Document new];
                iDoc.text = @"A:";
                NoHasMarkedTextClientProxy *iProxy = [NoHasMarkedTextClientProxy new];
                iProxy.target = iDoc;
                id<IMKTextInput> iClient = (recMode == 0) ? (id<IMKTextInput>)iDoc : (id<IMKTextInput>)iProxy;
                QingInputController *iCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                           ranker:(SmartRanker *)[StubRanker new]
                                                                                         learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                            modes:nil
                                                                                           client:iClient];
                [iCtl activateServer:iClient];
                for (NSString *ch in @[@"d", @"a", @"n"]) {
                    iDoc.turnMutations = 0;
                    assert([iCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:iClient]);
                }
                [iCtl setSimulatedFocusedClient:nil];
                assert(![iCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:iClient]);
                iDoc.clientIdentifier = @"field-B";
                iDoc.text = @"B:";
                iDoc.marked = @"shi";
                [iCtl setSimulatedFocusedClient:iClient];
                assert(![iCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.02) client:iClient]);

                NSMenu *activeMenu = [iCtl menu];
                assert([activeMenu.itemArray.firstObject.title isEqual:@"恢复当前窗口输入"]);

                // Equal-length commit ("B:一二三") under permanent query failure (`throwMarkedRangeCount = 8`):
                iDoc.text = @"B:一二三";
                iDoc.marked = @"";
                iDoc.throwMarkedRangeCount = 8;
                NSUInteger setBefore = iDoc.setMarkedCalls;
                NSUInteger insBefore = iDoc.insertCalls;
                assert(![iCtl handleEvent:keyDownEvent(0, @"x", 0, gSimEventClock + 0.04) client:iClient]);
                assert(![iCtl handleEvent:keyDownEvent(0, @"y", 0, gSimEventClock + 0.06) client:iClient]);
                assert(iDoc.setMarkedCalls == setBefore && iDoc.insertCalls == insBefore);

                if (recMode == 0) {
                    iDoc.throwMarkedRangeCount = 0;
                } else if (recMode == 1) {
                    [iCtl commitComposition:iClient];
                } else if (recMode == 2) {
                    [iCtl deactivateServer:iClient];
                    [iCtl activateServer:iClient];
                } else {
                    [iCtl recoverBlockedInput:nil];
                }
                iDoc.turnMutations = 0;
                assert([iCtl handleEvent:keyDownEvent(0, @"n", 0, gSimEventClock + 0.08) client:iClient]);
                assert([iDoc.marked isEqual:@"n"] && iDoc.setMarkedCalls == setBefore + 1);
                iDoc.turnMutations = 0;
                assert([iCtl handleEvent:keyDownEvent(0, @"i", 0, gSimEventClock + 0.10) client:iClient]);
                assert([iDoc.marked isEqual:@"ni"] && iDoc.setMarkedCalls == setBefore + 2);
                for (NSString *ch in @[@"h", @"a", @"o", @" "]) {
                    iDoc.turnMutations = 0;
                    assert([iCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.12) client:iClient]);
                }
                assert([iDoc.text isEqual:@"B:一二三你好"] && !iDoc.marked.length && iDoc.insertCalls == insBefore + 1);
            }

            // (xviii) Audit M3 Complete Commit-Pause Matrix Under Unconfirmed Focus & Unconfirmed Range:
            // Test normal pinyin ("shijie"), quickText (";", ";rq"), character mode (Tab), and revision mode (Shift+Tab)
            // against Space, Digits 1..8, Mouse click, Return, KeypadEnter, and ALL 13 Chinese punctuation marks (including ';')!
            for (int mode = 0; mode < 4; ++mode) {
                Document *pDocA = [Document new];
                pDocA.text = @"A:";
                Document *pDocB = [Document new];
                pDocB.text = @"B:";
                pDocB.omitMarkedRange = YES;
                QingInputController *p3Ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                            ranker:nil
                                                                                          learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                             modes:nil
                                                                                            client:(id<IMKTextInput>)pDocA];
                p3Ctl.session.quickText = [[QuickText alloc] initWithFile:nil];
                [p3Ctl activateServer:pDocA];
                [p3Ctl setSimulatedFocusedClient:nil];

                NSString *seed = (mode == 1) ? @";rq" : @"shijie";
                for (NSUInteger i = 0; i < seed.length; ++i) {
                    NSString *ch = [seed substringWithRange:NSMakeRange(i, 1)];
                    pDocB.turnMutations = 0;
                    gSimEventClock += 0.02;
                    assert([p3Ctl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock) client:pDocB]);
                }
                if (mode == 2) {
                    // Enter Tab character-by-character partial selection mode
                    pDocB.turnMutations = 0;
                    assert([p3Ctl handleEvent:keyDownEvent(kVK_Tab, @"\t", 0, gSimEventClock + 0.02) client:pDocB]);
                } else if (mode == 3) {
                    // Enter Shift+Tab revision mode
                    pDocB.turnMutations = 0;
                    assert([p3Ctl handleEvent:keyDownEvent(kVK_Tab, @"\t", NSEventModifierFlagShift, gSimEventClock + 0.02) client:pDocB]);
                }

                // Every commit trigger MUST be paused (`insertCalls == 0`, `pDocB.text == @"B:"`)!
                NSArray<NSString *> *punctAndKeys = @[@" ", @"1", @"2", @";", @",", @".", @"?", @"!", @":", @"(", @")", @"[", @"]", @"<", @">", @"\\"];
                for (NSString *kStr in punctAndKeys) {
                    pDocB.turnMutations = 0;
                    gSimEventClock += 0.02;
                    assert([p3Ctl handleEvent:keyDownEvent(0, kStr, 0, gSimEventClock) client:pDocB]);
                    assert([pDocB.text isEqual:@"B:"] && pDocB.insertCalls == 0);
                }
                for (NSNumber *retCode in @[@(kVK_Return), @(kVK_ANSI_KeypadEnter)]) {
                    pDocB.turnMutations = 0;
                    gSimEventClock += 0.02;
                    assert([p3Ctl handleEvent:keyDownEvent(retCode.unsignedIntegerValue, @"\r", 0, gSimEventClock) client:pDocB]);
                    assert([pDocB.text isEqual:@"B:"] && pDocB.insertCalls == 0);
                }
                if (p3Ctl.candidateClickHandler) {
                    p3Ctl.candidateClickHandler(0);
                    assert([pDocB.text isEqual:@"B:"] && pDocB.insertCalls == 0);
                }

                // Exit special mode if needed, recover focus, and verify single clean commit!
                if (mode == 2 || mode == 3) {
                    assert([p3Ctl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.02) client:pDocB]);
                    if (!p3Ctl.session.raw.length) {
                        for (NSUInteger i = 0; i < 6; ++i) {
                            NSString *ch = [@"shijie" substringWithRange:NSMakeRange(i, 1)];
                            pDocB.turnMutations = 0;
                            assert([p3Ctl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:pDocB]);
                        }
                    }
                }
                [p3Ctl setSimulatedFocusedClient:(id<IMKTextInput>)pDocB];
                pDocB.turnMutations = 0;
                if (mode == 0) {
                    // Verify ';' after focus recovery commits "世界；" exactly once!
                    assert([p3Ctl handleEvent:keyDownEvent(0, @";", 0, gSimEventClock + 0.03) client:pDocB]);
                    assert([pDocB.text isEqual:@"B:世界；"] && !pDocB.marked.length && pDocB.insertCalls == 1);
                } else {
                    assert([p3Ctl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.03) client:pDocB]);
                    assert(pDocB.text.length > 2 && !pDocB.marked.length && pDocB.insertCalls == 1);
                }
            }

            // (xix) Audit Mac Static Medium 1 & 2:
            // 1) Independent `unresolvedMark` expiry when field B is activated and stays idle past timeout;
            // 2) `reconcileUnresolvedMarkInClient:` retains recovery record when 1st read returns nil/throws on substring,
            //    preserving both own-mark cleanup and foreign-mark protection on the 2nd key!
            {
                Document *eDocA = [Document new];
                eDocA.text = @"A:";
                Document *eDocB = [Document new];
                eDocB.text = @"B:";
                QingInputController *eCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                           ranker:(SmartRanker *)[StubRanker new]
                                                                                         learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                            modes:nil
                                                                                           client:(id<IMKTextInput>)eDocA];
                [eCtl.session setValue:@0.05 forKey:@"contextIdleTimeout"];
                [eCtl activateServer:eDocA];
                controllerType(eCtl, eDocA, @"dan");
                [eCtl setSimulatedFocusedClient:nil];
                eDocA.throwNextMarkedRange = YES;
                [eCtl commitComposition:eDocA];
                assert([eCtl.session hasUnresolvedMarkForClient:eDocA] && [eCtl.session.unresolvedMarkText isEqual:@"dan"]);

                // Activate B and stay completely idle past 0.05s timeout
                [eCtl activateServer:eDocB];
                assert([eCtl.session hasUnresolvedMarkForClient:eDocA]);
                [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.12]];
                assert(![eCtl.session hasUnresolvedMarkForClient:eDocA] && eCtl.session.unresolvedMarkText == nil);

                // Returning to A when A now holds a new foreign mark "dan" does NOT treat it as an expired orphan mark
                [eCtl activateServer:eDocA];
                assert(![eCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.02) client:eDocA]);
                assert([eDocA.marked isEqual:@"dan"]);
            }
            for (int isForeignOnRetry = 0; isForeignOnRetry <= 1; ++isForeignOnRetry) {
                for (int throwSub = 0; throwSub <= 1; ++throwSub) {
                    Document *rDoc = [Document new];
                    rDoc.text = @"A:";
                    QingInputController *rCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                               ranker:(SmartRanker *)[StubRanker new]
                                                                                             learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                modes:nil
                                                                                               client:(id<IMKTextInput>)rDoc];
                    [rCtl activateServer:rDoc];
                    controllerType(rCtl, rDoc, @"dan");
                    [rCtl setSimulatedFocusedClient:nil];
                    rDoc.throwNextMarkedRange = YES;
                    [rCtl commitComposition:rDoc];
                    assert([rCtl.session hasUnresolvedMarkForClient:rDoc]);

                    if (isForeignOnRetry) {
                        rDoc.text = @"B:";
                        rDoc.marked = @"shi";
                    }
                    if (throwSub) rDoc.throwAttributedSubstringCount = 1;
                    else rDoc.nilAttributedSubstringCount = 1;
                    [rCtl setSimulatedFocusedClient:(id<IMKTextInput>)rDoc];
                    NSUInteger setBefore = rDoc.setMarkedCalls;

                    // 1st key: range is non-empty {2,3}, substring fails once -> returns NO AND preserves unresolvedMark!
                    assert(![rCtl handleEvent:keyDownEvent(0, @"x", 0, gSimEventClock + 0.03) client:rDoc]);
                    assert([rCtl.session hasUnresolvedMarkForClient:rDoc] && rDoc.setMarkedCalls == setBefore);

                    // 2nd key: substring is now readable!
                    if (isForeignOnRetry) {
                        assert(![rCtl handleEvent:keyDownEvent(0, @"y", 0, gSimEventClock + 0.06) client:rDoc]);
                        assert([rDoc.marked isEqual:@"shi"] && rDoc.setMarkedCalls == setBefore);
                        assert(![rCtl.session hasUnresolvedMarkForClient:rDoc]);
                    } else {
                        rDoc.turnMutations = 0;
                        assert([rCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.06) client:rDoc]);
                        assert(!rDoc.marked.length && ![rCtl.session hasUnresolvedMarkForClient:rDoc]);
                        controllerType(rCtl, rDoc, @"shijie ");
                        assert([rDoc.text isEqual:@"A:世界"] && !rDoc.marked.length);
                    }
                }
            }
            // 3) Audit Static Risk on `unresolvedMark`: when system finish left `unresolvedMark` (including when
            //    substring failed during finishIn:!) and on return `markedRange` throws or returns empty (even with
            //    out-of-span `{0,0}` selectedRange, nil `focused`, modifier keys, or transient `setMarkedText:` error),
            //    BOTH Esc and Backspace MUST still take the retract path and clear the lingering mark!
            for (int uFault = 0; uFault < 5; ++uFault) {
                for (int cancelIsDelete = 0; cancelIsDelete <= 1; ++cancelIsDelete) {
                    Document *urDoc = [Document new];
                    urDoc.text = @"A:";
                    if (uFault == 4) urDoc.omitMarkedRange = YES; // rangeSupported == NO from initial typing
                    QingInputController *urCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                ranker:(SmartRanker *)[StubRanker new]
                                                                                              learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                 modes:nil
                                                                                                client:(id<IMKTextInput>)urDoc];
                    [urCtl activateServer:urDoc];
                    controllerType(urCtl, urDoc, @"dan");
                    assert([urDoc.marked isEqual:@"dan"]);
                    [urCtl setSimulatedFocusedClient:nil];
                    if (uFault == 0) {
                        urDoc.throwMarkedRangeCount = 99;
                    } else if (uFault == 1) {
                        urDoc.throwNextMarkedRange = YES; // throws during finishIn:, then double-empty + {0,0} sel on return!
                    } else if (uFault == 2) {
                        urDoc.nilAttributedSubstringCount = 1; // substring fails during finishIn:, then range throws on return!
                    } else if (uFault == 3) {
                        urDoc.throwNextMarkedRange = YES; // nil focus after activateServer:
                    }
                    [urCtl deactivateServer:urDoc];
                    assert([urDoc.marked isEqual:@"dan"] && [urCtl.session hasUnresolvedMarkForClient:urDoc]);

                    [urCtl activateServer:urDoc];
                    if (uFault == 1) {
                        urDoc.omitMarkedRange = YES;
                        urDoc.useOverrideSelectedRange = YES;
                        urDoc.overrideSelectedRange = NSMakeRange(0, 0);
                    } else if (uFault == 2) {
                        urDoc.throwMarkedRangeCount = 99;
                    } else if (uFault == 3) {
                        urDoc.omitMarkedRangeCount = 8; // same-turn double empty across intermediate events + 1st cancel, then recovers!
                    }

                    // Intermediate modifier flags, Cmd+C, and one failed setMarkedText: MUST NOT disarm unresolvedMark!
                    [urCtl handleEvent:flagsEvent(kVK_Command, NSEventModifierFlagCommand, gSimEventClock + 0.02) client:urDoc];
                    [urCtl handleEvent:flagsEvent(kVK_Command, 0, gSimEventClock + 0.04) client:urDoc];
                    assert(![urCtl handleEvent:keyDownEvent(0, @"c", NSEventModifierFlagCommand, gSimEventClock + 0.06) client:urDoc]);
                    assert([urDoc.marked isEqual:@"dan"] && [urCtl.session hasUnresolvedMarkForClient:urDoc]);

                    NSUInteger cancelKey = cancelIsDelete ? kVK_Delete : kVK_Escape;
                    NSString *cancelCh = cancelIsDelete ? @"" : @"\x1b";
                    urDoc.failNextSetMarked = YES;
                    urDoc.turnMutations = 0;
                    assert([urCtl handleEvent:keyDownEvent(cancelKey, cancelCh, 0, gSimEventClock + 0.08) client:urDoc]);
                    assert([urDoc.marked isEqual:@"dan"] && [urCtl.session hasUnresolvedMarkForClient:urDoc]);

                    // Retry Esc / Backspace succeeds and retracts lingering "dan", then next word types cleanly!
                    urDoc.turnMutations = 0;
                    assert([urCtl handleEvent:keyDownEvent(cancelKey, cancelCh, 0, gSimEventClock + 0.10) client:urDoc]);
                    assert(!urDoc.marked.length && ![urCtl.session hasUnresolvedMarkForClient:urDoc]);

                    urDoc.throwMarkedRangeCount = 0;
                    urDoc.omitMarkedRangeCount = 0;
                    urDoc.omitMarkedRange = NO;
                    urDoc.useOverrideSelectedRange = NO;
                    [urCtl setSimulatedFocusedClient:(id<IMKTextInput>)urDoc];
                    controllerType(urCtl, urDoc, @"shijie ");
                    assert([urDoc.text isEqual:@"A:世界"] && !urDoc.marked.length);
                }
            }

            // (xx) Real macOS `IMKTextInput` (`NoHasMarkedTextClientProxy` + `uniqueClientIdentifierString`) single-window
            // acceptance flows:
            //   1) Line-wrap inline mark whitespace normalization ("dan du" -> "dan\u00A0du", "dandu", "dan\u00A0\u200Bdu")
            //      and host-converted blue text selection (`markedRange = {NSNotFound, 0}`, `selectedRange = {L, 5}`):
            //      never falsely locks `_foreignMarkClientPtr` or traps in `PausePostBlur`; cancel, Space, and Mouse commit work.
            //   2) Alternating Space and Mouse candidate commits in the same box with continuous subsequent composition.
            //   3) Menu-bar recovery via `doCommandBySelector:commandDictionary:` (`kIMKCommandClientName`) across normal focus,
            //      `_deferredUnderNilFocus`, nil focus during menu tracking, and `deactivateServer:` -> recover -> `activateServer:`,
            //      preserving second-window & cross-target active preedits untouched.
            {
                NSArray<NSString *> *wrappedMarks = @[@"dan\u00A0du", @"dandu", @"dan\u00A0\u200Bdu"];
                for (NSString *normMark in wrappedMarks) {
                    for (int fallbackInit = 0; fallbackInit <= 1; ++fallbackInit) {
                        for (int act = 0; act < 3; ++act) {
                            Document *lwDoc = [Document new];
                            lwDoc.text = @"行尾";
                            lwDoc.clientIdentifier = @"window-1";
                            if (fallbackInit) lwDoc.omitMarkedRangeCount = 5; // exercise fallbackCursor across all 5 keys of "dandu"
                            NoHasMarkedTextClientProxy *lwProxy = [NoHasMarkedTextClientProxy new];
                            lwProxy.target = lwDoc;
                            id<IMKTextInput> lwClient = (id<IMKTextInput>)lwProxy;
                            QingInputController *lwCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                        ranker:(SmartRanker *)[StubRanker new]
                                                                                                      learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                         modes:nil
                                                                                                        client:lwClient];
                            [lwCtl activateServer:lwClient];
                            for (NSString *ch in @[@"d", @"a", @"n", @"d", @"u"]) {
                                lwDoc.turnMutations = 0;
                                assert([lwCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:lwClient]);
                            }
                            NSString *wantDandu = lwCtl.session.items.firstObject.text;
                            assert(wantDandu.length > 0);

                            // Simulate contenteditable line-wrap whitespace normalization on "dan du"
                            lwDoc.marked = normMark;
                            if (act < 2) {
                                [lwCtl setSimulatedFocusedClient:nil];
                                assert(![lwCtl handleEvent:flagsEvent(kVK_Shift, NSEventModifierFlagShift, gSimEventClock + 0.03) client:lwClient]);
                                [lwCtl setSimulatedFocusedClient:lwClient];
                            } else {
                                // Keep panel visible on screen while forcing click-time mark ownership reconciliation
                                [lwCtl setValue:@YES forKey:@"_deferredUnderNilFocus"];
                            }

                            if (act == 0) {
                                // Backspace edits once, Escape cancels, then "nihao " composes and commits cleanly!
                                lwDoc.turnMutations = 0;
                                assert([lwCtl handleEvent:keyDownEvent(kVK_Delete, @"", 0, gSimEventClock + 0.04) client:lwClient]);
                                assert([lwCtl.session.raw isEqual:@"dand"] && lwDoc.marked.length > 0);
                                lwDoc.turnMutations = 0;
                                assert([lwCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.05) client:lwClient]);
                                assert(!lwDoc.marked.length && !lwCtl.session.raw.length);
                                for (NSString *ch in @[@"n", @"i", @"h", @"a", @"o", @" "]) {
                                    lwDoc.turnMutations = 0;
                                    assert([lwCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.06) client:lwClient]);
                                }
                                assert([lwDoc.text isEqual:@"行尾你好"] && !lwDoc.marked.length);
                            } else if (act == 1) {
                                // Space commit -> continue composing "nihao "
                                lwDoc.turnMutations = 0;
                                assert([lwCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.04) client:lwClient]);
                                assert([lwDoc.text isEqual:[@"行尾" stringByAppendingString:wantDandu]] && !lwDoc.marked.length);
                                for (NSString *ch in @[@"n", @"i", @"h", @"a", @"o", @" "]) {
                                    lwDoc.turnMutations = 0;
                                    assert([lwCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.06) client:lwClient]);
                                }
                                assert([lwDoc.text isEqual:[[@"行尾" stringByAppendingString:wantDandu] stringByAppendingString:@"你好"]] && !lwDoc.marked.length);
                            } else {
                                // Mouse candidate click -> continue composing "nihao " -> Mouse candidate click on "shijie"
                                assert(lwCtl.candidateClickHandler != nil);
                                lwDoc.turnMutations = 0;
                                lwCtl.candidateClickHandler(0);
                                assert([lwDoc.text isEqual:[@"行尾" stringByAppendingString:wantDandu]] && !lwDoc.marked.length);
                                for (NSString *ch in @[@"n", @"i", @"h", @"a", @"o", @" "]) {
                                    lwDoc.turnMutations = 0;
                                    assert([lwCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.06) client:lwClient]);
                                }
                                for (NSString *ch in @[@"s", @"h", @"i", @"j", @"i", @"e"]) {
                                    lwDoc.turnMutations = 0;
                                    assert([lwCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.08) client:lwClient]);
                                }
                                assert(lwCtl.candidateClickHandler != nil);
                                lwDoc.turnMutations = 0;
                                lwCtl.candidateClickHandler(0);
                                NSString *wantFull = [[[@"行尾" stringByAppendingString:wantDandu] stringByAppendingString:@"你好"] stringByAppendingString:@"世界"];
                                assert([lwDoc.text isEqual:wantFull] && !lwDoc.marked.length && lwDoc.insertCalls == 3);
                            }
                        }
                    }
                }

                // Host converted inline "dan du" into a blue plain-text selection (`markedRange = {NSNotFound, 0}`,
                // `selectedRange = {2, 5}`): Backspace is handed back to host to delete the blue selection, and "nihao " commits!
                {
                    Document *bsDoc = [Document new];
                    bsDoc.text = @"行尾";
                    bsDoc.clientIdentifier = @"window-1";
                    NoHasMarkedTextClientProxy *bsProxy = [NoHasMarkedTextClientProxy new];
                    bsProxy.target = bsDoc;
                    id<IMKTextInput> bsClient = (id<IMKTextInput>)bsProxy;
                    QingInputController *bsCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                ranker:(SmartRanker *)[StubRanker new]
                                                                                              learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                 modes:nil
                                                                                                client:bsClient];
                    [bsCtl activateServer:bsClient];
                    for (NSString *ch in @[@"d", @"a", @"n", @"d", @"u"]) {
                        bsDoc.turnMutations = 0;
                        assert([bsCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:bsClient]);
                    }
                    [bsCtl setSimulatedFocusedClient:nil];
                    assert(![bsCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.03) client:bsClient]);
                    // Browser replaced active mark with plain text "dandu" highlighted as normal blue selection {2, 5}
                    bsDoc.text = @"行尾dandu";
                    bsDoc.marked = @"";
                    bsDoc.useOverrideSelectedRange = YES;
                    bsDoc.overrideSelectedRange = NSMakeRange(2, 5);
                    [bsCtl setSimulatedFocusedClient:bsClient];

                    // Backspace reconciles dropped mark as Gone and hands Backspace to host to delete blue selection!
                    assert(![bsCtl handleEvent:keyDownEvent(kVK_Delete, @"", 0, gSimEventClock + 0.04) client:bsClient]);
                    assert(!bsCtl.session.hasActiveComposition && !bsCtl.candidatesVisible);
                    bsDoc.text = @"行尾";
                    bsDoc.useOverrideSelectedRange = NO;
                    for (NSString *ch in @[@"n", @"i", @"h", @"a", @"o", @" "]) {
                        bsDoc.turnMutations = 0;
                        assert([bsCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.06) client:bsClient]);
                    }
                    assert([bsDoc.text isEqual:@"行尾你好"] && !bsDoc.marked.length);
                }

                // Menu-bar recovery via `doCommandBySelector:commandDictionary:` (`kIMKCommandClientName`) across 4 states
                // + independent second window preservation + cross-target protection:
                for (int menuState = 0; menuState < 4; ++menuState) {
                    for (int switchedToTarget2 = 0; switchedToTarget2 <= 1; ++switchedToTarget2) {
                        Document *w1Doc = [Document new];
                        w1Doc.text = @"一窗:";
                        w1Doc.clientIdentifier = @"window-1";
                        NoHasMarkedTextClientProxy *w1Proxy = [NoHasMarkedTextClientProxy new];
                        w1Proxy.target = w1Doc;
                        id<IMKTextInput> w1Client = (id<IMKTextInput>)w1Proxy;
                        QingInputController *w1Ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                    ranker:(SmartRanker *)[StubRanker new]
                                                                                                  learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                     modes:nil
                                                                                                    client:w1Client];

                        Document *w2Doc = [Document new];
                        w2Doc.text = @"二窗:";
                        w2Doc.clientIdentifier = @"window-2";
                        NoHasMarkedTextClientProxy *w2Proxy = [NoHasMarkedTextClientProxy new];
                        w2Proxy.target = w2Doc;
                        id<IMKTextInput> w2Client = (id<IMKTextInput>)w2Proxy;
                        QingInputController *w2Ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                    ranker:(SmartRanker *)[StubRanker new]
                                                                                                  learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                     modes:nil
                                                                                                    client:w2Client];

                        [w2Ctl activateServer:w2Client];
                        for (NSString *ch in @[@"h", @"a", @"o"]) {
                            w2Doc.turnMutations = 0;
                            assert([w2Ctl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:w2Client]);
                        }
                        assert([w2Doc.text isEqual:@"二窗:"] && [w2Doc.marked isEqual:@"hao"]);
                        NSUInteger w2SetBefore = w2Doc.setMarkedCalls;
                        NSUInteger w2InsBefore = w2Doc.insertCalls;

                        [w1Ctl activateServer:w1Client];
                        for (NSString *ch in @[@"d", @"a", @"n"]) {
                            w1Doc.turnMutations = 0;
                            assert([w1Ctl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:w1Client]);
                        }
                        [w1Ctl setSimulatedFocusedClient:nil];
                        assert(![w1Ctl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.03) client:w1Client]);
                        w1Doc.marked = @"shi"; // trigger foreign-mark guard on window-1
                        [w1Ctl setSimulatedFocusedClient:w1Client];
                        assert(![w1Ctl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.04) client:w1Client]);

                        // User clears original mark in window-1 and clicks "恢复当前窗口输入" via IMK command dictionary
                        w1Doc.marked = @"";
                        NSMenu *m = [w1Ctl menu];
                        NSMenuItem *recItem = m.itemArray.firstObject;
                        assert([recItem.title isEqual:@"恢复当前窗口输入"]);
                        NSDictionary *cmdDict = @{
                            (NSString *)kIMKCommandMenuItemName: recItem,
                            (NSString *)kIMKCommandClientName: w1Client,
                        };
                        if (menuState == 1) {
                            // `_deferredUnderNilFocus == YES` right before menu click
                            [w1Ctl setSimulatedFocusedClient:nil];
                            assert(![w1Ctl handleEvent:flagsEvent(kVK_Command, NSEventModifierFlagCommand, gSimEventClock + 0.05) client:w1Client]);
                            [w1Ctl setValue:@YES forKey:@"_deferredUnderNilFocus"];
                            [w1Ctl setSimulatedFocusedClient:w1Client];
                        } else if (menuState == 2) {
                            // `self.client` is nil during menu popup tracking while `kIMKCommandClientName` supplies `w1Client`
                            [w1Ctl setSimulatedFocusedClient:nil];
                        } else if (menuState == 3) {
                            // Menu popup deactivated session, then menu close re-activates `w1Client`
                            [w1Ctl deactivateServer:w1Client];
                        }

                        [w1Ctl recoverBlockedInput:cmdDict];

                        if (menuState == 2) {
                            [w1Ctl setSimulatedFocusedClient:w1Client];
                        } else if (menuState == 3) {
                            [w1Ctl activateServer:w1Client];
                        }

                        if (switchedToTarget2) {
                            w1Doc.text = @"切框:";
                            w1Doc.marked = @"hao";
                            w1Doc.clientIdentifier = @"window-2";
                            NSUInteger sBefore = w1Doc.setMarkedCalls;
                            NSUInteger iBefore = w1Doc.insertCalls;
                            assert(![w1Ctl handleEvent:keyDownEvent(0, @"n", 0, gSimEventClock + 0.08) client:w1Client]);
                            assert(![w1Ctl handleEvent:keyDownEvent(0, @"i", 0, gSimEventClock + 0.10) client:w1Client]);
                            assert([w1Doc.text isEqual:@"切框:"] && [w1Doc.marked isEqual:@"hao"]);
                            assert(w1Doc.setMarkedCalls == sBefore && w1Doc.insertCalls == iBefore);
                        } else {
                            for (NSString *ch in @[@"n", @"i", @"h", @"a", @"o", @" "]) {
                                w1Doc.turnMutations = 0;
                                assert([w1Ctl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.08) client:w1Client]);
                            }
                            assert([w1Doc.text isEqual:@"一窗:你好"] && !w1Doc.marked.length);
                        }
                        // Second window's text and active preedit remain 100% untouched!
                        assert([w2Doc.text isEqual:@"二窗:"] && [w2Doc.marked isEqual:@"hao"]);
                        assert(w2Doc.setMarkedCalls == w2SetBefore && w2Doc.insertCalls == w2InsBefore);
                    }
                }
            }

            // (xxi) Cross-target ownership verification under identical preedit text, offset, length, and NBSP separators:
            //   Field A ("window-1", text "行尾") types "dandu" (preedit at {2, 6}), then the SAME proxy switches target ID
            //   ("window-1" -> "window-2", "window-1" -> nil, nil -> "window-2", or "window-1" -> throwing ID) to Field B
            //   (text "二窗", holding identical-offset/length "dan\u00A0du", "dan du", "dandu", "hao\u00A0ni", or empty ""):
            //   Across BOTH post-blur and zero-blur switches, mid-RPC switches, and ALL 8 operations (Space, Mouse click,
            //   Digit 1, Escape, Backspace, commitComposition:, deactivateServer:, Secure Event Input), Field B MUST NEVER
            //   receive A's candidate or have its preedit cleared (`insertCalls == 0`, `setMarkedCalls == 0`).
            {
                NSArray<NSString *> *bMarks = @[@"dan\u00A0du", @"dan du", @"dandu", @"hao\u00A0ni", @""];
                for (int hasMarkAPI = 0; hasMarkAPI <= 1; ++hasMarkAPI) {
                    for (int idCase = 0; idCase < 4; ++idCase) {
                        for (NSString *bMark in bMarks) {
                            for (int blurMode = 0; blurMode < 3; ++blurMode) {
                                // blurMode: 0 = zero-blur silent target switch, 1 = post-blur key/click reconcile,
                                //           2 = mid-reconcile switch inside `onMarkedRangeQuery`
                                for (int op = 0; op < 8; ++op) {
                                    if (blurMode == 2 && bMark.length == 0) continue;
                                    Document *tDoc = [Document new];
                                    tDoc.text = @"行尾";
                                    tDoc.clientIdentifier = (idCase == 2) ? nil : @"window-1";
                                    NoHasMarkedTextClientProxy *tProxy = nil;
                                    id<IMKTextInput> tClient = (id<IMKTextInput>)tDoc;
                                    if (!hasMarkAPI) {
                                        tProxy = [NoHasMarkedTextClientProxy new];
                                        tProxy.target = tDoc;
                                        tClient = (id<IMKTextInput>)tProxy;
                                    }
                                    LearnedWords *tLearn = [[LearnedWords alloc] initWithPath:@":memory:"];
                                    QingInputController *tCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                               ranker:(SmartRanker *)[StubRanker new]
                                                                                                             learning:tLearn
                                                                                                                modes:nil
                                                                                                               client:tClient];
                                    simulatedSecureInput = NO;
                                    [tCtl activateServer:tClient];
                                    for (NSString *ch in @[@"d", @"a", @"n", @"d", @"u"]) {
                                        tDoc.turnMutations = 0;
                                        assert([tCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:tClient]);
                                    }
                                    assert(tCtl.candidatesVisible && tCtl.candidateClickHandler != nil);
                                    void (^savedClick)(NSInteger) = tCtl.candidateClickHandler;

                                    if (blurMode == 1) {
                                        if (op == 1) {
                                            // Keep panel visible so click handler executes full interactive ownership verification
                                            [tCtl setValue:@YES forKey:@"_deferredUnderNilFocus"];
                                        } else {
                                            [tCtl setSimulatedFocusedClient:nil];
                                            assert(![tCtl handleEvent:flagsEvent(kVK_Shift, NSEventModifierFlagShift, gSimEventClock + 0.03) client:tClient]);
                                            [tCtl setSimulatedFocusedClient:tClient];
                                        }
                                    } else if (blurMode == 2) {
                                        [tCtl setValue:@YES forKey:@"_deferredUnderNilFocus"];
                                    }

                                    __weak Document *weakTDoc = tDoc;
                                    void (^applySwitchToB)(void) = ^{
                                        Document *d = weakTDoc;
                                        if (!d) return;
                                        d.text = @"二窗";
                                        d.marked = bMark;
                                        if (idCase == 0 || idCase == 2) {
                                            d.clientIdentifier = @"window-2";
                                        } else if (idCase == 1) {
                                            d.clientIdentifier = nil;
                                        } else {
                                            d.throwClientIdentifier = YES;
                                        }
                                    };
                                    if (blurMode == 2) {
                                        tDoc.onMarkedRangeQuery = applySwitchToB;
                                    } else {
                                        applySwitchToB();
                                    }

                                    NSUInteger setBefore = tDoc.setMarkedCalls;
                                    NSUInteger insBefore = tDoc.insertCalls;
                                    tDoc.turnMutations = 0;

                                    if (op == 0) {
                                        BOOL handled = [tCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.05) client:tClient];
                                        if (idCase < 3 && (bMark.length > 0 || !hasMarkAPI)) assert(!handled);
                                    } else if (op == 1) {
                                        savedClick(0);
                                    } else if (op == 2) {
                                        [tCtl handleEvent:keyDownEvent(0, @"1", 0, gSimEventClock + 0.05) client:tClient];
                                    } else if (op == 3) {
                                        [tCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.05) client:tClient];
                                    } else if (op == 4) {
                                        [tCtl handleEvent:keyDownEvent(kVK_Delete, @"", 0, gSimEventClock + 0.05) client:tClient];
                                    } else if (op == 5) {
                                        [tCtl commitComposition:tClient];
                                    } else if (op == 6) {
                                        [tCtl deactivateServer:tClient];
                                    } else {
                                        if (blurMode == 2) tDoc.onMarkedRangeQuery = nil, applySwitchToB();
                                        simulatedSecureInput = YES;
                                        assert(![tCtl handleEvent:keyDownEvent(0, @"x", 0, gSimEventClock + 0.05) client:tClient]);
                                        simulatedSecureInput = NO;
                                    }

                                    assert([tDoc.text isEqual:@"二窗"]);
                                    assert([tDoc.marked isEqual:bMark]);
                                    assert(tDoc.insertCalls == insBefore && tDoc.setMarkedCalls == setBefore);
                                    assert(![tLearn rank:@[] input:@"dandu"].count);
                                }
                            }
                        }
                    }
                }

                // Unresolved-mark cross-target protection & context isolation when B holds identical-offset "dan\u00A0du":
                {
                    Document *uDoc = [Document new];
                    uDoc.text = @"行尾";
                    uDoc.clientIdentifier = @"window-1";
                    NoHasMarkedTextClientProxy *uProxy = [NoHasMarkedTextClientProxy new];
                    uProxy.target = uDoc;
                    id<IMKTextInput> uClient = (id<IMKTextInput>)uProxy;
                    QingInputController *uCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                               ranker:(SmartRanker *)[StubRanker new]
                                                                                             learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                modes:nil
                                                                                               client:uClient];
                    [uCtl activateServer:uClient];
                    for (NSString *ch in @[@"n", @"i", @"h", @"a", @"o", @" "]) {
                        uDoc.turnMutations = 0;
                        assert([uCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:uClient]);
                    }
                    assert([uDoc.text isEqual:@"行尾你好"] && [uCtl.session.context isEqual:@"你好"]);

                    // Silent switch to "window-2" at identical cursor offset 4 purges context!
                    uDoc.text = @"二窗前缀";
                    uDoc.clientIdentifier = @"window-2";
                    [uCtl.session prepareContextIn:uClient];
                    assert(!uCtl.session.context.length);

                    // Now leave an unresolvedMark for "dandu" on "window-1", then switch to "window-2" with "dan\u00A0du":
                    uDoc.text = @"行尾";
                    uDoc.clientIdentifier = @"window-1";
                    [uCtl activateServer:uClient];
                    for (NSString *ch in @[@"d", @"a", @"n", @"d", @"u"]) {
                        uDoc.turnMutations = 0;
                        assert([uCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:uClient]);
                    }
                    [uCtl setSimulatedFocusedClient:nil];
                    uDoc.throwNextMarkedRange = YES;
                    [uCtl commitComposition:uClient];
                    assert([uCtl.session hasUnresolvedMarkForClient:uClient]);

                    uDoc.text = @"二窗";
                    uDoc.marked = @"dan\u00A0du";
                    uDoc.clientIdentifier = @"window-2";
                    [uCtl setSimulatedFocusedClient:uClient];
                    NSUInteger sBefore = uDoc.setMarkedCalls;
                    NSUInteger iBefore = uDoc.insertCalls;
                    assert(![uCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.04) client:uClient]);
                    assert(![uCtl handleEvent:keyDownEvent(kVK_Delete, @"", 0, gSimEventClock + 0.06) client:uClient]);
                    assert(![uCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.08) client:uClient]);
                    assert([uDoc.text isEqual:@"二窗"] && [uDoc.marked isEqual:@"dan\u00A0du"]);
                    assert(uDoc.setMarkedCalls == sBefore && uDoc.insertCalls == iBefore);
                }
            }
        }
        docA.text = @"A:你好单独";
        docA.marked = @"";

        // 3f (M4). Late ranking arriving after focus already moved to another client (before activateServer:)
        // must NOT mutate the invalidated session's candidates, while hiding palettes cleanly.
        [ctl activateServer:docA];
        controllerType(ctl, docA, @"shijie");
        NSString *firstBefore = ctl.session.items.firstObject.text;
        assert(firstBefore.length > 0 && ctl.candidatesVisible);
        [ctl setSimulatedFocusedClient:(id<IMKTextInput>)docB];
        __block BOOL appliedLate = NO;
        ctl.session.refreshCandidates(^{ appliedLate = YES; });
        assert(!appliedLate && !ctl.candidatesVisible && [ctl.session.items.firstObject.text isEqual:firstBefore]);

        // 3g (P1). Standalone punctuation commit does not open an empty SQLite write transaction.
        assert(![ctl.session hasPendingLearningForCommit:NO]);
        [ctl activateServer:docA];
        docA.turnMutations = 0;
        assert([ctl handleEvent:keyDownEvent(0, @",", 0, 10.0) client:docA]);
        assert([docA.text isEqual:@"A:你好单独，"]);

        // 3h. Real macOS `IMKInputSession_Modern` ephemeral-nonce regression (`NSProcessInfo.globallyUniqueString`
        // returning a fresh string on every `-uniqueClientIdentifierString` call, with no `-hasMarkedText`):
        //   (1) Cold-started `QingInputController` WITHOUT a prior `activateServer:` call composes multi-syllable
        //       Chinese ("xianzaishurubuliaozhongwen ") cleanly and calibrates once (2 calls total, 0 per key thereafter).
        //   (2) Line-wrap NBSP ("dan\u00A0du"), mouse candidate click, Secure Input retraction, and foreign-mark
        //       protection + automatic/manual recovery when the inline mark clears (`{NSNotFound, 0}` vs `{NSNotFound, NSNotFound}`).
        {
            Document *imkDoc = [Document new];
            imkDoc.text = @"";
            RealIMKNonceClientProxy *imkProxy = [RealIMKNonceClientProxy new];
            imkProxy.target = imkDoc;
            id<IMKTextInput> imkClient = (id<IMKTextInput>)imkProxy;
            QingInputController *imkCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                         ranker:(SmartRanker *)[StubRanker new]
                                                                                       learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                          modes:nil
                                                                                         client:imkClient];
            // Cold start directly into `handleEvent:` without `activateServer:` (exact live `launchd` cold-start path):
            NSString *phrase = @"xianzaishurubuliaozhongwen ";
            for (NSUInteger i = 0; i < phrase.length; ++i) {
                NSString *ch = [phrase substringWithRange:NSMakeRange(i, 1)];
                imkDoc.turnMutations = 0;
                assert([imkCtl handleEvent:keyDownEvent(0, ch, 0, 11.0 + i * 0.02) client:imkClient]);
            }
            assert([imkDoc.text isEqual:@"现在输入不了中文"] && !imkDoc.marked.length);
            NSUInteger callsAfterPhrase1 = imkProxy.identifierCalls;
            // Custom non-Apple nonce stream uses bounded 2-sample checks per target read (O(1)/key),
            // while real Apple `_IPMDServerClientWrapper*` below makes 0 calls.
            assert(callsAfterPhrase1 >= 5 && callsAfterPhrase1 <= 5 + 6 * phrase.length);

            // Real Apple `_IPMDServerClientWrapper*` class prefix is statically recognized with ZERO XPC identifier calls:
            {
                Document *sysDoc = [Document new];
                sysDoc.text = @"";
                _IPMDServerClientWrapperTestMock *sysWrapper = [_IPMDServerClientWrapperTestMock new];
                sysWrapper.target = sysDoc;
                id<IMKTextInput> sysClient = (id<IMKTextInput>)sysWrapper;
                QingInputController *sysCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                             ranker:(SmartRanker *)[StubRanker new]
                                                                                           learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                              modes:nil
                                                                                             client:sysClient];
                for (NSUInteger i = 0; i < phrase.length; ++i) {
                    NSString *ch = [phrase substringWithRange:NSMakeRange(i, 1)];
                    sysDoc.turnMutations = 0;
                    assert([sysCtl handleEvent:keyDownEvent(0, ch, 0, 11.5 + i * 0.01) client:sysClient]);
                }
                assert([sysDoc.text isEqual:@"现在输入不了中文"] && !sysDoc.marked.length);
                assert(sysWrapper.identifierCalls == 0);
            }

            // Line-wrap NBSP under blur/refocus on real IMK nonce session:
            for (NSString *ch in @[@"d", @"a", @"n", @"d", @"u"]) {
                imkDoc.turnMutations = 0;
                assert([imkCtl handleEvent:keyDownEvent(0, ch, 0, 12.0) client:imkClient]);
            }
            [imkCtl setSimulatedFocusedClient:nil];
            assert(![imkCtl handleEvent:keyDownEvent(0, @" ", 0, 12.1) client:imkClient]);
            imkDoc.marked = @"dan\u00A0du";
            [imkCtl setSimulatedFocusedClient:imkClient];
            imkDoc.turnMutations = 0;
            assert([imkCtl handleEvent:keyDownEvent(0, @" ", 0, 12.2) client:imkClient]);
            assert([imkDoc.text isEqual:@"现在输入不了中文单独"] && !imkDoc.marked.length);

            // Secure Event Input retracts active inline mark cleanly without false target mismatch:
            for (NSString *ch in @[@"n", @"i"]) {
                imkDoc.turnMutations = 0;
                assert([imkCtl handleEvent:keyDownEvent(0, ch, 0, 12.3) client:imkClient]);
            }
            assert([imkDoc.marked isEqual:@"ni"]);
            simulatedSecureInput = YES;
            imkDoc.turnMutations = 0;
            assert(![imkCtl handleEvent:keyDownEvent(0, @"h", 0, 12.4) client:imkClient]);
            assert(!imkDoc.marked.length && [imkDoc.text isEqual:@"现在输入不了中文单独"]);
            simulatedSecureInput = NO;

            // If a web editor ever mutates marked text into a non-matching foreign mark during blur,
            // it stays protected while present (`len > 0`) or while XPC fails (`{NSNotFound, NSNotFound}`),
            // and automatically unlocks as soon as the inline session clears (`{NSNotFound, 0}`):
            for (NSString *ch in @[@"d", @"a", @"n"]) {
                imkDoc.turnMutations = 0;
                assert([imkCtl handleEvent:keyDownEvent(0, ch, 0, 13.0) client:imkClient]);
            }
            [imkCtl setSimulatedFocusedClient:nil];
            assert(![imkCtl handleEvent:keyDownEvent(0, @" ", 0, 13.1) client:imkClient]);
            imkDoc.marked = @"other";
            [imkCtl setSimulatedFocusedClient:imkClient];
            NSUInteger setBefore = imkDoc.setMarkedCalls;
            assert(![imkCtl handleEvent:keyDownEvent(0, @" ", 0, 13.2) client:imkClient]);
            assert([imkDoc.marked isEqual:@"other"] && imkDoc.setMarkedCalls == setBefore);

            // XPC failure (`{NSNotFound, NSNotFound}`) fails safe:
            imkDoc.marked = @"";
            imkDoc.unavailableMarkedRange = YES;
            assert(![imkCtl handleEvent:keyDownEvent(0, @"h", 0, 13.3) client:imkClient]);
            assert(!imkDoc.marked.length && imkDoc.setMarkedCalls == setBefore);

            // Once XPC succeeds and inline session is genuinely empty (`{NSNotFound, 0}`), typing resumes immediately!
            imkDoc.unavailableMarkedRange = NO;
            for (NSString *ch in @[@"h", @"a", @"o", @" "]) {
                imkDoc.turnMutations = 0;
                assert([imkCtl handleEvent:keyDownEvent(0, ch, 0, 13.4) client:imkClient]);
            }
            assert([imkDoc.text isEqual:@"现在输入不了中文单独好"] && !imkDoc.marked.length);

            // Real `_IMKServerLegacy` wrapper reconnect & spurious `activateServer:` -> `deactivateServer:` race:
            //   (a) Controller initialized with `imkClient` (`wrapper_1`), then `_IMKServerLegacy` reuses the controller
            //       with a brand-new `_IPMDServerClientWrapperLegacy` instance `imkClient2` (`!= imkClient`) while
            //       `IMKInputController.client` stays frozen at `wrapper_1` or `nil`.
            //   (b) Chrome/WeChat emits `activateServer:` followed 5ms later by `deactivateServer:`, then sends keystrokes
            //       on `imkClient2` without a second `activateServer:`.
            [imkCtl setSimulatesServerClientTracking:YES];
            Document *imkDoc2 = [Document new];
            imkDoc2.text = @"";
            RealIMKNonceClientProxy *imkProxy2 = [RealIMKNonceClientProxy new];
            imkProxy2.target = imkDoc2;
            id<IMKTextInput> imkClient2 = (id<IMKTextInput>)imkProxy2;

            [imkCtl activateServer:imkClient2];
            [imkCtl deactivateServer:imkClient2];
            assert(!imkCtl.session.clientActive);

            // Late ranking arriving while deactivated must be dropped with 0 out-of-band IPC:
            __block BOOL staleLateRan = NO;
            imkCtl.session.refreshCandidates(^{ staleLateRan = YES; });
            assert(!staleLateRan);

            // Typing directly into `imkClient2` after spurious `deactivateServer:` composes from Key 1:
            NSString *phrase2 = @"zhetaijiqiyeshiyiyang ";
            for (NSUInteger i = 0; i < phrase2.length; ++i) {
                NSString *ch = [phrase2 substringWithRange:NSMakeRange(i, 1)];
                imkDoc2.turnMutations = 0;
                assert([imkCtl handleEvent:keyDownEvent(0, ch, 0, 14.0 + i * 0.02) client:imkClient2]);
            }
            assert([imkDoc2.text isEqual:@"这台机器也是一样"] && !imkDoc2.marked.length);
            assert(imkProxy2.identifierCalls >= 5 && imkProxy2.identifierCalls <= 8 + 6 * phrase2.length);
        }

        // 3i. Non-sticky target-ID verification when initial reads straddle a real cross-field switch:
        //   Covers both `window-1 -> window-A` (first two reads differ, then stabilize on `window-A`) and
        //   `window-1 -> window-X -> window-A` (three distinct initial reads before stabilizing on `window-A`),
        //   with and without `activateServer:`, across both multi-letter ("dandu") and 1-letter ("d") compositions:
        //   (1) Switching `window-A -> window-2` (where B holds "二窗" and identical-offset NBSP `dan\u00A0du` or `d`)
        //       MUST block Space, Mouse click, Digit 1, Escape, Backspace, commitComposition:, deactivateServer:,
        //       and Secure Event Input (`insertCalls == 0`, `setMarkedCalls == 0`).
        //   (2) Staying in `window-A` with line-wrap NBSP `dan\u00A0du` commits "行尾单独" via Space or Mouse click
        //       and continues typing normally.
        {
            NSArray<NSArray<NSString *> *> *initialScripts = @[
                @[@"window-1", @"window-A"],
                @[@"window-1", @"window-X", @"window-A"],
                @[@"window-A", @"window-B", @"window-A", @"window-B", @"window-A"],
                @[@"W1", @"W2", @"W3", @"W4", @"window-A"],
            ];
            for (NSArray<NSString *> *script in initialScripts) {
                for (int coldStart = 0; coldStart <= 1; ++coldStart) {
                    for (int hasMarkAPI = 0; hasMarkAPI <= 1; ++hasMarkAPI) {
                        for (int singleChar = 0; singleChar <= 1; ++singleChar) {
                            for (int op = 0; op < 8; ++op) {
                                Document *sDoc = [Document new];
                                sDoc.text = @"行尾";
                                sDoc.scriptedClientIdentifiers = [script mutableCopy];
                                NoHasMarkedTextClientProxy *sProxy = nil;
                                id<IMKTextInput> sClient = (id<IMKTextInput>)sDoc;
                                if (!hasMarkAPI) {
                                    sProxy = [NoHasMarkedTextClientProxy new];
                                    sProxy.target = sDoc;
                                    sClient = (id<IMKTextInput>)sProxy;
                                }
                                LearnedWords *sLearn = [[LearnedWords alloc] initWithPath:@":memory:"];
                                QingInputController *sCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                           ranker:(SmartRanker *)[StubRanker new]
                                                                                                         learning:sLearn
                                                                                                            modes:nil
                                                                                                           client:sClient];
                                simulatedSecureInput = NO;
                                if (!coldStart) {
                                    [sCtl activateServer:sClient];
                                }
                                NSArray<NSString *> *keys = singleChar ? @[@"d"] : @[@"d", @"a", @"n", @"d", @"u"];
                                for (NSString *ch in keys) {
                                    sDoc.turnMutations = 0;
                                    assert([sCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:sClient]);
                                }
                                assert([sDoc.clientIdentifier isEqual:@"window-A"]);
                                assert(sCtl.candidatesVisible && sCtl.candidateClickHandler != nil);
                                void (^savedClick)(NSInteger) = sCtl.candidateClickHandler;

                                // Simulate transient focus loss & target switch to `window-2` with matching offset & NBSP preedit:
                                if (op == 1) {
                                    [sCtl setValue:@YES forKey:@"_deferredUnderNilFocus"];
                                } else {
                                    [sCtl setSimulatedFocusedClient:nil];
                                    assert(![sCtl handleEvent:flagsEvent(kVK_Shift, NSEventModifierFlagShift, gSimEventClock + 0.03) client:sClient]);
                                    [sCtl setSimulatedFocusedClient:sClient];
                                }
                                NSString *bMark = singleChar ? @"d" : @"dan\u00A0du";
                                sDoc.text = @"二窗";
                                sDoc.marked = bMark;
                                sDoc.clientIdentifier = @"window-2";

                                NSUInteger setBefore = sDoc.setMarkedCalls;
                                NSUInteger insBefore = sDoc.insertCalls;
                                sDoc.turnMutations = 0;

                                if (op == 0) {
                                    assert(![sCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.05) client:sClient]);
                                } else if (op == 1) {
                                    savedClick(0);
                                } else if (op == 2) {
                                    assert(![sCtl handleEvent:keyDownEvent(0, @"1", 0, gSimEventClock + 0.05) client:sClient]);
                                } else if (op == 3) {
                                    assert(![sCtl handleEvent:keyDownEvent(kVK_Escape, @"\x1b", 0, gSimEventClock + 0.05) client:sClient]);
                                } else if (op == 4) {
                                    assert(![sCtl handleEvent:keyDownEvent(kVK_Delete, @"", 0, gSimEventClock + 0.05) client:sClient]);
                                } else if (op == 5) {
                                    [sCtl commitComposition:sClient];
                                } else if (op == 6) {
                                    [sCtl deactivateServer:sClient];
                                } else {
                                    simulatedSecureInput = YES;
                                    assert(![sCtl handleEvent:keyDownEvent(0, @"x", 0, gSimEventClock + 0.05) client:sClient]);
                                    simulatedSecureInput = NO;
                                }

                                assert([sDoc.text isEqual:@"二窗"]);
                                assert([sDoc.marked isEqual:bMark]);
                                assert(sDoc.insertCalls == insBefore && sDoc.setMarkedCalls == setBefore);
                            }
                        }

                        // Same-target line-wrap NBSP in `window-A` after initial `window-1 -> ... -> window-A` switch
                        // commits cleanly via BOTH Space (commitViaClick == 0) and Mouse click (commitViaClick == 1)
                        // and continues subsequent Chinese composition without lockup:
                        for (int commitViaClick = 0; commitViaClick <= 1; ++commitViaClick) {
                            Document *aDoc = [Document new];
                            aDoc.text = @"行尾";
                            aDoc.scriptedClientIdentifiers = [script mutableCopy];
                            NoHasMarkedTextClientProxy *aProxy = nil;
                            id<IMKTextInput> aClient = (id<IMKTextInput>)aDoc;
                            if (!hasMarkAPI) {
                                aProxy = [NoHasMarkedTextClientProxy new];
                                aProxy.target = aDoc;
                                aClient = (id<IMKTextInput>)aProxy;
                            }
                            QingInputController *aCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                       ranker:(SmartRanker *)[StubRanker new]
                                                                                                     learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                        modes:nil
                                                                                                       client:aClient];
                            if (!coldStart) [aCtl activateServer:aClient];
                            for (NSString *ch in @[@"d", @"a", @"n", @"d", @"u"]) {
                                aDoc.turnMutations = 0;
                                assert([aCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:aClient]);
                            }
                            void (^clickCand)(NSInteger) = aCtl.candidateClickHandler;
                            assert(clickCand != nil);
                            aDoc.marked = @"dan\u00A0du";
                            if (commitViaClick) {
                                [aCtl setValue:@YES forKey:@"_deferredUnderNilFocus"];
                                aDoc.turnMutations = 0;
                                clickCand(0);
                            } else {
                                [aCtl setSimulatedFocusedClient:nil];
                                assert(![aCtl handleEvent:flagsEvent(kVK_Shift, NSEventModifierFlagShift, gSimEventClock + 0.03) client:aClient]);
                                [aCtl setSimulatedFocusedClient:aClient];
                                aDoc.turnMutations = 0;
                                assert([aCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.04) client:aClient]);
                            }
                            assert([aDoc.text isEqual:@"行尾单独"] && !aDoc.marked.length);
                            for (NSString *ch in @[@"n", @"i", @"h", @"a", @"o", @" "]) {
                                aDoc.turnMutations = 0;
                                assert([aCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:aClient]);
                            }
                            assert([aDoc.text isEqual:@"行尾单独你好"] && !aDoc.marked.length);
                        }
                    }
                }
            }

            // Explicit pre-input sequences (`A -> B -> A -> B -> A` alternating AND 7-distinct `W1..W6 -> window-A`
            // exceeding the 5-nonce threshold BEFORE typing "dandu" in stable `window-A`), followed by switching to `window-2`:
            NSArray<NSArray<NSString *> *> *preInputScripts = @[
                @[@"window-A", @"window-B", @"window-A", @"window-B", @"window-A"],
                @[@"W1", @"W2", @"W3", @"W4", @"W5", @"W6", @"window-A"],
            ];
            for (NSArray<NSString *> *preScript in preInputScripts) {
                for (int commitViaClick = 0; commitViaClick <= 1; ++commitViaClick) {
                    Document *altDoc = [Document new];
                    altDoc.text = @"行尾";
                    altDoc.scriptedClientIdentifiers = [preScript mutableCopy];
                    id<IMKTextInput> altClient = (id<IMKTextInput>)altDoc;
                    QingInputController *altCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                 ranker:(SmartRanker *)[StubRanker new]
                                                                                               learning:[[LearnedWords alloc] initWithPath:@":memory:"]
                                                                                                  modes:nil
                                                                                                 client:altClient];
                    while (altDoc.scriptedClientIdentifiers.count > 0) {
                        (void)[altCtl.session queryTargetSnapshotInClient:altClient];
                    }
                    assert([altDoc.clientIdentifier isEqual:@"window-A"]);
                    [altCtl activateServer:altClient];
                    for (NSString *ch in @[@"d", @"a", @"n", @"d", @"u"]) {
                        altDoc.turnMutations = 0;
                        assert([altCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:altClient]);
                    }
                    void (^altClick)(NSInteger) = altCtl.candidateClickHandler;
                    assert(altClick != nil);
                    if (commitViaClick) {
                        [altCtl setValue:@YES forKey:@"_deferredUnderNilFocus"];
                    } else {
                        [altCtl setSimulatedFocusedClient:nil];
                        assert(![altCtl handleEvent:flagsEvent(kVK_Shift, NSEventModifierFlagShift, gSimEventClock + 0.03) client:altClient]);
                        [altCtl setSimulatedFocusedClient:altClient];
                    }
                    altDoc.text = @"二窗";
                    altDoc.marked = @"dan\u00A0du";
                    altDoc.clientIdentifier = @"window-2";
                    NSUInteger setB = altDoc.setMarkedCalls, insB = altDoc.insertCalls;
                    if (commitViaClick) {
                        altClick(0);
                    } else {
                        assert(![altCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.04) client:altClient]);
                    }
                    assert([altDoc.text isEqual:@"二窗"] && [altDoc.marked isEqual:@"dan\u00A0du"]);
                    assert(altDoc.insertCalls == insB && altDoc.setMarkedCalls == setB);
                }
            }
        }

        // 3j. Pre-mutation TOCTOU regression: target switches specifically during `deliverTo:`'s FINAL `markedRange`
        // query (after `reconcileDeferredMarkInClient:` and `deliverTo:`'s entry target check already saw `window-1`):
        //   Covers BOTH full commits ("单独" via Space, Mouse click, Digit 1, Punctuation) AND partial selections
        //   (picking 1-char "单" leaving "du" via Digit key or Mouse click), across zero-blur and post-blur paths,
        //   with and without `-hasMarkedText`, and target switching `window-1 -> window-2`, `window-1 -> nil`, or
        //   `window-1 -> throwing`:
        //   Field B ("二窗" + `dan\u00A0du` / `hao\u00A0ni` / `""`) MUST receive ZERO `insertText:` and ZERO `setMarkedText:`,
        //   and if Field B holds a live preedit, subsequent keys on Field B remain guarded until B's preedit clears.
        {
            NSArray<NSString *> *bMarks = @[@"dan\u00A0du", @"hao\u00A0ni", @""];
            for (int hasMarkAPI = 0; hasMarkAPI <= 1; ++hasMarkAPI) {
                for (int bIDMode = 0; bIDMode < 3; ++bIDMode) {
                    for (NSString *bMark in bMarks) {
                        for (int postBlur = 0; postBlur <= 1; ++postBlur) {
                            // action: 0 = Space full commit, 1 = Mouse click full commit,
                            //         2 = Digit 1 full commit, 3 = Punctuation ',' full commit,
                            //         4 = Partial 1-char pick via Digit key, 5 = Partial 1-char pick via Mouse click,
                            //         6 = Punctuation '!' full commit with default paging enabled
                            for (int action = 0; action < 7; ++action) {
                                Document *mDoc = [Document new];
                                mDoc.text = @"行尾";
                                mDoc.clientIdentifier = @"window-1";
                                NoHasMarkedTextClientProxy *mProxy = nil;
                                id<IMKTextInput> mClient = (id<IMKTextInput>)mDoc;
                                if (!hasMarkAPI) {
                                    mProxy = [NoHasMarkedTextClientProxy new];
                                    mProxy.target = mDoc;
                                    mClient = (id<IMKTextInput>)mProxy;
                                }
                                LearnedWords *mLearn = [[LearnedWords alloc] initWithPath:@":memory:"];
                                InputModes *modes = [[InputModes alloc] initWithDefaults:nil];
                                if (action == 3) modes.pagingKeys = QPPageOriginal;
                                QingInputController *mCtl = [[QingInputController alloc] initForTestingWithEngine:engine
                                                                                                           ranker:(SmartRanker *)[StubRanker new]
                                                                                                         learning:mLearn
                                                                                                            modes:modes
                                                                                                           client:mClient];
                                [mCtl activateServer:mClient];
                                for (NSString *ch in @[@"d", @"a", @"n", @"d", @"u"]) {
                                    mDoc.turnMutations = 0;
                                    assert([mCtl handleEvent:keyDownEvent(0, ch, 0, gSimEventClock + 0.02) client:mClient]);
                                }
                                NSInteger partialIdx = NSNotFound;
                                for (NSUInteger ci = 0; ci < MIN((NSUInteger)8, mCtl.session.items.count); ++ci) {
                                    Candidate *cand = mCtl.session.items[ci];
                                    if (cand.consumed > 0 && cand.consumed < mCtl.session.raw.length) {
                                        partialIdx = (NSInteger)ci;
                                        break;
                                    }
                                }
                                assert(partialIdx != NSNotFound);
                                void (^clickHandler)(NSInteger) = mCtl.candidateClickHandler;
                                assert(clickHandler != nil);

                                if (postBlur) {
                                    if (action == 1 || action == 5) {
                                        [mCtl setValue:@YES forKey:@"_deferredUnderNilFocus"];
                                    } else {
                                        [mCtl setSimulatedFocusedClient:nil];
                                        assert(![mCtl handleEvent:flagsEvent(kVK_Shift, NSEventModifierFlagShift, gSimEventClock + 0.03) client:mClient]);
                                        [mCtl setSimulatedFocusedClient:mClient];
                                    }
                                }

                                // In `postBlur == 1`, `reconcileDeferredMarkInClient:` queries `markedRange` once first
                                // (while still on `window-1` with intact `"dandu"`), and `deliverTo:` queries `markedRange`
                                // on the 2nd call! In `postBlur == 0`, `deliverTo:`'s `markedRange` is the 1st call!
                                __block NSUInteger triggerOnMarkedQuery = postBlur ? 2 : 1;
                                __weak Document *weakMDoc = mDoc;
                                __block void (^installHook)(void) = nil;
                                void (^markedHook)(void) = ^{
                                    Document *d = weakMDoc;
                                    if (!d) return;
                                    if (triggerOnMarkedQuery > 1) {
                                        --triggerOnMarkedQuery;
                                        d.onMarkedRangeQuery = installHook;
                                        return;
                                    }
                                    d.text = @"二窗";
                                    d.marked = bMark;
                                    if (bIDMode == 0) {
                                        d.clientIdentifier = @"window-2";
                                    } else if (bIDMode == 1) {
                                        d.clientIdentifier = nil;
                                    } else {
                                        d.throwClientIdentifier = YES;
                                    }
                                };
                                installHook = markedHook;
                                mDoc.onMarkedRangeQuery = markedHook;

                                NSUInteger setBefore = mDoc.setMarkedCalls;
                                NSUInteger insBefore = mDoc.insertCalls;
                                mDoc.turnMutations = 0;

                                if (action == 0) {
                                    assert(![mCtl handleEvent:keyDownEvent(0, @" ", 0, gSimEventClock + 0.05) client:mClient]);
                                } else if (action == 1) {
                                    clickHandler(0);
                                } else if (action == 2) {
                                    assert(![mCtl handleEvent:keyDownEvent(0, @"1", 0, gSimEventClock + 0.05) client:mClient]);
                                } else if (action == 3 || action == 6) {
                                    NSString *punctuation = action == 3 ? @"," : @"!";
                                    assert(![mCtl handleEvent:keyDownEvent(0, punctuation, 0, gSimEventClock + 0.05) client:mClient]);
                                } else if (action == 4) {
                                    NSString *digit = [NSString stringWithFormat:@"%ld", (long)(partialIdx + 1)];
                                    assert(![mCtl handleEvent:keyDownEvent(0, digit, 0, gSimEventClock + 0.05) client:mClient]);
                                } else {
                                    clickHandler(partialIdx);
                                }

                                // Verify the switch actually fired inside `deliverTo:`'s `markedRange` and was blocked:
                                assert([mDoc.text isEqual:@"二窗"]);
                                assert([mDoc.marked isEqual:bMark]);
                                assert(mDoc.insertCalls == insBefore && mDoc.setMarkedCalls == setBefore);
                                assert(![mLearn rank:@[] input:@"dandu"].count);
                                assert(![mLearn rank:@[] input:@"dan"].count);

                                // If Field B has a live preedit, subsequent keystrokes must NOT overwrite B's preedit either:
                                if (bMark.length > 0 && bIDMode < 2) {
                                    mDoc.turnMutations = 0;
                                    assert(![mCtl handleEvent:keyDownEvent(0, @"n", 0, gSimEventClock + 0.07) client:mClient]);
                                    assert([mDoc.text isEqual:@"二窗"] && [mDoc.marked isEqual:bMark]);
                                    assert(mDoc.insertCalls == insBefore && mDoc.setMarkedCalls == setBefore);
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    QPTestSecureInputHook = NULL;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        @try {
            assert(argc == 2);
            Engine *engine = [[Engine alloc] initWithPath:@(argv[1])];
            assert(engine);
            checkComposition(engine);
            checkController(engine);
            checkLayout();
            puts("Client composition, controller lifecycle, paging and screen geometry OK");
        } @catch (NSException *e) {
            fprintf(stderr, "Uncaught NSException in ClientTests: %s: %s\n",
                    e.name.UTF8String ?: "(null)", e.reason.UTF8String ?: "(null)");
            fflush(stderr);
            _Exit(1);
        }
    }
}
