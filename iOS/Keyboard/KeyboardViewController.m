#import "KeyboardViewController.h"
#import "Engine.h"
#import "Session.h"
#import "SmartRanker.h"
#import "Learning.h"
#import "QPSharedConfig.h"
#import "QPKeyboardTheme.h"
#import "QPKeyGridView.h"
#import "QPCandidateBarView.h"
#import "QPExpandedCandidatesView.h"

static Engine *gSharedEngine;
static SmartRanker *gSharedRanker;
static LearnedWords *gSharedLearning;
static QuickText *gSharedQuickText;

static void ensureSharedEngineLoaded(NSBundle *bundle) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *resDir = [bundle.bundlePath stringByAppendingPathComponent:@"QingPinData"];
        NSString *wordsPath = [resDir stringByAppendingPathComponent:@"words.bin"];
        if (![NSFileManager.defaultManager fileExistsAtPath:wordsPath]) {
            wordsPath = [bundle pathForResource:@"words" ofType:@"bin"];
            resDir = bundle.bundlePath;
        }
        if (wordsPath) {
            gSharedEngine = [[Engine alloc] initWithPath:wordsPath];
        }
        gSharedRanker = [[SmartRanker alloc] initWithContents:resDir];
        gSharedLearning = [QPSharedConfig openLearnedStore];
        gSharedQuickText = [QuickText new];
    });
}

@interface KeyboardViewController () <QPKeyGridDelegate, QPCandidateBarDelegate, QPExpandedCandidatesDelegate>
@end

@implementation KeyboardViewController {
    Session *_session;
    UIView *_contentView;
    QPCandidateBarView *_candidateBar;
    QPKeyGridView *_keyGrid;
    QPExpandedCandidatesView *_expandedView;
    NSLayoutConstraint *_heightConstraint;
    UIImpactFeedbackGenerator *_hapticLight;
    UISelectionFeedbackGenerator *_hapticSelect;
    BOOL _englishMode;
    BOOL _hasMarkedText;
    NSTimeInterval _lastProxyEditTime;
    NSUInteger _virtualCursor;
    NSTimeInterval _lastSpaceTime;
    UIView *_actionToast;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    ensureSharedEngineLoaded([NSBundle bundleForClass:self.class]);

    if (self.inputView) {
        self.inputView.allowsSelfSizing = YES;
    }

    _session = [[Session alloc] initWithEngine:gSharedEngine];
    _session.ranker = gSharedRanker;
    _session.learning = gSharedLearning;
    _session.quickText = gSharedQuickText;
    [self syncPreferences];

    __weak KeyboardViewController *weakSelf = self;
    _session.refreshCandidates = ^(dispatch_block_t apply) {
        KeyboardViewController *vc = weakSelf;
        if (!vc || vc->_englishMode) return;
        apply();
        [vc refreshCandidateUI];
    };

    UIView *hostView = self.inputView ?: self.view;
    _contentView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 393, 262)];
    _contentView.translatesAutoresizingMaskIntoConstraints = NO;
    [hostView addSubview:_contentView];

    _heightConstraint = [_contentView.heightAnchor constraintEqualToConstant:[self preferredKeyboardHeight]];
    _heightConstraint.priority = 999;
    [NSLayoutConstraint activateConstraints:@[
        [_contentView.leadingAnchor constraintEqualToAnchor:hostView.leadingAnchor],
        [_contentView.trailingAnchor constraintEqualToAnchor:hostView.trailingAnchor],
        [_contentView.topAnchor constraintEqualToAnchor:hostView.topAnchor],
        [_contentView.bottomAnchor constraintEqualToAnchor:hostView.bottomAnchor],
        _heightConstraint
    ]];

    _candidateBar = [[QPCandidateBarView alloc] initWithFrame:CGRectZero];
    _candidateBar.delegate = self;
    [_contentView addSubview:_candidateBar];

    _keyGrid = [[QPKeyGridView alloc] initWithFrame:CGRectZero];
    _keyGrid.delegate = self;
    _keyGrid.showsGlobeKey = YES;
    [_contentView addSubview:_keyGrid];

    _expandedView = [[QPExpandedCandidatesView alloc] initWithFrame:CGRectZero];
    _expandedView.delegate = self;
    _expandedView.hidden = YES;
    [_contentView addSubview:_expandedView];

    [self updateThemeAndProxyTraits];
    if (!_englishMode && gSharedRanker.enabled) [gSharedRanker warmUp];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    _heightConstraint.constant = [self preferredKeyboardHeight];
    [self syncPreferences];
    [self updateThemeAndProxyTraits];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat W = CGRectGetWidth(_contentView.bounds);
    CGFloat H = CGRectGetHeight(_contentView.bounds);
    CGFloat targetH = [self preferredKeyboardHeight];
    if (_heightConstraint && fabs(_heightConstraint.constant - targetH) > 0.5) {
        _heightConstraint.constant = targetH;
    }
    CGFloat barH = (H < 220.0) ? 44.0 : 52.0;
    _candidateBar.frame = CGRectMake(0, 0, W, barH);
    CGRect bodyFrame = CGRectMake(0, barH, W, MAX(0, H - barH));
    _keyGrid.frame = bodyFrame;
    _expandedView.frame = bodyFrame;
}

