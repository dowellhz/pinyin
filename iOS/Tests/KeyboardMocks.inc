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

// The mock completes synchronously. On a device a second mark can overtake this call.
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

@interface FakeUIKey : UIKey {
@public
    NSString *_customChars;
    UIKeyModifierFlags _customFlags;
    UIKeyboardHIDUsage _customCode;
}
@end

@implementation FakeUIKey
- (NSString *)characters { return _customChars ?: @""; }
- (NSString *)charactersIgnoringModifiers { return (_customChars ?: @"").lowercaseString; }
- (UIKeyModifierFlags)modifierFlags { return _customFlags; }
- (UIKeyboardHIDUsage)keyCode { return _customCode; }
@end

@interface FakeUIPress : UIPress {
@public
    UIKey *_customKey;
    UIPressPhase _customPhase;
}
@end

@implementation FakeUIPress
- (UIKey *)key { return _customKey; }
- (UIPressPhase)phase { return _customPhase; }
@end

static void sendHardwarePress(UIResponder *target,
                              NSString *chars,
                              UIKeyModifierFlags flags,
                              UIKeyboardHIDUsage code) {
    FakeUIKey *k = [FakeUIKey new];
    k->_customChars = chars;
    k->_customFlags = flags;
    k->_customCode = code;
    FakeUIPress *p = [FakeUIPress new];
    p->_customKey = k;
    NSSet<UIPress *> *set = [NSSet setWithObject:p];
    p->_customPhase = UIPressPhaseBegan;
    [target pressesBegan:set withEvent:(UIPressesEvent * _Nonnull)nil];
    p->_customPhase = UIPressPhaseEnded;
    [target pressesEnded:set withEvent:(UIPressesEvent * _Nonnull)nil];
}
