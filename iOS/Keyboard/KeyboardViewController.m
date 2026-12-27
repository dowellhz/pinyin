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
#import <CoreFoundation/CoreFoundation.h>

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
    UIImageView *_backgroundImageView;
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
    NSTimeInterval _lastGlobeSwitchTime;
    __weak UITouch *_lastGlobeTouch;
    NSUUID *_lastDocumentID;
    BOOL _proxyForcedEnglish;
    BOOL _proxyForcedNumbers;
    BOOL _isDisappearing;
    NSTimeInterval _memoryWarningCooldownUntil;
    UIView *_actionToast;
    UIControl *_candidateMenuOverlay;
    NSUInteger _managedCandidateIndex;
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
        dispatch_block_t work = ^{
            KeyboardViewController *vc = weakSelf;
            if (!vc || vc->_englishMode || vc->_isDisappearing || !vc.view.window) return;
            apply();
            [vc refreshCandidateUI];
        };
        if (NSThread.isMainThread) work();
        else dispatch_async(dispatch_get_main_queue(), work);
    };

    UIView *hostView = self.inputView ?: self.view;
    _contentView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 393, 262)];
    _contentView.translatesAutoresizingMaskIntoConstraints = NO;
    _contentView.clipsToBounds = YES;
    [hostView addSubview:_contentView];

    _backgroundImageView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _backgroundImageView.contentMode = UIViewContentModeScaleAspectFill;
    _backgroundImageView.clipsToBounds = YES;
    _backgroundImageView.userInteractionEnabled = NO;
    _backgroundImageView.hidden = YES;
    [_contentView addSubview:_backgroundImageView];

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
    _keyGrid.showsGlobeKey = NO;
    [_contentView addSubview:_keyGrid];

    _expandedView = [[QPExpandedCandidatesView alloc] initWithFrame:CGRectZero];
    _expandedView.delegate = self;
    _expandedView.hidden = YES;
    [_contentView addSubview:_expandedView];

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onThemeSettingChanged)
                                               name:QPThemeDidChangeNotification
                                             object:nil];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge const void *)self,
                                    onDarwinThemeNotification,
                                    (__bridge CFStringRef)QPDarwinThemeChangedNotification,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);

    [self updateThemeAndProxyTraits];
    if (!_englishMode && gSharedRanker.enabled) [gSharedRanker warmUp];
}

static void onDarwinThemeNotification(CFNotificationCenterRef center,
                                      void *observer,
                                      CFNotificationName name,
                                      const void *object,
                                      CFDictionaryRef userInfo) {
    (void)center; (void)name; (void)object; (void)userInfo;
    KeyboardViewController *vc = (__bridge KeyboardViewController *)observer;
    if (!vc) return;
    if (NSThread.isMainThread) {
        [vc onThemeSettingChanged];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [vc onThemeSettingChanged];
        });
    }
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                       (__bridge const void *)self,
                                       (__bridge CFStringRef)QPDarwinThemeChangedNotification,
                                       NULL);
}

