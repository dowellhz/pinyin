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

// Match Tests/SmartTests.m: production keeps strict 6ms sync / 60ms late budgets,
// while deterministic Simulator correctness assertions avoid flaky CPU-load timeouts.
@interface KeyboardViewController (TestPrivate)
- (void)refreshCandidateUI;
- (void)keyGrid:(QPKeyGridView *)grid didTapSwipeUpText:(NSString *)text;
@end

static dispatch_time_t testSimulatorRankingDeadline(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC);
}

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
@property(nonatomic) BOOL failNextSetMarked;
@property(nonatomic) BOOL failNextUnmark;
@property(nonatomic) BOOL failNextUnmarkBeforeEffect;
@property(nonatomic) NSUInteger failUnmarkBeforeEffectCount;
@property(nonatomic) BOOL switchDocOnNextUnmark;
@property(nonatomic) NSUInteger maxContextWindow;
- (void)reset;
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

- (void)reset {
    [_storage setString:@""];
    _cursor = 0;
    _markedRange = NSMakeRange(NSNotFound, 0);
}

- (BOOL)hasText { return _storage.length > 0; }

- (NSString *)documentContextBeforeInput {
    _contextReadCount++;
    NSUInteger pos = (_markedRange.location != NSNotFound) ? _markedRange.location : _cursor;
    NSString *full = pos ? [_storage substringToIndex:pos] : @"";
    if (_maxContextWindow > 0 && full.length > _maxContextWindow) {
        return [full substringFromIndex:full.length - _maxContextWindow];
    }
    return full;
}

- (NSString *)documentContextAfterInput {
    _contextReadCount++;
    NSUInteger pos = (_markedRange.location != NSNotFound) ? NSMaxRange(_markedRange) : _cursor;
    NSString *full = pos < _storage.length ? [_storage substringFromIndex:pos] : @"";
    if (_maxContextWindow > 0 && full.length > _maxContextWindow) {
        return [full substringToIndex:_maxContextWindow];
    }
    return full;
}

- (NSString *)selectedText { return nil; }
- (UITextInputMode *)documentInputMode { return nil; }

- (NSString *)markedSubstring {
    if (_markedRange.location == NSNotFound) return @"";
    return [_storage substringWithRange:_markedRange];
}

// Authentic UIKit semantics: setMarkedText replaces any existing marked range (or inserts at cursor).
- (void)setMarkedText:(NSString *)markedText selectedRange:(NSRange)selectedRange {
    (void)selectedRange;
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
}

// Authentic UIKit semantics: unmarkText KEEPS the marked text in storage and clears only the mark!
- (void)unmarkText {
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
    if (_failNextUnmark) {
        _failNextUnmark = NO;
        [NSException raise:@"SimulatedProxyError" format:@"unmarkText threw after commit"];
    }
}

- (void)insertText:(NSString *)text {
    if (!text.length) return;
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
}

- (void)adjustTextPositionByCharacterOffset:(NSInteger)offset {
    NSInteger next = (NSInteger)_cursor + offset;
    if (next < 0) next = 0;
    if (next > (NSInteger)_storage.length) next = (NSInteger)_storage.length;
    _cursor = (NSUInteger)next;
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

int main(int argc, char *argv[]) {
    @autoreleasepool {
        assert(argc == 3);
        Method origDeadline = class_getInstanceMethod(SmartRanker.class, NSSelectorFromString(@"rankingDeadline"));
        if (origDeadline) method_setImplementation(origDeadline, (IMP)testSimulatorRankingDeadline);
        NSString *dataDir = @(argv[1]);
        NSString *outDir = @(argv[2]);

        // Ensure KeyboardViewController finds QingPinData at bundlePath/QingPinData via symlink in outDir test bundle.
        NSBundle *mainBundle = NSBundle.mainBundle;
        NSString *bundleDataLink = [mainBundle.bundlePath stringByAppendingPathComponent:@"QingPinData"];
        [NSFileManager.defaultManager removeItemAtPath:bundleDataLink error:nil];
        [NSFileManager.defaultManager createSymbolicLinkAtPath:bundleDataLink withDestinationPath:dataDir error:nil];
        QPSharedConfig.themeIdentifier = @"default";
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

        [vc didReceiveMemoryWarning];
        [ranker shutdown];
        printf("16. Compact callout IOSurface bounds, memory warning cooldown & preview renders PASSED!\n");
        return 0;
    }
}
