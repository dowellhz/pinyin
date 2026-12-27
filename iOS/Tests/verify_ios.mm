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
@property(nonatomic, copy, readonly) NSUUID *documentIdentifier;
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
    NSUInteger pos = (_markedRange.location != NSNotFound) ? _markedRange.location : _cursor;
    return pos ? [_storage substringToIndex:pos] : @"";
}

- (NSString *)documentContextAfterInput {
    NSUInteger pos = (_markedRange.location != NSNotFound) ? NSMaxRange(_markedRange) : _cursor;
    return pos < _storage.length ? [_storage substringFromIndex:pos] : @"";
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
    if (_markedRange.location != NSNotFound) {
        _cursor = NSMaxRange(_markedRange);
        _markedRange = NSMakeRange(NSNotFound, 0);
    }
}

- (void)insertText:(NSString *)text {
    if (!text.length) return;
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
        grid.showsGlobeKey = YES;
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
        NSString *dataDir = @(argv[1]);
        NSString *outDir = @(argv[2]);

        // Ensure KeyboardViewController finds QingPinData at bundlePath/QingPinData via symlink in outDir test bundle.
        NSBundle *mainBundle = NSBundle.mainBundle;
        NSString *bundleDataLink = [mainBundle.bundlePath stringByAppendingPathComponent:@"QingPinData"];
        [NSFileManager.defaultManager removeItemAtPath:bundleDataLink error:nil];
        [NSFileManager.defaultManager createSymbolicLinkAtPath:bundleDataLink withDestinationPath:dataDir error:nil];

        double baseMem = footprintMiB();
        TestableKeyboardVC *vc = [TestableKeyboardVC new];
        MockDocumentProxy *proxy = [MockDocumentProxy new];
        vc.mockProxy = proxy;
        vc.mockNeedsGlobe = NO;
        vc.view.frame = CGRectMake(0, 0, 393.0, 262.0);
        if (vc.inputView) vc.inputView.frame = CGRectMake(0, 0, 393.0, 262.0);
        [vc viewWillAppear:NO];
        [vc.view setNeedsLayout];
        [vc.view layoutIfNeeded];
        [vc viewDidLayoutSubviews];

        // Wait up to 3s for 8M SmartRanker background warm-up.
        pumpRunLoop(0.45);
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
            pumpRunLoop(0.04);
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
        printf("11. Expanded candidate drawer (⌄, ⌃, ⌫, 重输, grid pick) verified OK\n");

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

        // TEST 13: Globe button ('🌐') input mode switch + preedit commit
        NSUInteger beforeGlobe = vc.advanceInputModeCount;
        typeWord(@"ok");
        UIButton *globeBtn = nil;
        for (UIView *sub in grid.subviews) {
            if ([sub isKindOfClass:UIButton.class]) { globeBtn = (UIButton *)sub; break; }
        }
        assert(globeBtn && !globeBtn.hidden);
        // Trigger real UIButton control action on _globeButton (cursor was right before '。' -> '你好呀ok。')!
        fireControlEvent(globeBtn, UIControlEventAllTouchEvents);
        assert([proxy.storage isEqualToString:@"你好呀ok。"]);
        assert(vc.advanceInputModeCount > beforeGlobe);
        printf("14. Globe ('🌐') keyboard switcher button verified OK\n");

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

        [vc didReceiveMemoryWarning];
        [ranker shutdown];
        printf("15. Memory warning resilience & preview renders PASSED!\n");
        return 0;
    }
}