- (void)onThemeSettingChanged {
    if (_isDisappearing) return;
    [self updateThemeAndProxyTraits];
    [self refreshCandidateUI];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    _isDisappearing = NO;
    _contentView.hidden = NO;
    _heightConstraint.constant = [self preferredKeyboardHeight];
    [self syncPreferences];
    [self updateThemeAndProxyTraits];
    [self refreshCandidateUI];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    _isDisappearing = YES;
    [_keyGrid cancelActiveInteractions];
    [self dismissCandidateActionMenu];
    [self collapseExpandedCandidates];
    [_actionToast removeFromSuperview];
    _actionToast = nil;
    if (_session.raw.length || _hasMarkedText) {
        [_session clear];
        if (_hasMarkedText) {
            @try {
                [self markProxyEdited];
                [self.textDocumentProxy setMarkedText:@"" selectedRange:NSMakeRange(0, 0)];
                [self.textDocumentProxy unmarkText];
            } @catch (NSException *e) { (void)e; }
            _hasMarkedText = NO;
        }
        _keyGrid.composing = NO;
        [self refreshCandidateUI];
    }
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    _contentView.hidden = YES;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat W = CGRectGetWidth(_contentView.bounds);
    CGFloat H = CGRectGetHeight(_contentView.bounds);
    _backgroundImageView.frame = _contentView.bounds;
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
    CGFloat screenW = CGRectGetWidth(self.view.bounds);
    if (self.view.window.windowScene) {
        CGSize sz = self.view.window.windowScene.screen.bounds.size;
        if (!compact) compact = (sz.width > sz.height && MIN(sz.width, sz.height) < 500.0);
        screenW = MAX(screenW, MIN(sz.width, sz.height));
    } else if (screenW < 340.0) {
        CGSize sz = UIScreen.mainScreen.bounds.size;
        if (!compact) compact = (sz.width > sz.height && MIN(sz.width, sz.height) < 500.0);
        screenW = MAX(screenW, MIN(sz.width, sz.height));
    }
    if (compact) return 204.0;
    // Match native iOS keyboard muscle-memory height across device tiers:
    // Plus / Pro Max (>= 420pt wide) -> 276pt (~46pt keys); Standard (385-419pt) -> 264pt; Mini/SE -> 256pt.
    if (screenW >= 420.0) return 276.0;
    if (screenW < 385.0 && screenW > 200.0) return 256.0;
    return 264.0;
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (!previousTraitCollection) return;
    if (previousTraitCollection.userInterfaceStyle != self.traitCollection.userInterfaceStyle ||
        previousTraitCollection.verticalSizeClass != self.traitCollection.verticalSizeClass) {
        CGFloat targetH = [self preferredKeyboardHeight];
        if (_heightConstraint && fabs(_heightConstraint.constant - targetH) > 0.5) {
            _heightConstraint.constant = targetH;
        }
        [self updateThemeAndProxyTraits];
    }
}

- (void)didReceiveMemoryWarning {
    [super didReceiveMemoryWarning];
    // Respect iOS Keyboard Extension memory ceiling: unload neural buffers and hold lexicon fallback for 15s
    // so heavy host web pages under memory pressure do not thrash-reload the 8M model on every keystroke.
    _memoryWarningCooldownUntil = NSProcessInfo.processInfo.systemUptime + 15.0;
    if (gSharedRanker.enabled) {
        gSharedRanker.enabled = NO;
    }
    [QPKeyboardTheme purgeMemoryCache];
}

#pragma mark - Preferences & Proxy Inspection