- (CGFloat)preferredKeyboardHeight {
    BOOL compact = (self.traitCollection.verticalSizeClass == UIUserInterfaceSizeClassCompact);
    if (!compact && self.view.window.windowScene) {
        CGSize sz = self.view.window.windowScene.screen.bounds.size;
        compact = (sz.width > sz.height && MIN(sz.width, sz.height) < 500.0);
    }
    return compact ? 204.0 : 264.0;
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self updateThemeAndProxyTraits];
}

- (void)didReceiveMemoryWarning {
    [super didReceiveMemoryWarning];
    // Respect iOS Keyboard Extension memory ceiling: release neural KV/weight buffers immediately.
    if (gSharedRanker.enabled) {
        gSharedRanker.enabled = NO;
        gSharedRanker.enabled = QPSharedConfig.smartRankingEnabled;
    }
}

#pragma mark - Preferences & Proxy Inspection

- (void)syncPreferences {
    gSharedEngine.disableCorrections = !QPSharedConfig.correctionsEnabled;
    gSharedRanker.enabled = QPSharedConfig.smartRankingEnabled;
    gSharedLearning.paused = QPSharedConfig.learningPaused;
    _session.predictionsEnabled = QPSharedConfig.predictionsEnabled;
}

- (BOOL)isSecureProxy {
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if ([proxy respondsToSelector:@selector(isSecureTextEntry)] && proxy.secureTextEntry) return YES;
    return NO;
}

- (void)updateThemeAndProxyTraits {
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    BOOL dark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark) ||
                (proxy.keyboardAppearance == UIKeyboardAppearanceDark);
    QPKeyboardTheme *theme = [QPKeyboardTheme themeForDark:dark];
    UIView *container = self.inputView ?: self.view;
    _contentView.backgroundColor = theme.keyboardBackground;
    container.backgroundColor = theme.keyboardBackground;
    self.view.backgroundColor = theme.keyboardBackground;
    _candidateBar.theme = theme;
    _keyGrid.theme = theme;
    _expandedView.theme = theme;
    _keyGrid.showsGlobeKey = YES;

    UIReturnKeyType rk = proxy.returnKeyType;
    NSString *rTitle = @"换行";
    BOOL prominent = NO;
    switch (rk) {
        case UIReturnKeyGo: rTitle = @"前往"; prominent = YES; break;
        case UIReturnKeyGoogle:
        case UIReturnKeyYahoo:
        case UIReturnKeySearch: rTitle = @"搜索"; prominent = YES; break;
        case UIReturnKeySend: rTitle = @"发送"; prominent = YES; break;
        case UIReturnKeyNext: rTitle = @"下一项"; break;
        case UIReturnKeyDone: rTitle = @"完成"; prominent = YES; break;
        case UIReturnKeyJoin: rTitle = @"加入"; prominent = YES; break;
        case UIReturnKeyRoute: rTitle = @"路线"; prominent = YES; break;
        case UIReturnKeyContinue: rTitle = @"继续"; prominent = YES; break;
        default: rTitle = @"换行"; break;
    }
    _keyGrid.returnTitle = rTitle;
    _keyGrid.returnProminent = prominent;

    UIKeyboardType kt = proxy.keyboardType;
    if (!_session.raw.length) {
        if (kt == UIKeyboardTypeURL || kt == UIKeyboardTypeEmailAddress || kt == UIKeyboardTypeASCIICapable) {
            [self setEnglishMode:YES];
        } else if (kt == UIKeyboardTypeNumberPad || kt == UIKeyboardTypeNumbersAndPunctuation ||
                   kt == UIKeyboardTypeDecimalPad || kt == UIKeyboardTypePhonePad) {
            _keyGrid.page = QPKeyPageNumbers;
        }
    }
}

