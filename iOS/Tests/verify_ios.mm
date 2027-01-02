#import <UIKit/UIKit.h>
#import <mach/mach.h>
#import <sqlite3.h>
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
#import "QPMarkedAnchor.h"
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
@interface QPThemeGalleryViewController : UIViewController
- (instancetype)initWithPreviewProvider:(UIImage *(^)(NSString *identifier, BOOL dark))provider;
@end

@interface KeyboardViewController (TestPrivate)
- (BOOL)isSecureProxy;
- (void)refreshCandidateUI;
- (void)dismissActionToast;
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

#include "RankingMocks.inc"

static double footprintMiB(void) {
    struct task_vm_info info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return info.phys_footprint / 1048576.0;
    }
    return -1.0;
}

#pragma mark - Faithful Stateful iOS UITextDocumentProxy Implementation

#include "KeyboardMocks.inc"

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

#include "MarkedAnchorTests.inc"

static int runVerifyIOSMain(int argc, char *argv[]) {
    @autoreleasepool {
        assert(argc == 3);
        verifyMarkedAnchorLifetime();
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
        NSURL *shared = [isolatedRoot URLByAppendingPathComponent:@"settings-test"];
        NSString *hostSuite = [isolatedSuite stringByAppendingString:@".host"];
        [QPSharedConfig configureTestingContainerRoot:shared suiteName:hostSuite];
        assert([QPSharedConfig prepareHostSettings]);
        QPSharedConfig.learningPaused = YES;
        QPSharedConfig.correctionsEnabled = NO;
        QPSharedConfig.themeIdentifier = @"Typewriter";
        QPSharedConfig.keyboardLayoutMode = QPKeyboardLayout9Key;
        assert(QPSharedConfig.lastHostWriteSucceeded);
        [QPSharedConfig configureTestingContainerRoot:shared suiteName:isolatedSuite];
        LearnedWords *testStore = [QPSharedConfig openLearnedStore];
        assert(testStore && [testStore erase]);
        [testStore record:@{@"nihao":@"你好"}];
        assert([testStore rank:@[] input:@"nihao"].count);
        assert([QPSharedConfig applyHostSettingsToStore:testStore] && testStore.paused);
        assert(!QPSharedConfig.correctionsEnabled && QPSharedConfig.keyboardLayoutMode == QPKeyboardLayout9Key);
        assert([QPSharedConfig.themeIdentifier isEqual:@"Typewriter"]);
        QPSharedConfig.themeIdentifier = @"default";
        assert([QPSharedConfig applyHostSettingsToStore:testStore]);
        assert([QPSharedConfig.themeIdentifier isEqual:@"default"]);
        [QPSharedConfig configureTestingContainerRoot:shared suiteName:hostSuite];
        assert([QPSharedConfig prepareHostSettings] && QPSharedConfig.learningPaused);
        QPSharedConfig.learningPaused = NO;
        assert([QPSharedConfig requestLearningErase]);
        [QPSharedConfig configureTestingContainerRoot:shared suiteName:isolatedSuite];
        sqlite3 *lockDB = NULL;
        assert(sqlite3_open(QPSharedConfig.learnedDatabaseURL.path.fileSystemRepresentation, &lockDB) == SQLITE_OK);
        assert(sqlite3_exec(lockDB, "BEGIN IMMEDIATE", NULL, NULL, NULL) == SQLITE_OK);
        assert(![QPSharedConfig applyHostSettingsToStore:testStore] && testStore.paused);
        sqlite3_close(lockDB);
        assert([QPSharedConfig applyHostSettingsToStore:testStore] && !testStore.paused);
        assert(![testStore rank:@[] input:@"nihao"].count);
        [testStore record:@{@"nihao":@"你好"}];
        testStore = [QPSharedConfig openLearnedStore];
        assert([QPSharedConfig applyHostSettingsToStore:testStore]);
        assert([testStore rank:@[] input:@"nihao"].count);
        NSURL *settingsFile = [shared URLByAppendingPathComponent:@"KeyboardSettings.plist"];
        assert([@"bad" writeToURL:settingsFile atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        assert(![QPSharedConfig applyHostSettingsToStore:testStore] && testStore.paused);
        assert(![QPSharedConfig prepareHostSettings] && ![QPSharedConfig requestLearningErase]);
        testStore = nil;
        [QPSharedConfig tearDownTestingContainer];
        fprintf(stderr, "Host settings, pause, failed erase, retry and replay PASS\n");
        [QPSharedConfig configureTestingContainerRoot:isolatedRoot suiteName:isolatedSuite];
#endif

        // Ensure KeyboardViewController finds QingPinData at bundlePath/QingPinData via symlink in outDir test bundle.
        NSBundle *mainBundle = NSBundle.mainBundle;
        NSString *bundleDataLink = [mainBundle.bundlePath stringByAppendingPathComponent:@"QingPinData"];
        [NSFileManager.defaultManager removeItemAtPath:bundleDataLink error:nil];
        [NSFileManager.defaultManager createSymbolicLinkAtPath:bundleDataLink withDestinationPath:dataDir error:nil];
        assert([QPSharedConfig prepareHostSettings]);
        [QPSharedConfig configureTestingContainerRoot:isolatedRoot suiteName:isolatedSuite];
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
        Session *segmentSession = [vc valueForKey:@"_session"];
        [segmentSession purgeIdleState];
        assert([segmentSession.learning erase]);
        typeWord(@"nihaoshijie");
        NSUInteger previousMarks = proxy.setMarkedCallCount;
        tapUIButton(bar, @"cand_1");
        pumpRunLoop(0.03);
        assert(proxy.setMarkedCallCount == previousMarks + 1 && proxy.unmarkCallCount == 0);
        assert([proxy.markedSubstring isEqualToString:@"你好shi jie"]);
        assert([segmentSession.inlinePrefix isEqualToString:@"你好"] && !segmentSession.commit.length);
        assert(!segmentSession.context.length && [segmentSession hasPendingLearningForCommit:NO]);
        assert(![segmentSession.learning rank:@[] input:@"nihao"].count);
        [vc textDidChange:nil];
        assert(grid.composing && [segmentSession.raw isEqualToString:@"shijie"]);
        tapGridKey(grid, @"key_space");
        assert([proxy.storage isEqualToString:@"你好世界"]);
        assert(proxy.markedRange.location == NSNotFound && proxy.unmarkCallCount == 1);
        assert(!segmentSession.inlinePrefix.length && ![segmentSession hasPendingLearningForCommit:NO]);
        assert([segmentSession.learning rank:@[] input:@"nihao"].count);
        assert([segmentSession.learning rank:@[] input:@"shijie"].count);
        assert([segmentSession.learning erase]);
        [proxy reset];
        typeWord(@"nihaoshijie");
        tapUIButton(bar, @"cand_1");
        tapGridKey(grid, @"key_backspace");
        assert([proxy.markedSubstring hasPrefix:@"你好"]);
        tapGridKey(grid, @"key_e");
        assert([proxy.markedSubstring isEqualToString:@"你好shi jie"]);
        [(id<QPKeyGridDelegate>)vc keyGridDidSwipeClearBackspace:grid];
        assert(!proxy.storage.length && !segmentSession.inlinePrefix.length);
        assert(![segmentSession hasPendingLearningForCommit:NO]);
        assert(![segmentSession.learning rank:@[] input:@"nihao"].count);
        // A different document must never receive the prefix, tail, or an unmark.
        [proxy reset];
        typeWord(@"nihaoshijie");
        tapUIButton(bar, @"cand_1");
        [proxy reset];
        proxy.documentIdentifier = [NSUUID UUID];
        [vc textDidChange:nil];
        assert(!segmentSession.inlinePrefix.length && !segmentSession.raw.length);
        assert(!proxy.storage.length && !proxy.unmarkCallCount);
        assert(![segmentSession hasPendingLearningForCommit:NO]);
        assert(![segmentSession.learning rank:@[] input:@"nihao"].count);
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
            // Measure retained theme resources after Core Animation has finished
            // the previous frame on both sides of the comparison.
            NSHashTable<QPKeyboardTheme *> *liveThemes = [NSHashTable weakObjectsHashTable];
            [grid setNeedsDisplay];
            [grid.layer displayIfNeeded];
            [CATransaction flush];
            pumpRunLoop(0.10);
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
                    [liveThemes addObject:grid.theme];
                    [grid.layer displayIfNeeded];
                    [CATransaction flush];
                }
                @autoreleasepool {
                    pumpRunLoop(0.10);
                    printf("   Theme %s retained %.2f MiB, %lu live\n", tid.UTF8String, footprintMiB(),
                           (unsigned long)liveThemes.allObjects.count);
                }
            }
            [CATransaction flush];
            pumpRunLoop(0.10);
            double extThemedMem = footprintMiB();
            double themeDelta = extThemedMem - preThemeMem;
            printf("16. KeyboardViewController across all 6 textured themes: %.2f -> %.2f MiB (delta %+.2f MiB)\n",
                   preThemeMem, extThemedMem, themeDelta);
            fflush(stdout);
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
            tapUIButton(bar, @"cand_1");
            assert(!proxy.unmarkCallCount && [proxy.markedSubstring isEqualToString:@"你好shi jie"]);
            proxy.switchDocOnNextUnmark = YES;
            tapGridKey(grid, @"key_space");
            assert([proxy.storage isEqualToString:@"新框"] && proxy.markedRange.location == NSNotFound);
            assert(!vcSession.raw.length && !grid.composing && !vcSession.context.length && !vcSession.commit.length);
            assert(!vcSession.inlinePrefix.length && ![vcSession hasPendingLearningForCommit:NO]);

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

            [proxy reset];
            typeT9(@"64426744543");
            NSUInteger nihaoIndex = [segmentSession.items indexOfObjectPassingTest:^BOOL(Candidate *item, NSUInteger, BOOL *) {
                return item.consumed == 5 && [item.text isEqualToString:@"你好"];
            }];
            assert(nihaoIndex != NSNotFound);
            [vc candidateBar:bar didSelectCandidate:nil atIndex:nihaoIndex];
            assert([proxy.markedSubstring isEqualToString:@"你好shi jie"] && !proxy.unmarkCallCount);
            [vc textDidChange:nil];
            assert(grid.composing && [segmentSession.raw isEqualToString:@"744543"]);
            // T9 homophones share the same digits. Explicitly choose the intended suffix.
            NSUInteger worldIndex = [[segmentSession.items valueForKey:@"text"] indexOfObject:@"世界"];
            assert(worldIndex != NSNotFound);
            [vc candidateBar:bar didSelectCandidate:nil atIndex:worldIndex];
            assert([proxy.storage isEqualToString:@"你好世界"] && proxy.unmarkCallCount == 1);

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
                        assert(t9Sess.inlinePrefix.length > 0 && !t9Sess.context.length);
                        __weak MockDocumentProxy *weakP = proxy;
                        proxy.onUnmarkText = ^{
                            weakP.secureTextEntry = YES;
                        };
                        tapGridKey(grid, @"key_space");
                        assert([proxy.documentIdentifier isEqual:fixedDoc]);
                        // Turning secure during 2nd segment MUST wipe prior context & phrase join and skip learning "世界" / "你好世界"!
                        assert(t9Sess.context.length == 0);
                        assert([t9Sess.learning rank:@[] input:@"nihao"].count == 0);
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
                            // The literal and the 64th digit still share one mark until Space.
                            tapGridKey(grid, @"key_t9_6");
                            assert(proxy.markedRange.location == 0 && !proxy.unmarkCallCount);
                            assert([t9Sess.inlinePrefix isEqualToString:shownLiteral]);
                            assert([t9Sess.raw isEqualToString:@"6"] &&
                                   [proxy.markedSubstring isEqualToString:[shownLiteral stringByAppendingString:@"ni"]]);
                            tapGridKey(grid, @"key_space");
                            assert([proxy.storage isEqualToString:[shownLiteral stringByAppendingString:@"你"]] &&
                                   proxy.markedRange.location == NSNotFound);
                        } else {
                            [t9Sess clear];
                        }
                    }
                }
                // Also verify normal 63-digit -> 64th-digit continued typing when Chinese candidates ARE present:
                // keeps the Chinese prefix and remaining preedit in one mark.
                [proxy reset];
                typeT9(digits63);
                assert([t9Sess selectT9Syllable:@"mi"]);
                [vc refreshCandidateUI];
                NSString *leadingChinese = t9Sess.items.firstObject.text;
                assert([leadingChinese hasPrefix:@"米"]);
                tapGridKey(grid, @"key_t9_6"); // 64th digit!
                assert(proxy.markedRange.location == 0 && !proxy.unmarkCallCount);
                assert([t9Sess.inlinePrefix isEqualToString:leadingChinese]);
                assert([proxy.markedSubstring isEqualToString:[leadingChinese stringByAppendingString:t9Sess.preedit]]);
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

                // 2. iPad Floating (320x254), Full-Width Portrait (834x312) & Landscape (1366x356),
                // plus automatic `_heightConstraint.constant` calculation via `viewWillAppear:` / `viewDidLayoutSubviews`
                CGRect savedHostFrame = hostWindow.frame;
                CGRect savedVcFrame = vc.view.frame;
                NSLayoutConstraint *heightCon = [vc valueForKey:@"_heightConstraint"];
                assert(heightCon != nil);

                vc.testingInterfaceIdiom = @(UIUserInterfaceIdiomPad);
                // iPad 320pt Floating Keyboard
                hostWindow.frame = CGRectMake(0, 0, 320.0, 254.0);
                vc.view.frame = CGRectMake(0, 0, 320.0, 254.0);
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                [proxy reset];
                typeWord(@"nihao");
                {
                    UIGraphicsImageRendererFormat *cfmt = [UIGraphicsImageRendererFormat defaultFormat];
                    cfmt.scale = 3.0;
                    cfmt.opaque = YES;
                    UIGraphicsImageRenderer *cr = [[UIGraphicsImageRenderer alloc] initWithSize:container.bounds.size format:cfmt];
                    UIImage *cimg = [cr imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
                        [container.layer renderInContext:rctx.CGContext];
                    }];
                    assert([UIImagePNGRepresentation(cimg) writeToFile:[outDir stringByAppendingPathComponent:@"ios-ipad-floating-26.png"] atomically:YES]);
                }
                tapGridKey(grid, @"key_space");
                assert([proxy.storage isEqualToString:@"你好"]);

                // iPad Portrait (834 x 1194 screen -> _heightConstraint automatically updates to 312.0!)
                hostWindow.frame = CGRectMake(0, 0, 834.0, 1194.0);
                vc.view.frame = CGRectMake(0, 0, 834.0, 260.0);
                [vc viewDidLayoutSubviews];
                assert(fabs(heightCon.constant - 312.0) <= 0.5);
                vc.view.frame = CGRectMake(0, 1194.0 - heightCon.constant, 834.0, heightCon.constant);
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                assert(fabs(CGRectGetHeight(container.bounds) - 312.0) <= 1.0);
                assert(fabs(CGRectGetHeight(bar.frame) - 54.0) <= 1.0);

                CGFloat previousHeight = 0;
                for (NSNumber *width in @[@599, @600, @979, @980, @1032, @1376]) {
                    CGFloat w = width.doubleValue;
                    vc.view.frame = CGRectMake(0, 0, w, heightCon.constant);
                    [vc viewDidLayoutSubviews];
                    if (w == 600 || w == 980) assert(fabs(previousHeight - heightCon.constant) <= 1.0);
                    previousHeight = heightCon.constant;
                    vc.view.frame = CGRectMake(0, 0, w, heightCon.constant);
                    [vc.view setNeedsLayout];
                    [vc.view layoutIfNeeded];
                    CGRect q = keyFrameInGrid(grid, @"key_q");
                    CGRect p = keyFrameInGrid(grid, @"key_p");
                    assert(q.size.width <= 92 && fabs(CGRectGetMinX(q) + CGRectGetMaxX(p) - w) < 1);
                    if (w == 1376) {
                        assert(q.size.width >= 84 && q.size.height == 64);
                        assert([grid keyIndexAtPoint:CGPointMake(50, CGRectGetMidY(q))] == NSNotFound);
                        assert([grid keyIndexAtPoint:CGPointMake(w - 50, CGRectGetMidY(q))] == NSNotFound);
                    }
                }

                // iPad Landscape (1366 x 1024 screen -> _heightConstraint automatically updates to 356.0!)
                hostWindow.frame = CGRectMake(0, 0, 1366.0, 1024.0);
                vc.view.frame = CGRectMake(0, 0, 1366.0, 312.0);
                [vc viewDidLayoutSubviews];
                assert(fabs(heightCon.constant - 356.0) <= 0.5);
                vc.view.frame = CGRectMake(0, 1024.0 - heightCon.constant, 1366.0, heightCon.constant);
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
                {
                    UIGraphicsImageRendererFormat *efmt = [UIGraphicsImageRendererFormat defaultFormat];
                    efmt.scale = 2.0;
                    efmt.opaque = YES;
                    UIGraphicsImageRenderer *er = [[UIGraphicsImageRenderer alloc] initWithSize:container.bounds.size format:efmt];
                    UIImage *eimg = [er imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
                        [container.layer renderInContext:rctx.CGContext];
                    }];
                    assert([UIImagePNGRepresentation(eimg) writeToFile:[outDir stringByAppendingPathComponent:@"ios-ipad-expanded.png"] atomically:YES]);
                }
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

                // 5. iPad External Hardware Keyboard via full `pressesBegan:withEvent:` / `pressesEnded:withEvent:` responder pipeline:
                // - Composes 26-key Pinyin even while saved software layout is 9-Key AND synchronizes on-screen `_keyGrid.t9Layout`
                //   to 26-Key during hardware composition so on-screen `2 ABC` NEVER exists or misfires candidate #2!
                // - Verifies touch digit `'2'` (from 123 page) auto-commits top candidate + `"2"` (NEVER candidate #2),
                //   while physical hardware key `'2'` explicitly selects candidate #2!
                // - Verifies bare `Shift` press+release toggles Chinese <-> English, and `Cmd+C` commits raw preedit & passes through!
                [proxy reset];
                Session *hwSess = [vc valueForKey:@"_session"];
                assert(QPSharedConfig.keyboardLayoutMode == QPKeyboardLayout9Key && grid.t9Layout == YES);
                NSString *hwSeq = @"nihaoshijie";
                for (NSUInteger i = 0; i < hwSeq.length; ++i) {
                    NSString *ch = [hwSeq substringWithRange:NSMakeRange(i, 1)];
                    sendHardwarePress(vc, ch, 0, (UIKeyboardHIDUsage)(UIKeyboardHIDUsageKeyboardA + ([ch characterAtIndex:0] - 'a')));
                }
                pumpRunLoop(0.05);
                assert([proxy.markedSubstring isEqualToString:@"ni hao shi jie"]);
                // Screen layout MUST synchronize with 26-Key while hardware Pinyin composition is active!
                assert(hwSess.t9Mode == NO && grid.t9Layout == NO && findByID(grid, @"key_t9_2") == nil);
                sendHardwarePress(vc, @" ", 0, UIKeyboardHIDUsageKeyboardSpacebar);
                assert([proxy.storage isEqualToString:@"你好世界"] && proxy.markedRange.location == NSNotFound);
                // Software T9 immediately restores right after hardware commit!
                assert(hwSess.t9Mode == YES && grid.t9Layout == YES);
                for (NSUInteger i = 0; i < 5; ++i) {
                    NSString *d = [@"64426" substringWithRange:NSMakeRange(i, 1)];
                    tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                }
                pumpRunLoop(0.05);
                tapGridKey(grid, @"key_space");
                assert([proxy.storage isEqualToString:@"你好世界你好"]);

                // Priority #2 Audit Case: Saved layout is 9-Key, type `shi` on hardware keyboard (no Space!),
                // verify screen switched to 26-Key (no `2 ABC`), touch `123` -> `2` commits top candidate + literal `"2"` (NOT 2nd candidate!),
                // whereas hardware `2` explicitly commits 2nd candidate!
                [proxy reset];
                sendHardwarePress(vc, @"s", 0, UIKeyboardHIDUsageKeyboardS);
                sendHardwarePress(vc, @"h", 0, UIKeyboardHIDUsageKeyboardH);
                sendHardwarePress(vc, @"i", 0, UIKeyboardHIDUsageKeyboardI);
                pumpRunLoop(0.04);
                assert(!grid.t9Layout && findByID(grid, @"key_t9_2") == nil);
                NSString *topShi = [(UIButton *)findByID(bar, @"cand_0") titleForState:UIControlStateNormal];
                NSString *secondShi = [(UIButton *)findByID(bar, @"cand_1") titleForState:UIControlStateNormal];
                assert(topShi.length > 0 && secondShi.length > 0 && ![topShi isEqualToString:secondShi]);
                tapGridKey(grid, @"key_page_123");
                tapGridKey(grid, @"key_2"); // touch digit '2' -> commits topShi + "2", NEVER secondShi!
                assert([proxy.storage isEqualToString:[topShi stringByAppendingString:@"2"]]);
                tapGridKey(grid, @"key_page_拼音");
                assert(grid.t9Layout == YES);

                // Now physical hardware key '2' while composing `shi` -> explicitly commits 2nd candidate!
                [proxy reset];
                sendHardwarePress(vc, @"s", 0, UIKeyboardHIDUsageKeyboardS);
                sendHardwarePress(vc, @"h", 0, UIKeyboardHIDUsageKeyboardH);
                sendHardwarePress(vc, @"i", 0, UIKeyboardHIDUsageKeyboardI);
                pumpRunLoop(0.04);
                NSString *secondCand = [(UIButton *)findByID(bar, @"cand_1") titleForState:UIControlStateNormal];
                assert(secondCand.length > 0);
                sendHardwarePress(vc, @"2", 0, UIKeyboardHIDUsageKeyboard2);
                assert([proxy.storage isEqualToString:secondCand] && grid.t9Layout == YES);

                // Escape clears composition & restores T9; Return commits raw ASCII; ',' -> '，'
                sendHardwarePress(vc, @"n", 0, UIKeyboardHIDUsageKeyboardN);
                sendHardwarePress(vc, @"i", 0, UIKeyboardHIDUsageKeyboardI);
                assert(proxy.markedRange.location != NSNotFound && !grid.t9Layout);
                sendHardwarePress(vc, @"", 0, UIKeyboardHIDUsageKeyboardEscape);
                assert(proxy.markedRange.location == NSNotFound && [proxy.storage isEqualToString:secondCand] && grid.t9Layout);

                sendHardwarePress(vc, @"o", 0, UIKeyboardHIDUsageKeyboardO);
                sendHardwarePress(vc, @"k", 0, UIKeyboardHIDUsageKeyboardK);
                sendHardwarePress(vc, @"\r", 0, UIKeyboardHIDUsageKeyboardReturnOrEnter);
                sendHardwarePress(vc, @",", 0, UIKeyboardHIDUsageKeyboardComma);
                assert([proxy.storage isEqualToString:[secondCand stringByAppendingString:@"ok，"]]);

                // Bare Shift tap toggles Chinese -> English -> Chinese; Cmd+C commits raw preedit & passes through
                assert(!grid.englishMode);
                sendHardwarePress(vc, @"", UIKeyModifierShift, UIKeyboardHIDUsageKeyboardLeftShift);
                assert(grid.englishMode);
                sendHardwarePress(vc, @"", UIKeyModifierShift, UIKeyboardHIDUsageKeyboardLeftShift);
                assert(!grid.englishMode && grid.t9Layout);

                [proxy reset];
                sendHardwarePress(vc, @"a", 0, UIKeyboardHIDUsageKeyboardA);
                sendHardwarePress(vc, @"b", 0, UIKeyboardHIDUsageKeyboardB);
                assert([proxy.markedSubstring isEqualToString:@"ab"]);
                sendHardwarePress(vc, @"c", UIKeyModifierCommand, UIKeyboardHIDUsageKeyboardC);
                assert([proxy.storage isEqualToString:@"ab"] && proxy.markedRange.location == NSNotFound && grid.t9Layout);

                // Switch back to 26-key & restore window bounds
                tapUIButton(bar, @"cand_layout");
                pumpRunLoop(0.02);
                assert(!grid.t9Layout);
                vc.testingInterfaceIdiom = nil;
                hostWindow.frame = savedHostFrame;
                vc.view.frame = savedVcFrame;
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                [proxy reset];
            }
            printf("20. iPad full-width 26-key/T9, centered 640pt host column, uncropped theme picker & hardware keyboard verified OK\n");
        }

        // TEST 21: Phone Foldable Suite — Folded Cover (466x678 & 678x466),
        // Unfolded Inner Landscape (951x669) Split-Crease 5|5 26-Key + Dual Spacebars + UIViewReservedRegion Crease Clearance,
        // One-Hand Right/Left Docked T9 ('key_t9_dock'), Split Theme Picker, and Unfolded Inner Portrait (669x951)!
        {
            @autoreleasepool {
                CGRect savedHostFrame = hostWindow.frame;
                CGRect savedVcFrame = vc.view.frame;

                vc.testingInterfaceIdiom = @(UIUserInterfaceIdiomPhone);
                // 1. Folded Cover Portrait (466 x 678pt -> _heightConstraint automatically updates to 256pt, barH = 50pt)
                NSLayoutConstraint *heightCon = [vc valueForKey:@"_heightConstraint"];
                hostWindow.frame = CGRectMake(0, 0, 466.0, 678.0);
                vc.view.frame = CGRectMake(0, 0, 466.0, 276.0);
                [vc viewDidLayoutSubviews];
                assert(fabs(heightCon.constant - 256.0) <= 0.5);
                vc.view.frame = CGRectMake(0, 678.0 - heightCon.constant, 466.0, heightCon.constant);
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                assert(fabs(CGRectGetHeight(container.bounds) - 256.0) <= 1.0);
                assert(fabs(CGRectGetHeight(bar.frame) - 50.0) <= 1.0);
                [proxy reset];
                typeWord(@"nihao");
                {
                    UIGraphicsImageRendererFormat *cfmt = [UIGraphicsImageRendererFormat defaultFormat];
                    cfmt.scale = 3.0;
                    cfmt.opaque = YES;
                    UIGraphicsImageRenderer *cr = [[UIGraphicsImageRenderer alloc] initWithSize:container.bounds.size format:cfmt];
                    UIImage *cimg = [cr imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
                        [container.layer renderInContext:rctx.CGContext];
                    }];
                    assert([UIImagePNGRepresentation(cimg) writeToFile:[outDir stringByAppendingPathComponent:@"ios-foldable-cover-26.png"] atomically:YES]);
                }
                tapGridKey(grid, @"key_space");
                assert([proxy.storage isEqualToString:@"你好"]);

                // 2. Folded Cover Landscape (678 x 466pt -> _heightConstraint automatically updates to 204pt)
                hostWindow.frame = CGRectMake(0, 0, 678.0, 466.0);
                vc.view.frame = CGRectMake(0, 0, 678.0, 256.0);
                [vc viewDidLayoutSubviews];
                assert(fabs(heightCon.constant - 204.0) <= 0.5);
                vc.view.frame = CGRectMake(0, 466.0 - heightCon.constant, 678.0, heightCon.constant);
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                assert(fabs(CGRectGetHeight(container.bounds) - 204.0) <= 1.0);

                // 3. Unfolded Inner Portrait (669 x 951pt -> _heightConstraint automatically updates to 286pt)
                // + Audit Check: Horizontal fold region (0, 460, 669, 30) in QPThemeGalleryViewController MUST NOT produce negative card widths!
                hostWindow.frame = CGRectMake(0, 0, 669.0, 951.0);
                vc.view.frame = CGRectMake(0, 0, 669.0, 260.0);
                [vc viewDidLayoutSubviews];
                assert(fabs(heightCon.constant - 286.0) <= 0.5);
                vc.view.frame = CGRectMake(0, 951.0 - heightCon.constant, 669.0, heightCon.constant);
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                assert(fabs(CGRectGetHeight(container.bounds) - 286.0) <= 1.0);
                {
                    QPThemeGalleryViewController *gallery = [[QPThemeGalleryViewController alloc]
                        initWithPreviewProvider:^UIImage *(NSString *ident, BOOL dark) {
                            (void)ident; (void)dark;
                            return [UIImage new];
                        }];
                    gallery.view.frame = CGRectMake(0, 0, 669.0, 951.0);
                    // Horizontal fold spanning full 669pt width: cardW must remain positive (> 180pt) and all 7 cards selectable!
                    [gallery setValue:[NSValue valueWithCGRect:CGRectMake(0.0, 460.0, 669.0, 30.0)]
                               forKey:@"_simulatedFoldRegion"];
                    [gallery.view setNeedsLayout];
                    [gallery.view layoutIfNeeded];
                    [gallery viewDidLayoutSubviews];
                    NSArray<UIControl *> *gCards = [gallery valueForKey:@"_cards"];
                    assert(gCards.count == 7);
                    for (UIControl *gc in gCards) {
                        assert(CGRectGetWidth(gc.frame) >= 180.0 && CGRectGetHeight(gc.frame) >= 120.0);
                    }
                    // Now switch fold to vertical (316.5, 0, 36, 951) WITHOUT changing window width 669pt:
                    // viewDidLayoutSubviews must detect fold change and rebuild cleanly into 2 non-straddling columns!
                    [gallery setValue:[NSValue valueWithCGRect:CGRectMake(316.5, 0.0, 36.0, 951.0)]
                               forKey:@"_simulatedFoldRegion"];
                    [gallery viewDidLayoutSubviews];
                    [gallery.view layoutIfNeeded];
                    gCards = [gallery valueForKey:@"_cards"];
                    assert(gCards.count == 7);
                    assert(CGRectGetMaxX(gCards[0].frame) <= 316.5 && CGRectGetMinX(gCards[1].frame) >= 352.5);
                }

                auto captureKeyboard = ^(NSString *name) {
                    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
                    fmt.scale = 2.0;
                    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:container.bounds.size format:fmt];
                    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
                        // This test renders the extension alone. Stand in for the system backdrop.
                        [UIColor.secondarySystemBackgroundColor setFill];
                        UIRectFill(container.bounds);
                        [container.layer renderInContext:ctx.CGContext];
                    }];
                    assert([UIImagePNGRepresentation(image) writeToFile:[outDir stringByAppendingPathComponent:name] atomically:YES]);
                };

                // Inset host widths without a reserved region use the same thumb spacing.
                hostWindow.frame = CGRectMake(0, 0, 951, 669);
                for (NSNumber *width in @[@799, @800, @801, @802, @951]) {
                    CGFloat w = width.doubleValue;
                    vc.view.frame = CGRectMake(0, 0, w, 266);
                    [vc.view setNeedsLayout];
                    [vc.view layoutIfNeeded];
                    assert(heightCon.constant == 266);
                    CGRect t = keyFrameInGrid(grid, @"key_t");
                    CGRect y = keyFrameInGrid(grid, @"key_y");
                    assert(fabs(CGRectGetMinX(y) - CGRectGetMaxX(t) - (w - 616)) <= 1);
                    assert([grid keyIndexAtPoint:CGPointMake(350, CGRectGetMidY(t))] == NSNotFound);
                    for (char ch = 'a'; ch <= 'z'; ++ch) {
                        CGRect r = keyFrameInGrid(grid, [NSString stringWithFormat:@"key_%c", ch]);
                        assert(fabs(r.size.width - 54) < 0.5 && r.size.height == 45);
                        assert([grid keyIndexAtPoint:CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r))] != NSNotFound);
                    }
                    if (w == 801) {
                        captureKeyboard(@"ios-foldable-801.png");
                        UIButton *theme = (UIButton *)findByID(bar, @"cand_theme");
                        CGPoint top = CGPointMake(CGRectGetMidX([theme convertRect:theme.bounds toView:bar]), 2);
                        assert([bar hitTest:top withEvent:nil] == theme);
                    }
                }

                // 4. Unfolded Inner Landscape (951 x 669pt -> _heightConstraint automatically updates to 266pt,
                // Split-Crease 5|5 26-Key + Dual Spacebars + Candidate Bar & Expanded Drawer Crease Clearance + Toast Non-Overlap)
                hostWindow.frame = CGRectMake(0, 0, 951.0, 669.0);
                vc.view.frame = CGRectMake(0, 0, 951.0, 286.0);
                [vc viewDidLayoutSubviews];
                assert(fabs(heightCon.constant - 266.0) <= 0.5);
                vc.view.frame = CGRectMake(0, 669.0 - heightCon.constant, 951.0, heightCon.constant);
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                [vc setSimulatedFoldRegionInKeyboard:CGRectMake(457.5, 0.0, 36.0, 266.0)];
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

                // Verify full sentence typing across Left & Right split clusters, toast auto-dismissal on first key,
                // Candidate Bar & Expanded Drawer zero-crease-overlap, AND both Left & Right thumb Spacebars!
                tapUIButton(bar, @"cand_layout"); // switch to T9 -> shows toast below candidate bar
                UIView *idleToast = [vc valueForKey:@"_actionToast"];
                assert(idleToast && CGRectGetMinY(idleToast.frame) >= CGRectGetMaxY(bar.frame));
                tapUIButton(bar, @"cand_layout"); // switch back to 26-key
                [proxy reset];
                typeWord(@"nihao");
                // Toast MUST be dismissed immediately upon typing so it NEVER covers candidates!
                assert([vc valueForKey:@"_actionToast"] == nil);
                tapGridKey(grid, @"key_space"); // left thumb spacebar
                typeWord(@"shijie");
                assert([vc valueForKey:@"_actionToast"] == nil);

                // Verify NO visible candidate button in QPCandidateBarView straddles [457.5 .. 493.5] in container space!
                for (NSUInteger ci = 0; ci < 16; ++ci) {
                    UIButton *cb = (UIButton *)findByID(bar, [NSString stringWithFormat:@"cand_%lu", (unsigned long)ci]);
                    if (!cb || cb.hidden) continue;
                    CGRect inCont = [cb convertRect:cb.bounds toView:container];
                    assert(CGRectGetMaxX(inCont) <= 457.5 || CGRectGetMinX(inCont) >= 493.5);
                }
                UIScrollView *candidateScroll = [bar valueForKey:@"_scrollView"];
                for (NSNumber *offset in @[@-15, @27, @68, @135, @0]) {
                    candidateScroll.contentOffset = CGPointMake(offset.doubleValue, 0);
                    for (UIButton *button in [bar valueForKey:@"_candidateButtonPool"]) {
                        if (button.hidden) continue;
                        CGRect r = [button convertRect:button.bounds toView:container];
                        assert(CGRectGetMaxX(r) <= 457.5 || CGRectGetMinX(r) >= 493.5);
                    }
                }
                // Verify Expanded Drawer ALSO keeps every candidate cell clear of [457.5 .. 493.5]!
                tapUIButton(bar, @"cand_expand");
                assert(!exp.hidden);
                for (NSUInteger ei = 0; ei < 20; ++ei) {
                    UIButton *eb = (UIButton *)findByID(exp, [NSString stringWithFormat:@"exp_cand_%lu", (unsigned long)ei]);
                    if (!eb || eb.hidden) continue;
                    CGRect inCont = [eb convertRect:eb.bounds toView:container];
                    assert(CGRectGetMaxX(inCont) <= 457.5 || CGRectGetMinX(inCont) >= 493.5);
                }
                captureKeyboard(@"ios-foldable-expanded.png");
                tapUIButton(bar, @"cand_expand");
                assert(exp.hidden);
                captureKeyboard(@"ios-foldable-split-26.png");
                tapGridKey(grid, @"key_space_right"); // right thumb spacebar!
                assert([proxy.storage isEqualToString:@"你好世界"]);

                // Priority #1 Audit Case: Hold Return (last index 32 in Split 26-Key), Right Spacebar, and Backspace,
                // then fold device to compact 466x256 1-Spacebar layout (shrinking _keys from 33 -> 32) BEFORE lifting finger,
                // then slide (`touchesMoved:`) and release (`touchesEnded:`):
                // MUST NOT crash out-of-bounds, submit newline, toggle language, or continue repeating Backspace!
                {
                    auto verifyHeldTouchAcrossFold = ^(NSString *keyID, NSString *initialText, NSString *expectedAfterDown) {
                        hostWindow.frame = CGRectMake(0, 0, 951.0, 669.0);
                        vc.view.frame = CGRectMake(0, 669.0 - 266.0, 951.0, 266.0);
                        [vc setSimulatedFoldRegionInKeyboard:CGRectMake(457.5, 0.0, 36.0, 266.0)];
                        [vc.view setNeedsLayout];
                        [vc.view layoutIfNeeded];
                        [proxy reset];
                        if (initialText.length) [proxy insertText:initialText];

                        CGRect kf = keyFrameInGrid(grid, keyID);
                        assert(!CGRectIsEmpty(kf));
                        FakeTouch *ht = [FakeTouch new];
                        ht->_targetView = grid;
                        ht->_pt = CGPointMake(CGRectGetMidX(kf), CGRectGetMidY(kf));
                        NSSet *hset = [NSSet setWithObject:ht];
                        ht->_customPhase = UITouchPhaseBegan;
                        [grid touchesBegan:hset withEvent:nil];
                        assert([proxy.storage isEqualToString:expectedAfterDown]);

                        // Fold device to 466x256 Cover screen WITHOUT touchesCancelled:!
                        [vc setSimulatedFoldRegionInKeyboard:CGRectZero];
                        hostWindow.frame = CGRectMake(0, 0, 466.0, 678.0);
                        vc.view.frame = CGRectMake(0, 678.0 - 256.0, 466.0, 256.0);
                        [vc.view setNeedsLayout];
                        [vc.view layoutIfNeeded];

                        // Wait past 0.40s (would fire hold/repeat timers if not cancelled!), move finger, and lift!
                        pumpRunLoop(0.42);
                        ht->_pt = CGPointMake(220.0, 120.0);
                        ht->_customPhase = UITouchPhaseMoved;
                        [grid touchesMoved:hset withEvent:nil];
                        ht->_customPhase = UITouchPhaseEnded;
                        [grid touchesEnded:hset withEvent:nil];
                        assert([proxy.storage isEqualToString:expectedAfterDown]);
                        assert(!grid.englishMode);
                    };

                    verifyHeldTouchAcrossFold(@"key_return", @"测试", @"测试");
                    verifyHeldTouchAcrossFold(@"key_space_right", @"测试", @"测试");
                    verifyHeldTouchAcrossFold(@"key_backspace", @"测试文字", @"测试文"); // 1 delete on down, 0 repeat after fold!

                    // Restore Unfolded Landscape 951x266 with 36pt fold region for remaining Foldable checks
                    hostWindow.frame = CGRectMake(0, 0, 951.0, 669.0);
                    vc.view.frame = CGRectMake(0, 669.0 - 266.0, 951.0, 266.0);
                    [vc setSimulatedFoldRegionInKeyboard:CGRectMake(457.5, 0.0, 36.0, 266.0)];
                    [vc.view setNeedsLayout];
                    [vc.view layoutIfNeeded];
                }

                // Verify Foldable Theme Picker splits 2x2 Left | fold gutter | 2x2 Right without crossing center crease!
                tapUIButton(bar, @"cand_theme");
                UIView *foldablePicker = findByID(container, @"kbd_theme_picker");
                assert(foldablePicker && !foldablePicker.hidden);
                UIView *col1Card = findByID(foldablePicker, @"in_kbd_theme_Typewriter"); // col 1 (index 1)
                UIView *col2Card = findByID(foldablePicker, @"in_kbd_theme_Mechanical"); // col 2 (index 2)
                assert(col1Card && col2Card);
                assert(CGRectGetMaxX(col1Card.frame) < 475.5 && CGRectGetMinX(col2Card.frame) > 475.5);
                [vc setSimulatedFoldRegionInKeyboard:CGRectMake(360, 0, 36, 266)];
                assert(CGRectGetMaxX(col1Card.frame) <= 360 && CGRectGetMinX(col2Card.frame) >= 396);
                assert(CGRectGetMidX(col2Card.frame) < 475.5);
                [vc setSimulatedFoldRegionInKeyboard:CGRectMake(457.5, 0, 36, 266)];
                captureKeyboard(@"ios-foldable-theme-picker.png");
                tapUIButton(bar, @"cand_theme");

                // 5. Unfolded Inner Landscape T9 One-Hand Thumb Dock (Right dock -> flip to Left dock -> flip back)
                QPSharedConfig.t9DockLeft = NO;
                tapUIButton(bar, @"cand_layout");
                pumpRunLoop(0.02);
                assert(grid.t9Layout == YES);
                UIButton *dockBtn = (UIButton *)findByID(grid, @"key_t9_dock");
                assert(dockBtn && !dockBtn.hidden);
                // Right-hand dock: entire T9 pad sits cleanly to the right of the fold crease (x > 493.5),
                // AND touching fold center (475.5) or either inner fold edge (457.5, 490.0, 493.5) across ALL 4 rows outputs nothing!
                CGRect rDockApos = keyFrameInGrid(grid, @"key_page_123");
                assert(CGRectGetMinX(rDockApos) >= 493.5);
                [proxy reset];
                for (NSUInteger row = 0; row < 4; ++row) {
                    CGFloat ry = 22.0 + row * 52.0;
                    for (NSNumber *fx in @[@457.5, @475.5, @490.0, @493.5]) {
                        assert([grid keyIndexAtPoint:CGPointMake(fx.doubleValue, ry)] == NSNotFound);
                        tapGridPoint(grid, CGPointMake(fx.doubleValue, ry));
                    }
                }
                assert(proxy.storage.length == 0 &&
                       [[vc valueForKeyPath:@"_session.raw.length"] unsignedIntegerValue] == 0);
                [vc dismissActionToast];
                captureKeyboard(@"ios-foldable-docked-t9.png");

                // Flip to Left-hand dock via 1-tap 'key_t9_dock' button: entire T9 pad moves to left half (maxX <= 457.5),
                // AND touching fold center or inner edges across ALL 4 rows STILL outputs nothing!
                fireControlEvent(dockBtn, UIControlEventTouchUpInside);
                pumpRunLoop(0.02);
                assert(QPSharedConfig.t9DockLeft == YES);
                CGRect lDockDel = keyFrameInGrid(grid, @"key_backspace");
                assert(CGRectGetMaxX(lDockDel) <= 457.5);
                [proxy reset];
                for (NSUInteger row = 0; row < 4; ++row) {
                    CGFloat ry = 22.0 + row * 52.0;
                    for (NSNumber *fx in @[@457.5, @461.0, @475.5, @493.5]) {
                        assert([grid keyIndexAtPoint:CGPointMake(fx.doubleValue, ry)] == NSNotFound);
                        tapGridPoint(grid, CGPointMake(fx.doubleValue, ry));
                    }
                }
                assert(proxy.storage.length == 0);
                for (NSUInteger i = 0; i < 5; ++i) {
                    NSString *d = [@"64426" substringWithRange:NSMakeRange(i, 1)];
                    tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                }
                pumpRunLoop(0.04);
                captureKeyboard(@"ios-foldable-left-t9.png");
                tapGridKey(grid, @"key_space");
                assert([proxy.storage isEqualToString:@"你好"]);

                // 6. Render FULL-SCREEN Browser + Live Keyboard screenshots across ALL 7 styles
                // (默认, 复古打字机, 机械键盘, 鹅卵石, 液态玻璃, 和纸, 原木) on iPad Landscape/Portrait
                // and Foldable phone Unfolded (Split 26-Key, Left/Right Docked T9, Expanded, Picker) & Folded Cover!
                {
                    NSString *previewDir = [[outDir stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"ipad-foldable-previews"];
                    [NSFileManager.defaultManager removeItemAtPath:previewDir error:nil];
                    [NSFileManager.defaultManager createDirectoryAtPath:previewDir withIntermediateDirectories:YES attributes:nil error:nil];

                    auto captureFullBrowserScreen = ^(NSString *fileName,
                                                      NSString *deviceSubtitle,
                                                      NSString *committedPrefix,
                                                      BOOL showFoldCrease,
                                                      CGFloat renderScale) {
                        CGSize screenSz = hostWindow.bounds.size;
                        CGFloat kbdH = CGRectGetHeight(vc.view.frame);
                        vc.view.frame = CGRectMake(0.0, screenSz.height - kbdH, screenSz.width, kbdH);
                        [vc.view setNeedsLayout];
                        [vc.view layoutIfNeeded];

                        UIView *browserBg = [[UIView alloc] initWithFrame:hostWindow.bounds];
                        browserBg.backgroundColor = [UIColor colorWithRed:0.953 green:0.949 blue:0.933 alpha:1.0];

                        // 1. iOS Status Bar
                        CGFloat statusH = (screenSz.width < 520.0) ? 44.0 : 28.0;
                        UILabel *timeLbl = [[UILabel alloc] initWithFrame:CGRectMake(22.0, (statusH - 18.0) * 0.5, 220.0, 18.0)];
                        timeLbl.text = (screenSz.width >= 700.0) ? @"9:41  12月29日周二" : @"9:41";
                        timeLbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
                        timeLbl.textColor = [UIColor colorWithWhite:0.12 alpha:1.0];
                        [browserBg addSubview:timeLbl];

                        UILabel *batLbl = [[UILabel alloc] initWithFrame:CGRectMake(screenSz.width - 132.0, (statusH - 18.0) * 0.5, 110.0, 18.0)];
                        batLbl.text = @"5G   100% 🔋";
                        batLbl.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
                        batLbl.textColor = [UIColor colorWithWhite:0.12 alpha:1.0];
                        batLbl.textAlignment = NSTextAlignmentRight;
                        [browserBg addSubview:batLbl];

                        // 2. Safari Navigation & URL Bar
                        CGFloat navH = (screenSz.width < 520.0) ? 48.0 : 52.0;
                        UIView *navBar = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, screenSz.width, statusH + navH)];
                        navBar.backgroundColor = [UIColor colorWithRed:0.986 green:0.984 blue:0.978 alpha:1.0];
                        [browserBg insertSubview:navBar belowSubview:timeLbl];

                        UIView *navBorder = [[UIView alloc] initWithFrame:CGRectMake(0.0, statusH + navH - 0.5, screenSz.width, 0.5)];
                        navBorder.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.12];
                        [navBar addSubview:navBorder];

                        if (screenSz.width >= 600.0) {
                            CGFloat iconY = statusH + (navH - 20.0) * 0.5;
                            NSArray<NSString *> *leftSyms = @[@"sidebar.left", @"chevron.left", @"chevron.right"];
                            for (NSUInteger si = 0; si < leftSyms.count; ++si) {
                                UIImageView *iv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:leftSyms[si]]];
                                iv.tintColor = [UIColor colorWithWhite:0.28 alpha:1.0];
                                iv.contentMode = UIViewContentModeScaleAspectFit;
                                iv.frame = CGRectMake(20.0 + si * 36.0, iconY, 20.0, 20.0);
                                [navBar addSubview:iv];
                            }
                            NSArray<NSString *> *rightSyms = @[@"square.and.arrow.up", @"plus", @"square.on.square"];
                            for (NSUInteger si = 0; si < rightSyms.count; ++si) {
                                UIImageView *iv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:rightSyms[si]]];
                                iv.tintColor = [UIColor colorWithWhite:0.28 alpha:1.0];
                                iv.contentMode = UIViewContentModeScaleAspectFit;
                                iv.frame = CGRectMake(screenSz.width - 116.0 + si * 36.0, iconY, 20.0, 20.0);
                                [navBar addSubview:iv];
                            }
                        }

                        CGFloat pillW = MIN(screenSz.width - (screenSz.width >= 600.0 ? 300.0 : 32.0), 520.0);
                        UIView *urlPill = [[UIView alloc] initWithFrame:CGRectMake((screenSz.width - pillW) * 0.5,
                                                                                   statusH + (navH - 34.0) * 0.5,
                                                                                   pillW, 34.0)];
                        urlPill.backgroundColor = [UIColor colorWithRed:0.925 green:0.922 blue:0.910 alpha:1.0];
                        urlPill.layer.cornerRadius = 11.0;
                        [navBar addSubview:urlPill];

                        UILabel *urlLbl = [[UILabel alloc] initWithFrame:CGRectInset(urlPill.bounds, 12.0, 0.0)];
                        urlLbl.text = [NSString stringWithFormat:@"🔒  zizai.ime  ·  %@", deviceSubtitle];
                        urlLbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
                        urlLbl.textColor = [UIColor colorWithWhite:0.16 alpha:1.0];
                        urlLbl.textAlignment = NSTextAlignmentCenter;
                        [urlPill addSubview:urlLbl];

                        // 3. Webpage Content Card above Keyboard
                        CGFloat bodyTop = statusH + navH;
                        CGFloat availH = MAX(140.0, (screenSz.height - kbdH) - bodyTop);
                        CGFloat cardW = MIN(screenSz.width - 32.0, (screenSz.width >= 1000.0 ? 820.0 : 720.0));
                        CGFloat cardH = MIN(availH - 24.0, (availH >= 280.0 ? 250.0 : availH - 18.0));
                        UIView *card = [[UIView alloc] initWithFrame:CGRectMake((screenSz.width - cardW) * 0.5,
                                                                                bodyTop + round((availH - cardH) * 0.42),
                                                                                cardW, cardH)];
                        card.backgroundColor = UIColor.whiteColor;
                        card.layer.cornerRadius = 18.0;
                        card.layer.borderWidth = 0.5;
                        card.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:0.07].CGColor;
                        [browserBg addSubview:card];

                        CGFloat pad = (cardH < 195.0) ? 14.0 : 22.0;
                        UILabel *badge = [[UILabel alloc] initWithFrame:CGRectMake(pad, pad, 236.0, 22.0)];
                        badge.text = @"Safari 浏览器网页输入实测";
                        badge.textAlignment = NSTextAlignmentCenter;
                        badge.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightBold];
                        badge.backgroundColor = [UIColor colorWithRed:0.761 green:0.988 blue:0.0 alpha:1.0];
                        badge.textColor = [UIColor colorWithWhite:0.05 alpha:1.0];
                        badge.layer.cornerRadius = 11.0;
                        badge.clipsToBounds = YES;
                        [card addSubview:badge];

                        NSString *curThemeName = [QPKeyboardTheme displayNameForIdentifier:QPSharedConfig.themeIdentifier];
                        NSString *layoutName = grid.t9Layout ? @"九宫格拼音" : @"26键全拼";
                        UILabel *heading = [[UILabel alloc] initWithFrame:CGRectMake(pad, CGRectGetMaxY(badge.frame) + 8.0,
                                                                                     cardW - pad * 2.0, 26.0)];
                        heading.text = [NSString stringWithFormat:@"字在输入法  ·  当前样式：%@（%@）", curThemeName, layoutName];
                        heading.font = [UIFont systemFontOfSize:(screenSz.width < 520.0 ? 16.5 : 19.5) weight:UIFontWeightBold];
                        heading.textColor = [UIColor colorWithWhite:0.08 alpha:1.0];
                        [card addSubview:heading];

                        // Search / Input Box showing live committed text + underlined inline Pinyin preedit!
                        CGFloat boxY = CGRectGetMaxY(heading.frame) + ((cardH < 195.0) ? 8.0 : 14.0);
                        CGFloat boxH = (cardH < 195.0) ? 44.0 : 50.0;
                        UIView *inputBox = [[UIView alloc] initWithFrame:CGRectMake(pad, boxY, cardW - pad * 2.0, boxH)];
                        inputBox.backgroundColor = [UIColor colorWithRed:0.982 green:0.980 blue:0.972 alpha:1.0];
                        inputBox.layer.cornerRadius = 12.0;
                        inputBox.layer.borderWidth = 2.0;
                        inputBox.layer.borderColor = [UIColor colorWithWhite:0.12 alpha:1.0].CGColor;
                        [card addSubview:inputBox];

                        NSMutableAttributedString *liveText = [[NSMutableAttributedString alloc] init];
                        NSString *fullStorage = proxy.storage ?: @"";
                        NSRange mr = proxy.markedRange;
                        NSDictionary *plainAttrs = @{
                            NSFontAttributeName: [UIFont systemFontOfSize:(screenSz.width < 520.0 ? 16.0 : 17.5) weight:UIFontWeightRegular],
                            NSForegroundColorAttributeName: [UIColor colorWithWhite:0.08 alpha:1.0]
                        };
                        if (committedPrefix.length) {
                            [liveText appendAttributedString:[[NSAttributedString alloc] initWithString:committedPrefix attributes:plainAttrs]];
                        }
                        if (mr.location != NSNotFound && NSMaxRange(mr) <= fullStorage.length) {
                            NSString *before = [fullStorage substringToIndex:mr.location];
                            NSString *marked = [fullStorage substringWithRange:mr];
                            if (before.length) {
                                [liveText appendAttributedString:[[NSAttributedString alloc] initWithString:before attributes:plainAttrs]];
                            }
                            NSDictionary *markedAttrs = @{
                                NSFontAttributeName: [UIFont systemFontOfSize:(screenSz.width < 520.0 ? 16.0 : 17.5) weight:UIFontWeightMedium],
                                NSForegroundColorAttributeName: [UIColor colorWithRed:0.08 green:0.32 blue:0.82 alpha:1.0],
                                NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle),
                                NSBackgroundColorAttributeName: [UIColor colorWithRed:0.12 green:0.45 blue:0.98 alpha:0.11]
                            };
                            [liveText appendAttributedString:[[NSAttributedString alloc] initWithString:marked attributes:markedAttrs]];
                        } else if (fullStorage.length) {
                            [liveText appendAttributedString:[[NSAttributedString alloc] initWithString:fullStorage attributes:plainAttrs]];
                        }
                        // Caret indicator
                        [liveText appendAttributedString:[[NSAttributedString alloc] initWithString:@"|" attributes:@{
                            NSFontAttributeName: [UIFont systemFontOfSize:(screenSz.width < 520.0 ? 17.0 : 19.0) weight:UIFontWeightLight],
                            NSForegroundColorAttributeName: [UIColor colorWithRed:0.08 green:0.42 blue:0.95 alpha:1.0]
                        }]];

                        UILabel *inputLbl = [[UILabel alloc] initWithFrame:CGRectInset(inputBox.bounds, 14.0, 4.0)];
                        inputLbl.attributedText = liveText;
                        [inputBox addSubview:inputLbl];

                        if (CGRectGetMaxY(inputBox.frame) + 34.0 <= cardH) {
                            UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(pad, CGRectGetMaxY(inputBox.frame) + 10.0,
                                                                                      cardW - pad * 2.0, 38.0)];
                            hint.text = @"100% 本地离线 8M 模型推理  ·  零网络权限  ·  支持 7 套拟物/极简主题与自适应多形态布局";
                            hint.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular];
                            hint.textColor = [UIColor colorWithWhite:0.44 alpha:1.0];
                            hint.numberOfLines = 2;
                            [card addSubview:hint];
                        }

                        // Keyboard background extension into bottom safe area + Home Indicator
                        UIView *kbdBackdrop = [[UIView alloc] initWithFrame:vc.view.frame];
                        kbdBackdrop.backgroundColor = UIColor.secondarySystemBackgroundColor;
                        [browserBg addSubview:kbdBackdrop];

                        [hostWindow insertSubview:browserBg belowSubview:vc.view];

                        UIView *creaseGuide = nil;
                        if (showFoldCrease) {
                            creaseGuide = [[UIView alloc] initWithFrame:CGRectMake(457.5, 0.0, 36.0, screenSz.height)];
                            creaseGuide.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.035];
                            creaseGuide.userInteractionEnabled = NO;
                            UIView *centerLine = [[UIView alloc] initWithFrame:CGRectMake(17.75, 0.0, 0.5, screenSz.height)];
                            centerLine.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.14];
                            [creaseGuide addSubview:centerLine];
                            [hostWindow addSubview:creaseGuide];
                        }

                        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
                        fmt.scale = renderScale;
                        fmt.opaque = YES;
                        UIGraphicsImageRenderer *ren = [[UIGraphicsImageRenderer alloc] initWithSize:screenSz format:fmt];
                        UIImage *shot = [ren imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
                            [hostWindow.layer renderInContext:rctx.CGContext];
                        }];
                        assert([UIImagePNGRepresentation(shot) writeToFile:[previewDir stringByAppendingPathComponent:fileName] atomically:YES]);

                        [creaseGuide removeFromSuperview];
                        [browserBg removeFromSuperview];
                    };

                    NSArray<NSDictionary *> *allThemes = @[
                        @{@"id": @"default",     @"cn": @"默认"},
                        @{@"id": @"Typewriter",  @"cn": @"复古打字机"},
                        @{@"id": @"Mechanical",  @"cn": @"机械键盘"},
                        @{@"id": @"Pebble",      @"cn": @"鹅卵石"},
                        @{@"id": @"LiquidGlass", @"cn": @"液态玻璃"},
                        @{@"id": @"Washi",       @"cn": @"和纸"},
                        @{@"id": @"Timber",      @"cn": @"原木"},
                    ];

                    // (A) Foldable phone Unfolded Inner Dual-Screen (951x669) — Docked T9 across all 7 styles!
                    UIImageView *keyboardBackground = [vc valueForKey:@"_backgroundImageView"];
                    auto verifySplitBackground = ^{
                        assert(!CGRectIsEmpty(grid.verticalFold));
                        assert(keyboardBackground.superview == container);
                        assert(CGRectEqualToRect(keyboardBackground.frame, container.bounds));
                        assert([container.backgroundColor isEqual:grid.theme.keyboardBackground]);
                        assert(keyboardBackground.image == grid.theme.backgroundImage);
                        assert(keyboardBackground.hidden == !grid.theme.isTextured);
                    };
                    hostWindow.frame = CGRectMake(0, 0, 951.0, 669.0);
                    vc.view.frame = CGRectMake(0, 669.0 - 266.0, 951.0, 266.0);
                    [vc setSimulatedFoldRegionInKeyboard:CGRectMake(457.5, 0.0, 36.0, 266.0)];
                    [vc.view setNeedsLayout];
                    [vc.view layoutIfNeeded];
                    for (NSUInteger idx = 0; idx < allThemes.count; ++idx) {
                        @autoreleasepool {
                            NSString *tid = allThemes[idx][@"id"];
                            NSString *tcn = allThemes[idx][@"cn"];
                            if (QPSharedConfig.t9DockLeft != (idx % 2 == 1)) {
                                fireControlEvent(dockBtn, UIControlEventTouchUpInside);
                            }
                            QPSharedConfig.themeIdentifier = tid;
                            pumpRunLoop(0.02);
                            [vc dismissActionToast];
                            [proxy reset];
                            for (NSUInteger i = 0; i < 5; ++i) {
                                NSString *d = [@"64426" substringWithRange:NSMakeRange(i, 1)];
                                tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                            }
                            pumpRunLoop(0.03);
                            NSString *sideCn = QPSharedConfig.t9DockLeft ? @"左手九宫格" : @"右手九宫格";
                            verifySplitBackground();
                            NSString *fn = [NSString stringWithFormat:@"1%02lu-Foldable展开浏览器-%@-%@.png",
                                            (unsigned long)(idx + 1), sideCn, tcn];
                            captureFullBrowserScreen(fn, @"Foldable phone 展开双屏 (951×669)", @"浏览器正在输入：", YES, 2.0);
                            tapGridKey(grid, @"key_space");
                            assert([proxy.storage isEqualToString:@"你好"]);
                        }
                    }

                    // Switch back to 26-Key for Foldable Split 26-Key, Foldable Folded Cover & iPad full-screen browser shots!
                    QPSharedConfig.t9DockLeft = NO;
                    tapUIButton(bar, @"cand_layout");
                    pumpRunLoop(0.02);
                    assert(!grid.t9Layout);

                    // (B) Foldable phone Unfolded Inner Dual-Screen (951x669) — Split 5|5 26-Key across all 7 styles!
                    for (NSUInteger idx = 0; idx < allThemes.count; ++idx) {
                        @autoreleasepool {
                            NSString *tid = allThemes[idx][@"id"];
                            NSString *tcn = allThemes[idx][@"cn"];
                            QPSharedConfig.themeIdentifier = tid;
                            pumpRunLoop(0.02);
                            [vc dismissActionToast];
                            [proxy reset];
                            typeWord(@"shijie");
                            pumpRunLoop(0.03);
                            NSString *fn = [NSString stringWithFormat:@"0%02lu-Foldable展开浏览器-分体26键-%@.png",
                                            (unsigned long)(idx + 1), tcn];
                            vc.view.frame = CGRectMake(75, 403, 801, 266);
                            [vc setSimulatedFoldRegionInKeyboard:CGRectZero];
                            verifySplitBackground();
                            assert(fabs(keyFrameInGrid(grid, @"key_b").size.width - 54.0) <= 0.5);
                            captureKeyboard([NSString stringWithFormat:@"ios-foldable-801-%@.png", tid]);
                            vc.view.frame = CGRectMake(0, 403, 951, 266);
                            [vc setSimulatedFoldRegionInKeyboard:CGRectMake(457.5, 0, 36, 266)];
                            captureFullBrowserScreen(fn, @"Foldable phone 展开双屏 (951×669)", @"你好，美好的", YES, 2.0);
                            if (idx == 1) {
                                // Also capture Expanded Candidates Drawer in Typewriter style on Foldable Unfolded!
                                tapUIButton(bar, @"cand_expand");
                                pumpRunLoop(0.02);
                                captureFullBrowserScreen(@"008-Foldable展开浏览器-展开候选避折痕-复古打字机.png",
                                                         @"Foldable phone 展开双屏 · 展开候选面板", @"你好，美好的", YES, 2.0);
                                tapUIButton(bar, @"cand_expand");
                                pumpRunLoop(0.02);
                            }
                            if (idx == 2) {
                                // Also capture In-Keyboard Theme Picker on Foldable Unfolded!
                                tapUIButton(bar, @"cand_theme");
                                pumpRunLoop(0.02);
                                captureFullBrowserScreen(@"009-Foldable展开浏览器-样式选择面板避折痕.png",
                                                         @"Foldable phone 展开双屏 · 样式选择面板", @"你好，美好的", YES, 2.0);
                                tapUIButton(bar, @"cand_theme");
                                pumpRunLoop(0.02);
                            }
                            tapGridKey(grid, @"key_space_right");
                            assert([proxy.storage isEqualToString:@"世界"]);
                        }
                    }

                    // (C) Foldable phone Folded Outer Cover (466x678) — Compact 26-Key in Mechanical & LiquidGlass!
                    [vc setSimulatedFoldRegionInKeyboard:CGRectZero];
                    hostWindow.frame = CGRectMake(0, 0, 466.0, 678.0);
                    vc.view.frame = CGRectMake(0, 678.0 - 256.0, 466.0, 256.0);
                    [vc.view setNeedsLayout];
                    [vc.view layoutIfNeeded];
                    assert(CGRectIsEmpty(grid.verticalFold));
                    assert(!keyboardBackground.hidden && keyboardBackground.image == grid.theme.backgroundImage);
                    for (NSDictionary *item in @[@{@"id": @"Mechanical", @"cn": @"机械键盘", @"n": @"110"},
                                                 @{@"id": @"Washi",      @"cn": @"和纸",     @"n": @"111"}]) {
                        @autoreleasepool {
                            QPSharedConfig.themeIdentifier = item[@"id"];
                            pumpRunLoop(0.02);
                            [vc dismissActionToast];
                            [proxy reset];
                            typeWord(@"nihao");
                            pumpRunLoop(0.03);
                            NSString *fn = [NSString stringWithFormat:@"%@-Foldable折叠外屏浏览器-26键-%@.png", item[@"n"], item[@"cn"]];
                            captureFullBrowserScreen(fn, @"Foldable 折叠外屏 (466×678)", @"外屏单手输入：", NO, 3.0);
                            tapGridKey(grid, @"key_space");
                        }
                    }

                    vc.testingInterfaceIdiom = @(UIUserInterfaceIdiomPad);
                    // (D) iPad Pro 13-inch Landscape (1366x1024) — Full-Width 26-Key across all 7 styles + Centered T9 + 9-Col Expanded + Theme Picker!
                    hostWindow.frame = CGRectMake(0, 0, 1366.0, 1024.0);
                    vc.view.frame = CGRectMake(0, 1024.0 - 356.0, 1366.0, 356.0);
                    [vc.view setNeedsLayout];
                    [vc.view layoutIfNeeded];
                    for (NSUInteger idx = 0; idx < allThemes.count; ++idx) {
                        @autoreleasepool {
                            NSString *tid = allThemes[idx][@"id"];
                            NSString *tcn = allThemes[idx][@"cn"];
                            QPSharedConfig.themeIdentifier = tid;
                            pumpRunLoop(0.02);
                            [vc dismissActionToast];
                            [proxy reset];
                            typeWord(@"zizai");
                            pumpRunLoop(0.03);
                            NSString *fn = [NSString stringWithFormat:@"2%02lu-iPad横屏浏览器-26键-%@.png",
                                            (unsigned long)(idx + 1), tcn];
                            captureKeyboard([NSString stringWithFormat:@"ios-ipad-26-theme-%@.png", tid]);
                            captureFullBrowserScreen(fn, @"iPad Pro 13″ 横屏 (1366×1024)", @"在 iPad 浏览器中使用", NO, 2.0);
                            if (idx == 4) {
                                // LiquidGlass 9-column Expanded Candidates Drawer on iPad Landscape
                                tapUIButton(bar, @"cand_expand");
                                pumpRunLoop(0.02);
                                captureFullBrowserScreen(@"208-iPad横屏浏览器-9列展开候选-液态玻璃.png",
                                                         @"iPad Pro 13″ 横屏 · 9列展开候选", @"在 iPad 浏览器中使用", NO, 2.0);
                                tapUIButton(bar, @"cand_expand");
                                pumpRunLoop(0.02);
                            }
                            if (idx == 6) {
                                // Timber Theme Picker on iPad Landscape
                                tapUIButton(bar, @"cand_theme");
                                pumpRunLoop(0.02);
                                captureFullBrowserScreen(@"209-iPad横屏浏览器-样式选择面板无裁切.png",
                                                         @"iPad Pro 13″ 横屏 · 样式选择面板", @"在 iPad 浏览器中使用", NO, 2.0);
                                tapUIButton(bar, @"cand_theme");
                                pumpRunLoop(0.02);
                            }
                            tapGridKey(grid, @"key_space");
                        }
                    }

                    // Centered T9 on iPad Landscape (Timber & Typewriter) + iPad Portrait (834x1194, Pebble)
                    tapUIButton(bar, @"cand_layout");
                    pumpRunLoop(0.02);
                    assert(grid.t9Layout);
                    for (NSDictionary *item in @[@{@"id": @"Timber",     @"cn": @"原木",       @"n": @"210"},
                                                 @{@"id": @"Typewriter", @"cn": @"复古打字机", @"n": @"211"}]) {
                        @autoreleasepool {
                            QPSharedConfig.themeIdentifier = item[@"id"];
                            pumpRunLoop(0.02);
                            [vc dismissActionToast];
                            [proxy reset];
                            for (NSUInteger i = 0; i < 5; ++i) {
                                NSString *d = [@"64426" substringWithRange:NSMakeRange(i, 1)];
                                tapGridKey(grid, [NSString stringWithFormat:@"key_t9_%@", d]);
                            }
                            pumpRunLoop(0.03);
                            NSString *fn = [NSString stringWithFormat:@"%@-iPad横屏浏览器-居中九宫格-%@.png", item[@"n"], item[@"cn"]];
                            captureFullBrowserScreen(fn, @"iPad Pro 13″ 横屏 · 居中九宫格", @"大屏九宫格输入：", NO, 2.0);
                            tapGridKey(grid, @"key_space");
                        }
                    }
                    tapUIButton(bar, @"cand_layout");
                    pumpRunLoop(0.02);
                    assert(!grid.t9Layout);

                    // iPad Portrait (834x1194) Full-Screen Browser + Mechanical 26-Key
                    hostWindow.frame = CGRectMake(0, 0, 834.0, 1194.0);
                    vc.view.frame = CGRectMake(0, 1194.0 - 312.0, 834.0, 312.0);
                    [vc.view setNeedsLayout];
                    [vc.view layoutIfNeeded];
                    QPSharedConfig.themeIdentifier = @"Mechanical";
                    pumpRunLoop(0.02);
                    [vc dismissActionToast];
                    [proxy reset];
                    typeWord(@"shijie");
                    pumpRunLoop(0.03);
                    captureFullBrowserScreen(@"212-iPad竖屏浏览器-26键-机械键盘.png",
                                             @"iPad Pro 11″ 竖屏 (834×1194)", @"竖屏网页搜索：", NO, 2.0);
                    tapGridKey(grid, @"key_space");

                    // Also save full-screen iPad HomeViewController (centered 640pt column with 3-col theme gallery) into previewDir!
                    HomeViewController *fullHome = [HomeViewController new];
                    QPSharedConfig.themeIdentifier = @"Typewriter";
                    fullHome.view.frame = CGRectMake(0, 0, 1366.0, 1024.0);
                    [fullHome.view setNeedsLayout];
                    [fullHome.view layoutIfNeeded];
                    {
                        UIGraphicsImageRendererFormat *hfmt = [UIGraphicsImageRendererFormat defaultFormat];
                        hfmt.scale = 2.0;
                        hfmt.opaque = YES;
                        UIGraphicsImageRenderer *hr = [[UIGraphicsImageRenderer alloc] initWithSize:fullHome.view.bounds.size format:hfmt];
                        UIImage *himg = [hr imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
                            [fullHome.view.layer renderInContext:rctx.CGContext];
                        }];
                        assert([UIImagePNGRepresentation(himg) writeToFile:[previewDir stringByAppendingPathComponent:@"300-iPad宿主应用首页-居中640列-复古打字机选中.png"] atomically:YES]);
                    }

                    QPSharedConfig.themeIdentifier = @"default";
                    pumpRunLoop(0.02);
                }

                // Restore defaults & geometry
                vc.testingInterfaceIdiom = nil;
                hostWindow.frame = savedHostFrame;
                vc.view.frame = savedVcFrame;
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                [proxy reset];
            }
            printf("21. Foldable phone folded cover (466x678), unfolded split-crease 26-key (951x669) & one-hand docked T9 verified OK\n");
        }

        // TEST 22: 1.1.0 Code Review regressions:
        // (a) 260 T9 learned entries must never crowd out 26-key full-pinyin phrases in activePhraseEntries;
        // (b) Rebuilding KeyboardViewController in the same process within 15s of didReceiveMemoryWarning
        //     must NOT bypass the shared SmartRanker cooldown, while base lexicon input keeps working.
        {
            LearnedWords *sharedLearn = [QPSharedConfig openLearnedStore];
            assert([sharedLearn erase]);
            for (int i = 0; i < 2; ++i) [sharedLearn record:@{@"xinghai": @"星海"}];
            for (int i = 0; i < 260; ++i) {
                NSString *t9Code = [NSString stringWithFormat:@"9464%d%d%d", 2 + (i / 64) % 8, 2 + (i / 8) % 8, 2 + (i % 8)];
                for (int u = 0; u < 3; ++u) [sharedLearn record:@{t9Code: @"星河"}];
            }
            sharedLearn.paused = YES;
            sharedLearn.paused = NO;
            NSDictionary<NSString *, NSArray *> *activeMap = [sharedLearn activePhraseEntries];
            assert([activeMap[@"xinghai"][0] isEqual:@"星海"]);
            assert([[sharedLearn rank:@[] input:@"9464222"].firstObject.text isEqual:@"星河"]);
            assert([sharedLearn erase]);

            SmartRanker *sharedRanker = warmSession.ranker;
            assert(sharedRanker != nil);
            QPSharedConfig.smartRankingEnabled = YES;
            QPSharedConfig.keyboardLayoutMode = QPKeyboardLayout26Key;
            [sharedRanker enterMemoryCooldown:0];
            sharedRanker.enabled = YES;
            [sharedRanker warmUp];
            for (int i = 0; i < 60 && !sharedRanker.ready; ++i) pumpRunLoop(0.05);
            assert(sharedRanker.ready && !sharedRanker.inMemoryCooldown);

            // Trigger memory warning on first controller, then tear down and create a second controller in-process.
            [vc didReceiveMemoryWarning];
            pumpRunLoop(0.05);
            assert(!sharedRanker.ready && sharedRanker.inMemoryCooldown);
            [vc viewWillDisappear:NO];
            [vc.view removeFromSuperview];

            TestableKeyboardVC *vc2 = [TestableKeyboardVC new];
            MockDocumentProxy *proxy2 = [MockDocumentProxy new];
            vc2.mockProxy = proxy2;
            vc2.mockNeedsGlobe = NO;
            vc2.view.frame = hostWindow.bounds;
            if (vc2.inputView) vc2.inputView.frame = hostWindow.bounds;
            [hostWindow addSubview:vc2.view];
            [vc2 viewWillAppear:NO];
            [vc2.view setNeedsLayout];
            [vc2.view layoutIfNeeded];
            [vc2 viewDidLayoutSubviews];
            Session *vc2Session = [vc2 valueForKey:@"_session"];
            assert(vc2Session.ranker == sharedRanker);
            // Wait > 0.9s (past the 0.867s premature reload point reported in CODE_REVIEW_1_1_0.md).
            pumpRunLoop(0.95);
            assert(!sharedRanker.ready && sharedRanker.inMemoryCooldown);

            UIView *c2 = vc2.inputView ?: vc2.view;
            QPKeyGridView *grid2 = (QPKeyGridView *)findByClass(c2, QPKeyGridView.class);
            assert(grid2 && !grid2.englishMode);
            for (NSString *ch in @[@"n", @"i", @"h", @"a", @"o"]) {
                tapGridKey(grid2, [NSString stringWithFormat:@"key_%@", ch]);
            }
            pumpRunLoop(0.04);
            tapGridKey(grid2, @"key_space");
            pumpRunLoop(0.04);
            assert([proxy2.storage isEqualToString:@"你好"]);
            assert(!sharedRanker.ready && sharedRanker.inMemoryCooldown);

            // Verify user disabling smartRankingEnabled is respected after cooldown expires, then on-demand recovery works.
            [sharedRanker enterMemoryCooldown:0];
            [sharedRanker enterMemoryCooldown:0.05];
            QPSharedConfig.smartRankingEnabled = NO;
            [vc2 viewWillAppear:NO];
            pumpRunLoop(0.08);
            assert(!sharedRanker.inMemoryCooldown && !sharedRanker.enabled && !sharedRanker.ready);
            QPSharedConfig.smartRankingEnabled = YES;
            [vc2 viewWillAppear:NO];
            tapGridKey(grid2, @"key_n");
            tapGridKey(grid2, @"key_i");
            for (int i = 0; i < 60 && !sharedRanker.ready; ++i) pumpRunLoop(0.05);
            assert(sharedRanker.ready);
            [vc2 viewWillDisappear:NO];
            [vc2.view removeFromSuperview];
            [sharedRanker shutdown];
            printf("22. Process-wide 15s memory cooldown across controller rebuilds & T9/26-key phrase isolation verified OK\n");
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