- (void)syncPreferences {
    gSharedEngine.disableCorrections = !QPSharedConfig.correctionsEnabled;
    BOOL allowSmart = QPSharedConfig.smartRankingEnabled &&
                      (NSProcessInfo.processInfo.systemUptime >= _memoryWarningCooldownUntil);
    gSharedRanker.enabled = allowSmart;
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
    QPKeyboardTheme *theme = [QPKeyboardTheme currentThemeForDark:dark];
    UIView *container = self.inputView ?: self.view;
    _contentView.backgroundColor = theme.keyboardBackground;
    container.backgroundColor = theme.keyboardBackground;
    self.view.backgroundColor = theme.keyboardBackground;
    _backgroundImageView.image = theme.backgroundImage;
    _backgroundImageView.hidden = (theme.backgroundImage == nil);
    _candidateBar.theme = theme;
    _keyGrid.theme = theme;
    _expandedView.theme = theme;
    _keyGrid.showsGlobeKey = NO;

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
        BOOL needsAscii = (kt == UIKeyboardTypeURL || kt == UIKeyboardTypeEmailAddress ||
                           kt == UIKeyboardTypeASCIICapable || kt == UIKeyboardTypeASCIICapableNumberPad);
        BOOL needsNum = (kt == UIKeyboardTypeNumberPad || kt == UIKeyboardTypeNumbersAndPunctuation ||
                         kt == UIKeyboardTypeDecimalPad || kt == UIKeyboardTypePhonePad);
        if (needsAscii) {
            if (!_englishMode) _proxyForcedEnglish = YES;
            [self setEnglishMode:YES];
        } else if (_proxyForcedEnglish) {
            _proxyForcedEnglish = NO;
            [self setEnglishMode:NO];
        }
        if (needsNum) {
            if (_keyGrid.page != QPKeyPageNumbers) _proxyForcedNumbers = YES;
            _keyGrid.page = QPKeyPageNumbers;
        } else if (_proxyForcedNumbers) {
            _proxyForcedNumbers = NO;
            _keyGrid.page = QPKeyPageLetters;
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
    [self syncPreferences];
}

- (void)markProxyEdited {
    _lastProxyEditTime = NSProcessInfo.processInfo.systemUptime;
}

- (void)textDidChange:(id<UITextInput>)textInput {
    (void)textInput;
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    NSUUID *docID = [proxy respondsToSelector:@selector(documentIdentifier)] ? proxy.documentIdentifier : nil;
    BOOL docChanged = (docID && _lastDocumentID && ![docID isEqual:_lastDocumentID]);
    if (docID) _lastDocumentID = docID;

    NSTimeInterval elapsed = NSProcessInfo.processInfo.systemUptime - _lastProxyEditTime;
    // Ignore asynchronous XPC echoes from the same text field (heavy apps/WKWebView can take 150-350ms).
    if (!docChanged && elapsed < 0.42) {
        return;
    }
    if (!docChanged && _session.raw.length && _hasMarkedText) {
        // Streaming web pages (e.g. ChatGPT ProseMirror in Chrome/Safari WKWebView) fire textDidChange:
        // continuously while the user pauses mid-pinyin. Never orphan an active IME composition unless
        // the host field was actually wiped empty (e.g. tapping a clear 'x' button).
        BOOL fieldWiped = !proxy.hasText && !proxy.documentContextBeforeInput.length;
        if (!fieldWiped) {
            return;
        }
    }
    // External cursor jump, field wipe, or field switch: close any active composition cleanly before reset.
    _virtualCursor = 0;
    if (_hasMarkedText) {
        if (!docChanged) {
            @try {
                [self markProxyEdited];
                [proxy unmarkText];
            } @catch (NSException *e) { (void)e; }
        }
        _hasMarkedText = NO;
    }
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

- (void)commitTextToProxy:(NSString *)text {
    if (!text.length) return;
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (!proxy) return;
    [self markProxyEdited];
    if (_hasMarkedText) {
        // Confirm active IME composition via setMarkedText + unmarkText (W3C/WebKit confirmComposition / compositionend).
        // Calling insertText directly while markedText is open leaves WKWebView contenteditable editors (e.g. ChatGPT
        // ProseMirror in Chrome/Safari) stuck in composing=true and triggers DOM reconciliation hangs!
        @try {
            [proxy setMarkedText:text selectedRange:NSMakeRange(text.length, 0)];
            [proxy unmarkText];
        } @catch (NSException *e) {
            (void)e;
            [proxy insertText:text];
        }
        _hasMarkedText = NO;
    } else {
        [proxy insertText:text];
    }
}

- (void)deliverSessionToProxy {
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (!proxy) return;
    NSString *commit = _session.commit;
    NSString *pending = [self formattedInlinePreedit];
    BOOL secure = [self isSecureProxy];

    [self markProxyEdited];
    if (commit.length) {
        [self commitTextToProxy:commit];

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
    if ([_session key:kVK_Return characters:@"\r" flags:0]) {
        [self deliverSessionToProxy];
        return;
    }
    NSString *raw = [_session.raw hasPrefix:@";xm"] ? [_session.raw substringFromIndex:3] : _session.raw;
    [_session clear];
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    [self markProxyEdited];
    if (raw.length) {
        [self commitTextToProxy:raw];
    } else if (_hasMarkedText) {
        @try {
            [proxy setMarkedText:@"" selectedRange:NSMakeRange(0, 0)];
            [proxy unmarkText];
        } @catch (NSException *e) { (void)e; }
        _hasMarkedText = NO;
    }
    _keyGrid.composing = NO;
    [self collapseExpandedCandidates];
    [self refreshCandidateUI];
}

- (void)refreshCandidateUI {
    [self dismissCandidateActionMenu];
    NSMutableString *tail = [NSMutableString stringWithCapacity:2];
    if (!_englishMode && _session.raw.length && ![_session.raw hasPrefix:@";"]) {
        for (NSInteger i = (NSInteger)_session.raw.length - 1; i >= 0 && tail.length < 2; --i) {
            unichar c = [_session.raw characterAtIndex:(NSUInteger)i];
            if (c == '\'') break;
            if (c >= 'A' && c <= 'Z') c = (unichar)(c - 'A' + 'a');
            if (c >= 'a' && c <= 'z') {
                [tail insertString:[NSString stringWithCharacters:&c length:1] atIndex:0];
            }
        }
    }
    _keyGrid.pinyinTail = tail;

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
        BOOL isDigit = (text.length == 1 && [text characterAtIndex:0] >= '0' && [text characterAtIndex:0] <= '9');
        if (!isDigit && [_session key:0 characters:text flags:0]) {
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

- (void)keyGrid:(QPKeyGridView *)grid didTapSwipeUpText:(NSString *)text {
    (void)grid;
    _lastSpaceTime = 0;
    [self dismissCandidateActionMenu];
    [self verifyContextContinuity];
    [self insertDirectPunctuationOrSymbol:text];
}

- (void)keyGridDidSwipeClearBackspace:(QPKeyGridView *)grid {
    (void)grid;
    _lastSpaceTime = 0;
    [self dismissCandidateActionMenu];
    if (_session.raw.length || _hasMarkedText) {
        [self keyGridPlayFeedback:_keyGrid isModifier:YES];
        [_session clear];
        [self deliverSessionToProxy];
        [self showToast:@"已清空拼音"];
    }
}

- (void)keyGridDidLongPressReturn:(QPKeyGridView *)grid {
    (void)grid;
    _lastSpaceTime = 0;
    [self dismissCandidateActionMenu];
    if (_session.raw.length) {
        [self commitRawPreedit];
    }
    if (_session.predicting) {
        [_session dismissPrediction];
        [self refreshCandidateUI];
    }
    [_session resetContext];
    [_session breakPhrase];
    [self markProxyEdited];
    // In IM boxes where Return == Send (e.g. WeChat without independent send button), '\r' inserts
    // a multi-line break in UITextView without matching shouldChangeText's [text isEqualToString:@"\n"] Send hook!
    NSString *nl = (self.textDocumentProxy.returnKeyType == UIReturnKeySend) ? @"\r" : @"\n";
    [self.textDocumentProxy insertText:nl];
    [self showToast:@"已换行"];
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
    _proxyForcedEnglish = NO;
    [self setEnglishMode:!_englishMode];
}

- (void)keyGrid:(QPKeyGridView *)grid didChangeShift:(QPShiftState)shift {
    (void)grid; (void)shift;
}

- (void)keyGrid:(QPKeyGridView *)grid didChangePage:(QPKeyPage)page {
    (void)grid; (void)page;
    _proxyForcedNumbers = NO;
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
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    UITouch *touch = event.allTouches.anyObject;
    if (!touch) {
        if ((now - _lastGlobeSwitchTime) < 0.35) return;
        _lastGlobeSwitchTime = now;
        if (_session.raw.length) [self commitRawPreedit];
        [self advanceToNextInputMode];
        return;
    }
    if (touch.phase == UITouchPhaseBegan && _session.raw.length) {
        [self commitRawPreedit];
    }
    if (self.needsInputModeSwitchKey) {
        [self handleInputModeListFromView:view withEvent:event];
        return;
    }
    // On Face ID / Dynamic Island devices (needsInputModeSwitchKey == NO), UIControlEventAllTouchEvents
    // dispatches multiple callbacks during UITouchPhaseEnded. Strictly deduplicate by touch & cooldown
    // so advanceToNextInputMode never double-fires and wedges UIKit's keyboard switcher transition!
    if (touch.phase == UITouchPhaseEnded) {
        CGPoint pt = [touch locationInView:view];
        if (!CGRectContainsPoint(CGRectInset(view.bounds, -14.0, -14.0), pt)) return;
        if (touch == _lastGlobeTouch || (now - _lastGlobeSwitchTime) < 0.45) return;
        _lastGlobeTouch = touch;
        _lastGlobeSwitchTime = now;
        [_keyGrid cancelActiveInteractions];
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

- (void)dismissCandidateActionMenu {
    [_candidateMenuOverlay removeFromSuperview];
    _candidateMenuOverlay = nil;
}

- (void)candidateBar:(QPCandidateBarView *)bar didLongPressCandidateAtIndex:(NSUInteger)index sourceView:(UIView *)view {
    (void)bar;
    if (index >= _session.items.count || ![_session canManage:(NSInteger)index]) return;
    [self dismissCandidateActionMenu];
    _managedCandidateIndex = index;

    if (QPSharedConfig.hapticsEnabled) {
        if (!_hapticLight) _hapticLight = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [_hapticLight impactOccurred];
    }

    BOOL dark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark) ||
                (self.textDocumentProxy.keyboardAppearance == UIKeyboardAppearanceDark);
    QPKeyboardTheme *theme = [QPKeyboardTheme currentThemeForDark:dark];

    UIControl *overlay = [[UIControl alloc] initWithFrame:_contentView.bounds];
    overlay.backgroundColor = UIColor.clearColor;
    overlay.accessibilityIdentifier = @"cand_menu_overlay";
    [overlay addTarget:self action:@selector(dismissCandidateActionMenu) forControlEvents:UIControlEventTouchDown];

    CGFloat menuW = 136.0, menuH = 38.0;
    CGRect srcRect = view ? [view convertRect:view.bounds toView:_contentView] : CGRectMake(24, 6, 60, 36);
    CGFloat menuX = CGRectGetMidX(srcRect) - menuW * 0.5;
    menuX = MAX(8.0, MIN(menuX, CGRectGetWidth(_contentView.bounds) - menuW - 8.0));
    CGFloat menuY = CGRectGetMaxY(srcRect) + 4.0;

    UIView *pill = [[UIView alloc] initWithFrame:CGRectMake(menuX, menuY, menuW, menuH)];
    pill.backgroundColor = theme.calloutFillColor;
    pill.layer.cornerRadius = 8.5;
    pill.layer.cornerCurve = kCACornerCurveContinuous;
    pill.layer.borderWidth = 0.6;
    pill.layer.borderColor = theme.calloutBorderColor.CGColor;
    pill.layer.shadowColor = UIColor.blackColor.CGColor;
    pill.layer.shadowOpacity = dark ? 0.45 : 0.16;
    pill.layer.shadowRadius = 8.0;
    pill.layer.shadowOffset = CGSizeMake(0, 3.0);

    UIButton *pinBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    pinBtn.frame = CGRectMake(0, 0, menuW * 0.5, menuH);
    [pinBtn setTitle:@"置顶" forState:UIControlStateNormal];
    [pinBtn setTitleColor:theme.keyTextColor forState:UIControlStateNormal];
    pinBtn.titleLabel.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
    pinBtn.accessibilityIdentifier = @"cand_action_pin";
    [pinBtn addTarget:self action:@selector(onCandidateMenuPin) forControlEvents:UIControlEventTouchUpInside];
    [pill addSubview:pinBtn];

    UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(menuW * 0.5 - 0.3, 10.0, 0.6, menuH - 20.0)];
    sep.backgroundColor = theme.dividerColor;
    [pill addSubview:sep];

    UIButton *delBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    delBtn.frame = CGRectMake(menuW * 0.5, 0, menuW * 0.5, menuH);
    [delBtn setTitle:@"删词" forState:UIControlStateNormal];
    [delBtn setTitleColor:theme.keyTextColor forState:UIControlStateNormal];
    delBtn.titleLabel.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
    delBtn.accessibilityIdentifier = @"cand_action_forget";
    [delBtn addTarget:self action:@selector(onCandidateMenuForget) forControlEvents:UIControlEventTouchUpInside];
    [pill addSubview:delBtn];

    [overlay addSubview:pill];
    [_contentView addSubview:overlay];
    _candidateMenuOverlay = overlay;
}

- (void)onCandidateMenuPin {
    NSUInteger idx = _managedCandidateIndex;
    [self dismissCandidateActionMenu];
    if (idx >= _session.items.count || ![_session canManage:(NSInteger)idx]) return;
    NSString *word = _session.items[idx].text;
    if ([_session manage:(NSInteger)idx action:WordPin]) {
        [self showToast:[NSString stringWithFormat:@"已置顶「%@」", word]];
        [self refreshCandidateUI];
    }
}

- (void)onCandidateMenuForget {
    NSUInteger idx = _managedCandidateIndex;
    [self dismissCandidateActionMenu];
    if (idx >= _session.items.count || ![_session canManage:(NSInteger)idx]) return;
    NSString *word = _session.items[idx].text;
    if ([_session manage:(NSInteger)idx action:WordForget]) {
        [self showToast:[NSString stringWithFormat:@"已移除「%@」", word]];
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