- (void)setEnglishMode:(BOOL)english {
    if (_englishMode == english) return;
    if (_session.raw.length) [self commitRawPreedit];
    _englishMode = english;
    _keyGrid.englishMode = english;
    _candidateBar.englishMode = english;
    [self collapseExpandedCandidates];
    [self refreshCandidateUI];
}

#pragma mark - Text Proxy Lifecycle

- (void)textWillChange:(id<UITextInput>)textInput {
    (void)textInput;
}

- (void)markProxyEdited {
    _lastProxyEditTime = NSProcessInfo.processInfo.systemUptime;
}

- (void)textDidChange:(id<UITextInput>)textInput {
    (void)textInput;
    // Ignore asynchronous XPC echoes triggered by our own recent proxy mutations.
    if ((NSProcessInfo.processInfo.systemUptime - _lastProxyEditTime) < 0.12) {
        return;
    }
    // External cursor jump or field switch: clear composition and context cleanly.
    _virtualCursor = 0;
    _hasMarkedText = NO;
    if (_session.raw.length) {
        [_session clear];
        _keyGrid.composing = NO;
        [self collapseExpandedCandidates];
    } else {
        [_session resetContext];
        [_session breakPhrase];
        [_session dismissPrediction];
    }
    [self updateThemeAndProxyTraits];
    [self refreshCandidateUI];
}

#pragma mark - Preedit & Commit Delivery

- (NSString *)formattedInlinePreedit {
    if (!_session.raw.length) return @"";
    if ([_session.raw hasPrefix:@";"]) return _session.preedit;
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

- (void)deliverSessionToProxy {
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (!proxy) return;
    NSString *commit = _session.commit;
    NSString *pending = [self formattedInlinePreedit];
    BOOL secure = [self isSecureProxy];

    [self markProxyEdited];
    if (commit.length) {
        // UIKit's -[UITextDocumentProxy insertText:] atomically replaces any active markedTextRange
        // and clears the mark in one XPC step, avoiding setMarkedText+unmarkText+setMarkedText coalescing races!
        [proxy insertText:commit];
        _hasMarkedText = NO;

        NSUInteger startLoc = _virtualCursor;
        _virtualCursor += commit.length;
        if (!secure && gSharedRanker.enabled) {
            [_session recordOutput:commit endingAt:_virtualCursor client:nil];
        } else {
            [_session resetContext];
        }
        if (!secure && gSharedLearning && !gSharedLearning.paused) {
            [_session confirmedAt:startLoc];
        } else {
            [_session breakPhrase];
        }
    }

    if (pending.length) {
        @try {
            [proxy setMarkedText:pending selectedRange:NSMakeRange(pending.length, 0)];
            _hasMarkedText = YES;
        } @catch (NSException *e) { (void)e; }
    } else if (_hasMarkedText) {
        @try {
            [proxy setMarkedText:@"" selectedRange:NSMakeRange(0, 0)];
            [proxy unmarkText];
        } @catch (NSException *e) { (void)e; }
        _hasMarkedText = NO;
    }

    _keyGrid.composing = (_session.raw.length > 0);
    if (!_session.raw.length) [self collapseExpandedCandidates];
    [self refreshCandidateUI];
}

- (void)commitRawPreedit {
    if (!_session.raw.length) return;
    NSString *raw = [_session.raw hasPrefix:@";xm"] ? [_session.raw substringFromIndex:3] : _session.raw;
    [_session clear];
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    [self markProxyEdited];
    if (raw.length) {
        [proxy insertText:raw];
    } else if (_hasMarkedText) {
        @try {
            [proxy setMarkedText:@"" selectedRange:NSMakeRange(0, 0)];
            [proxy unmarkText];
        } @catch (NSException *e) { (void)e; }
    }
    _hasMarkedText = NO;
    _keyGrid.composing = NO;
    [self collapseExpandedCandidates];
    [self refreshCandidateUI];
}

- (void)refreshCandidateUI {
    NSArray<Candidate *> *items = _englishMode ? @[] : (_session.items ?: @[]);
    [_candidateBar updateWithCandidates:items predicting:_session.predicting preedit:_session.preedit];
    if (!_expandedView.hidden) {
        if (!items.count || _session.predicting) [self collapseExpandedCandidates];
        else [_expandedView reloadWithCandidates:items];
    }
}

- (void)collapseExpandedCandidates {
    if (_expandedView.hidden) return;
    _expandedView.hidden = YES;
    _keyGrid.hidden = NO;
    _candidateBar.expanded = NO;
}

#pragma mark -QPKeyGridDelegate

- (void)keyGridPlayFeedback:(QPKeyGridView *)grid isModifier:(BOOL)isModifier {
    (void)grid;
    [UIDevice.currentDevice playInputClick];
    if (QPSharedConfig.hapticsEnabled) {
        if (!_hapticLight) {
            _hapticLight = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        }
        [_hapticLight impactOccurredWithIntensity:isModifier ? 0.55 : 0.72];
    }
}

- (void)commitTopCandidateOrRaw {
    while (_session.raw.length && _session.items.count && !_session.predicting) {
        NSUInteger prevLen = _session.raw.length;
        if (![_session choose:0]) break;
        [self deliverSessionToProxy];
        if (_session.raw.length >= prevLen) break;
    }
    if (_session.raw.length) {
        [self commitRawPreedit];
    }
}

- (void)verifyContextContinuity {
    if (_session.raw.length || !_session.context.length) return;
    NSString *before = self.textDocumentProxy.documentContextBeforeInput;
    if (!before.length) {
        _virtualCursor = 0;
        [_session resetContext];
        [_session breakPhrase];
        return;
    }
    NSString *ctx = _session.context;
    NSUInteger checkLen = MIN(before.length, ctx.length);
    NSString *tail = [before substringFromIndex:before.length - checkLen];
    if (![ctx hasSuffix:tail]) {
        _virtualCursor = 0;
        [_session resetContext];
        [_session breakPhrase];
    }
}

- (void)insertDirectPunctuationOrSymbol:(NSString *)text {
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (_session.raw.length) {
        if ([_session key:0 characters:text flags:0]) {
            [self deliverSessionToProxy];
            return;
        }
        [self commitTopCandidateOrRaw];
    }
    if ([text isEqualToString:@"“”"]) {
        [self markProxyEdited];
        [proxy insertText:@"“”"];
        [proxy adjustTextPositionByCharacterOffset:-1];
        _virtualCursor = 0;
        [_session resetContext];
        [_session breakPhrase];
        [_session dismissPrediction];
        [self refreshCandidateUI];
        return;
    }
    [self markProxyEdited];
    [proxy insertText:text];
    if (![self isSecureProxy] && text.length == 1 && [@"，。？！：；、" containsString:text]) {
        _virtualCursor += text.length;
        [_session recordOutput:text endingAt:_virtualCursor client:nil];
    } else {
        _virtualCursor = 0;
        [_session resetContext];
        [_session breakPhrase];
    }
    [_session dismissPrediction];
    [self refreshCandidateUI];
}

- (void)keyGrid:(QPKeyGridView *)grid didTapText:(NSString *)text {
    (void)grid;
    _lastSpaceTime = 0;
    [self verifyContextContinuity];
    if (_englishMode || _keyGrid.page != QPKeyPageLetters) {
        [self insertDirectPunctuationOrSymbol:text];
        return;
    }

    if ([_session key:0 characters:text flags:0]) {
        [self deliverSessionToProxy];
    } else {
        [self insertDirectPunctuationOrSymbol:text];
    }
}

- (void)keyGridDidTapApostrophe:(QPKeyGridView *)grid {
    (void)grid;
    if (_session.raw.length && [_session key:0 characters:@"'" flags:0]) {
        [self deliverSessionToProxy];
    }
}

- (void)keyGridDidTapBackspace:(QPKeyGridView *)grid accelerated:(BOOL)accelerated {
    (void)grid;
    _lastSpaceTime = 0;
    if (_session.raw.length) {
        if (accelerated && _session.raw.length > 2) {
            [_session clear];
        } else {
            [_session key:kVK_Delete characters:@"" flags:0];
        }
        [self deliverSessionToProxy];
        return;
    }
    if (_session.predicting) {
        [_session dismissPrediction];
        [self refreshCandidateUI];
    }
    [_session resetContext];
    [_session breakPhrase];
    [self markProxyEdited];
    [self.textDocumentProxy deleteBackward];
    if (accelerated) [self.textDocumentProxy deleteBackward];
}

- (void)keyGridDidTapSpace:(QPKeyGridView *)grid {
    (void)grid;
    if (_session.raw.length) {
        _lastSpaceTime = 0;
        if ([_session key:0 characters:@" " flags:0]) {
            [self deliverSessionToProxy];
        }
        return;
    }
    if (_session.predicting) {
        [_session dismissPrediction];
        [self refreshCandidateUI];
    }

    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (QPSharedConfig.doubleSpacePeriodEnabled && (now - _lastSpaceTime) < 0.32) {
        NSString *before = proxy.documentContextBeforeInput;
        if (before.length >= 2 && [before hasSuffix:@" "]) {
            unichar prev = [before characterAtIndex:before.length - 2];
            if (prev != ' ' && prev != '\n') {
                _lastSpaceTime = 0;
                [self markProxyEdited];
                [proxy deleteBackward];
                [proxy insertText:_englishMode ? @". " : @"。"];
                return;
            }
        }
    }
    _lastSpaceTime = now;
    [self markProxyEdited];
    [proxy insertText:@" "];
    [_session resetContext];
    [_session breakPhrase];
}

- (void)keyGridDidTapReturn:(QPKeyGridView *)grid {
    (void)grid;
    _lastSpaceTime = 0;
    if (_session.raw.length) {
        [self commitRawPreedit];
        return;
    }
    if (_session.predicting) {
        [_session dismissPrediction];
        [self refreshCandidateUI];
    }
    [_session resetContext];
    [_session breakPhrase];
    [self markProxyEdited];
    [self.textDocumentProxy insertText:@"\n"];
}

- (void)keyGridDidToggleLanguage:(QPKeyGridView *)grid {
    (void)grid;
    [self setEnglishMode:!_englishMode];
}

- (void)keyGrid:(QPKeyGridView *)grid didChangeShift:(QPShiftState)shift {
    (void)grid; (void)shift;
}

- (void)keyGrid:(QPKeyGridView *)grid didChangePage:(QPKeyPage)page {
    (void)grid; (void)page;
}

- (void)keyGrid:(QPKeyGridView *)grid moveCursorBy:(NSInteger)offset {
    (void)grid;
    if (_session.raw.length) return;
    [self markProxyEdited];
    [self.textDocumentProxy adjustTextPositionByCharacterOffset:offset];
    if (QPSharedConfig.hapticsEnabled) {
        if (!_hapticSelect) _hapticSelect = [UISelectionFeedbackGenerator new];
        [_hapticSelect selectionChanged];
    }
}

- (void)keyGrid:(QPKeyGridView *)grid handleGlobeFromView:(UIView *)view withEvent:(UIEvent *)event {
    (void)grid;
    UITouch *touch = event.allTouches.anyObject;
    if (!touch) {
        if (_session.raw.length) [self commitRawPreedit];
        [self advanceToNextInputMode];
        return;
    }
    if (touch.phase == UITouchPhaseBegan && _session.raw.length) {
        [self commitRawPreedit];
    }
    if (self.needsInputModeSwitchKey) {
        [self handleInputModeListFromView:view withEvent:event];
    } else if (touch.phase == UITouchPhaseEnded) {
        [self advanceToNextInputMode];
    }
}

#pragma mark - QPCandidateBarDelegate & QPExpandedCandidatesDelegate

- (void)candidateBar:(QPCandidateBarView *)bar didSelectCandidateAtIndex:(NSUInteger)index {
    (void)bar;
    [self selectCandidateAtIndex:index];
}

- (void)expandedView:(QPExpandedCandidatesView *)view didSelectCandidateAtIndex:(NSUInteger)index {
    (void)view;
    [self selectCandidateAtIndex:index];
}

- (void)selectCandidateAtIndex:(NSUInteger)index {
    [UIDevice.currentDevice playInputClick];
    if ([_session choose:(NSInteger)index]) {
        [self deliverSessionToProxy];
    }
}

- (void)candidateBar:(QPCandidateBarView *)bar didTapQuickPunctuation:(NSString *)symbol {
    (void)bar;
    [UIDevice.currentDevice playInputClick];
    _lastSpaceTime = 0;
    [self verifyContextContinuity];
    [self insertDirectPunctuationOrSymbol:symbol];
}

- (void)candidateBarDidToggleExpand:(QPCandidateBarView *)bar {
    (void)bar;
    [UIDevice.currentDevice playInputClick];
    if (_expandedView.hidden) {
        if (!_session.items.count || _session.predicting) return;
        [_expandedView reloadWithCandidates:_session.items];
        _expandedView.hidden = NO;
        _keyGrid.hidden = YES;
        _candidateBar.expanded = YES;
    } else {
        [self collapseExpandedCandidates];
    }
}

- (void)expandedViewDidTapCollapse:(QPExpandedCandidatesView *)view {
    (void)view;
    [UIDevice.currentDevice playInputClick];
    [self collapseExpandedCandidates];
}

- (void)expandedViewDidTapBackspace:(QPExpandedCandidatesView *)view {
    (void)view;
    [UIDevice.currentDevice playInputClick];
    [self keyGridDidTapBackspace:_keyGrid accelerated:NO];
}

- (void)expandedViewDidTapClear:(QPExpandedCandidatesView *)view {
    (void)view;
    [UIDevice.currentDevice playInputClick];
    [_session clear];
    [self deliverSessionToProxy];
}

- (void)candidateBar:(QPCandidateBarView *)bar didLongPressCandidateAtIndex:(NSUInteger)index sourceView:(UIView *)view {
    (void)bar; (void)view;
    if (![_session canManage:(NSInteger)index]) return;
    NSString *word = _session.items[index].text;
    if ([_session manage:(NSInteger)index action:WordPin]) {
        if (QPSharedConfig.hapticsEnabled) {
            if (!_hapticLight) _hapticLight = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [_hapticLight impactOccurred];
        }
        [self showToast:[NSString stringWithFormat:@"已置顶「%@」", word]];
        [self refreshCandidateUI];
    }
}

- (void)showToast:(NSString *)message {
    [_actionToast removeFromSuperview];
    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectZero];
    lbl.text = message;
    lbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    lbl.textColor = UIColor.whiteColor;
    lbl.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.88];
    lbl.textAlignment = NSTextAlignmentCenter;
    lbl.layer.cornerRadius = 14.0;
    lbl.layer.masksToBounds = YES;
    [lbl sizeToFit];
    CGFloat w = CGRectGetWidth(lbl.bounds) + 28.0;
    lbl.frame = CGRectMake((CGRectGetWidth(self.view.bounds) - w) * 0.5, 8.0, w, 28.0);
    [_contentView addSubview:lbl];
    _actionToast = lbl;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->_actionToast == lbl) {
            [UIView animateWithDuration:0.2 animations:^{ lbl.alpha = 0; }
                             completion:^(BOOL finished) { (void)finished; [lbl removeFromSuperview]; }];
        }
    });
}

@end
