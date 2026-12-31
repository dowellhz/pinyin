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
#import "QPThemePickerView.h"
#import "QPMarkedAnchor.h"
#import "QPProxyTransaction.h"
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

typedef NS_ENUM(NSUInteger, QPProxyContinuityState) {
    QPProxyContinuityIntact = 0,
    QPProxyContinuitySwitched,
    QPProxyContinuityUnverified
};

@interface KeyboardViewController () <QPKeyGridDelegate, QPCandidateBarDelegate, QPExpandedCandidatesDelegate>
@end

@implementation KeyboardViewController {
    Session *_session;
    UIView *_contentView;
#ifdef QINGPIN_TESTING
    CGRect _simulatedFoldRegion;
#endif
    UIImageView *_backgroundImageView;
    QPCandidateBarView *_candidateBar;
    QPKeyGridView *_keyGrid;
    QPExpandedCandidatesView *_expandedView;
    QPThemePickerView *_themePickerView;
    NSLayoutConstraint *_heightConstraint;
    UIImpactFeedbackGenerator *_hapticLight;
    UISelectionFeedbackGenerator *_hapticSelect;
    BOOL _englishMode;
    BOOL _hasMarkedText;
    BOOL _needsUnmarkBeforeNextEdit;
    NSString *_lastDeliveredRaw;
    NSString *_lastDeliveredT9Filter;
    BOOL _proxyReportedMarkedPresence;
    QPMarkedAnchorState _markedAnchor;
    NSTimeInterval _lastProxyEditTime;
    NSUInteger _virtualCursor;
    NSTimeInterval _lastSpaceTime;
    NSTimeInterval _lastGlobeSwitchTime;
    __weak UITouch *_lastGlobeTouch;
    NSUUID *_lastDocumentID;
    BOOL _proxyForcedEnglish;
    BOOL _proxyForcedNumbers;
    BOOL _hardwarePinyinOverride;
    BOOL _hardwareShiftTapArmed;
    BOOL _inHardwareKeyDispatch;
    BOOL _isDisappearing;
    NSTimeInterval _memoryWarningCooldownUntil;
    UIView *_actionToast;
    UIControl *_candidateMenuOverlay;
    NSUInteger _managedCandidateIndex;
}

#pragma mark - View Lifecycle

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
    [self reloadHostSettings];

    __weak KeyboardViewController *weakSelf = self;
    _session.refreshCandidates = ^(dispatch_block_t apply) {
        dispatch_block_t work = ^{
            [weakSelf handleLateRankingRefresh:apply];
        };
        if (NSThread.isMainThread) work();
        else dispatch_async(dispatch_get_main_queue(), work);
    };

    UIView *hostView = self.inputView ?: self.view;
    _contentView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 393, 262)];
    _contentView.translatesAutoresizingMaskIntoConstraints = NO;
    _contentView.clipsToBounds = YES;
    [hostView addSubview:_contentView];

    // The theme fills the entire input view, independently of the two key groups.
    _backgroundImageView = [[UIImageView alloc] initWithFrame:hostView.bounds];
    _backgroundImageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _backgroundImageView.contentMode = UIViewContentModeScaleAspectFill;
    _backgroundImageView.clipsToBounds = YES;
    _backgroundImageView.userInteractionEnabled = NO;
    _backgroundImageView.hidden = YES;
    [hostView insertSubview:_backgroundImageView belowSubview:_contentView];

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
    _candidateBar.showsThemeButton = YES;
    [_contentView addSubview:_candidateBar];

    _keyGrid = [[QPKeyGridView alloc] initWithFrame:CGRectZero];
    _keyGrid.delegate = self;
    _keyGrid.showsGlobeKey = self.needsInputModeSwitchKey;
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
                                    (__bridge CFStringRef)QPDarwinThemeChangedNotification(),
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);

    [self updateThemeAndProxyTraits];
    if (!_englishMode && gSharedRanker.enabled) [gSharedRanker warmUp];
}

- (void)reloadHostSettings {
    NSUInteger epoch = gSharedLearning.epoch;
    [QPSharedConfig applyHostSettingsToStore:gSharedLearning];
    if (epoch != gSharedLearning.epoch) {
        [_session discardPendingChoices];
        [_session breakPhrase];
        [_session purgeIdleState];
        [self dismissCandidateActionMenu];
    }
    [self syncPreferences];
}

- (void)onHostSettingsChanged {
    if (_isDisappearing) return;
    [self reloadHostSettings];
    [self updateThemeAndProxyTraits];
    [self refreshCandidateUI];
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
        [vc onHostSettingsChanged];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [vc onHostSettingsChanged];
        });
    }
}

- (void)dealloc {
    QPClearMarkedAnchor(&_markedAnchor);
    [NSNotificationCenter.defaultCenter removeObserver:self];
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                       (__bridge const void *)self,
                                       (__bridge CFStringRef)QPDarwinThemeChangedNotification(),
                                       NULL);
}

- (void)onThemeSettingChanged {
    if (_isDisappearing) return;
    [self applyLayoutModePreference];
    [self updateThemeAndProxyTraits];
    [self refreshCandidateUI];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    _isDisappearing = NO;
    _lastSpaceTime = 0;
    _needsUnmarkBeforeNextEdit = NO;
    _lastDeliveredRaw = nil;
    _lastDeliveredT9Filter = nil;
    NSUUID *appearDoc = QPProxyDocumentID(self.textDocumentProxy);
    if (appearDoc) _lastDocumentID = appearDoc;
    _contentView.hidden = NO;
    _heightConstraint.constant = [self preferredKeyboardHeight];
    [self reloadHostSettings];
    [self updateThemeAndProxyTraits];
    [self refreshCandidateUI];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    _isDisappearing = YES;
    BOOL wasMarked = _hasMarkedText;
    NSUUID *ownedDoc = _lastDocumentID;
    _hasMarkedText = NO;
    _needsUnmarkBeforeNextEdit = NO;
    _lastDeliveredRaw = nil;
    _lastDeliveredT9Filter = nil;
    [_keyGrid cancelActiveInteractions];
    [self dismissCandidateActionMenu];
    [self collapseThemePicker];
    [self collapseExpandedCandidates];
    [_actionToast removeFromSuperview];
    _actionToast = nil;
    if (wasMarked && ownedDoc != nil) {
        id<UITextDocumentProxy> proxy = self.textDocumentProxy;
        NSUUID *curDoc = nil;
        if (proxy && QPQueryProxyDocumentID(proxy, &curDoc) && QPProxyDocumentConfirmedSame(ownedDoc, curDoc)) {
            [self markProxyEdited];
            BOOL switchedOrLost = NO;
            [self setAndUnmarkText:@"" inProxy:proxy expectedDoc:ownedDoc outSwitchedOrLost:&switchedOrLost];
            _hasMarkedText = NO;
            _needsUnmarkBeforeNextEdit = NO;
        }
    }
    [_session clear];
    _keyGrid.composing = NO;
    [self purgeTransientPrivacyState:YES];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    _contentView.hidden = YES;
}

- (BOOL)isPadLayout {
#ifdef QINGPIN_TESTING
    if (_testingInterfaceIdiom) return _testingInterfaceIdiom.integerValue == UIUserInterfaceIdiomPad;
#endif
    return UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
}

- (CGRect)verticalFoldForContent {
    CGFloat W = CGRectGetWidth(_contentView.bounds);
    CGFloat H = CGRectGetHeight(_contentView.bounds);
    CGRect fold = CGRectNull;
#ifdef QINGPIN_TESTING
    if (!CGRectIsEmpty(_simulatedFoldRegion)) {
        fold = _simulatedFoldRegion;
    } else
#endif
    {
#if defined(__IPHONE_27_1) && __IPHONE_OS_VERSION_MAX_ALLOWED >= 270100
        if (@available(iOS 27.1, *)) {
            for (UIViewReservedRegionKind *kind in @[[UIViewReservedRegionKind divisionRegionKind],
                                                     [UIViewReservedRegionKind occlusionRegionKind]]) {
                for (UIViewReservedRegion *region in [_contentView reservedRegionsOfKind:kind]) {
                    if (!region.isActive) continue;
                    CGRect r = CGRectIntersection(region.frame, _contentView.bounds);
                    if (CGRectIsEmpty(r) || r.size.height <= r.size.width || r.size.height < H * 0.4 ||
                        CGRectGetMidX(r) < W * 0.3 || CGRectGetMidX(r) > W * 0.7) continue;
                    fold = CGRectUnion(fold, r);
                }
            }
        }
#endif
    }
    if (!CGRectIsEmpty(fold)) {
        if (CGRectGetHeight(fold) <= CGRectGetWidth(fold) ||
            MIN(CGRectGetMinX(fold), W - CGRectGetMaxX(fold)) < 200.0) return CGRectZero;
        return CGRectMake(fold.origin.x, 0, fold.size.width, H);
    }
    // Some keyboard hosts inset the extension and do not propagate the screen division.
    if (![self isPadLayout] && W >= 780.0 && H >= 245.0 && H < 295.0) {
        return CGRectMake((W - 36.0) * 0.5, 0, 36.0, H);
    }
    return CGRectZero;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat W = CGRectGetWidth(_contentView.bounds);
    CGFloat H = CGRectGetHeight(_contentView.bounds);
    CGFloat targetH = [self preferredKeyboardHeight];
    if (_heightConstraint && fabs(_heightConstraint.constant - targetH) > 0.5) {
        _heightConstraint.constant = targetH;
    }
    CGFloat barH = 52.0;
    if (H < 220.0) {
        barH = 44.0;
    } else if (H <= 268.0 && W >= 445.0) {
        barH = 50.0;
    } else if (W >= 600.0 && H >= 300.0) {
        barH = 54.0 + round(MIN(1.0, MAX(0.0, (H - 312.0) / 44.0)) * 2.0);
    }
    _candidateBar.frame = CGRectMake(0, 0, W, barH);
    CGRect bodyFrame = CGRectMake(0, barH, W, MAX(0, H - barH));
    _keyGrid.frame = bodyFrame;
    _expandedView.frame = bodyFrame;
    CGRect fold = [self verticalFoldForContent];
    _candidateBar.verticalFold = CGRectIsEmpty(fold) ? CGRectZero : CGRectMake(fold.origin.x, 0, fold.size.width, barH);
    _keyGrid.verticalFold = CGRectIsEmpty(fold) ? CGRectZero : CGRectMake(fold.origin.x, 0, fold.size.width, bodyFrame.size.height);
    _expandedView.verticalFold = _keyGrid.verticalFold;
    _themePickerView.verticalFold = _keyGrid.verticalFold;
    if (_themePickerView) {
        _themePickerView.frame = bodyFrame;
    }
}

- (CGFloat)preferredKeyboardHeight {
    CGFloat viewW = CGRectGetWidth((self.inputView ?: self.view).bounds);
    BOOL isPadIdiom = [self isPadLayout];
    CGSize sz = CGSizeZero;
#ifdef QINGPIN_TESTING
    if (self.view.window && CGRectGetHeight(self.view.window.bounds) >= 440.0) {
        sz = self.view.window.bounds.size;
    } else
#endif
    if (self.view.window.windowScene) {
        sz = self.view.window.windowScene.screen.bounds.size;
    } else {
        sz = UIScreen.mainScreen.bounds.size;
    }

    if (isPadIdiom) {
        if (viewW >= 200.0 && viewW < 500.0) {
            // iPad Floating Keyboard (~320pt) or narrow Slide Over column: use compact phone proportions.
            if (viewW < 385.0) return 254.0;
            return (viewW >= 420.0) ? 276.0 : 264.0;
        }
        CGFloat effW = (viewW >= 500.0) ? viewW : MAX(sz.width, 768.0);
        if (effW < 600.0) return 276.0 + round((effW - 500.0) * 0.36);
        return 312.0 + round(MIN(1.0, MAX(0.0, (effW - 834.0) / 198.0)) * 44.0);
    }

    CGFloat screenH = sz.height;
    BOOL compact = (self.traitCollection.verticalSizeClass == UIUserInterfaceSizeClassCompact) ||
                   (sz.width > sz.height && MIN(sz.width, sz.height) < 500.0);
#ifdef QINGPIN_TESTING
    // A resized test window keeps the simulator's original vertical size class.
    if (_testingInterfaceIdiom) compact = sz.width > sz.height && sz.height < 500.0;
#endif
    if (compact) return 204.0;

    CGFloat effW = (viewW >= 200.0) ? viewW : sz.width;
    // Foldable phone layout:
    // - Unfolded inner landscape (~951 x 669pt): keep total height compact (266pt) so <40% of 669pt height is used.
    // - Unfolded inner portrait (~669 x 951pt): comfortable 286pt mid-tablet height below horizontal crease.
    // - Folded outer cover portrait (~466 x 678pt): 256pt preserves 20pt extra viewport on the 678pt cover screen.
    if (effW >= 780.0 && screenH >= 500.0 && screenH < 760.0) {
        return 266.0;
    }
    if (effW >= 600.0 && effW < 744.0 && screenH >= 760.0) {
        return 286.0;
    }
    if (effW >= 445.0 && effW < 560.0 && screenH >= 500.0 && screenH < 740.0) {
        return 256.0;
    }
    if (effW >= 744.0) {
        return (effW >= 980.0) ? 356.0 : 312.0;
    }

    // Standard iPhone tiers: Plus / Pro Max (>= 420pt) -> 276pt; Standard (385-419pt) -> 264pt; Mini/SE -> 256pt.
    CGFloat portraitW = MAX(effW, MIN(sz.width, sz.height));
    if (portraitW >= 420.0) return 276.0;
    if (portraitW < 385.0 && portraitW > 200.0) return 256.0;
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
    [self collapseThemePicker];
    if (!_session.raw.length) {
        [self purgeTransientPrivacyState:YES];
        [self refreshCandidateUI];
    }
    [QPKeyboardTheme purgeMemoryCache];
}

#pragma mark - Preferences, Privacy & Theme Traits

- (void)clearMarkedAnchors {
    _proxyReportedMarkedPresence = NO;
    QPClearMarkedAnchor(&_markedAnchor);
}

- (void)purgeTransientPrivacyState:(BOOL)scrubCandidateButtons {
    [self clearMarkedAnchors];
    _virtualCursor = 0;
    _lastSpaceTime = 0;
    _lastDeliveredRaw = nil;
    _lastDeliveredT9Filter = nil;
    if (_session.inlinePrefix.length) [_session clear];
    [_session discardPendingChoices];
    [_session breakPhrase];
    [_session purgeIdleState];
    if (scrubCandidateButtons) {
        [_candidateBar purgeSensitiveTitles];
        [_expandedView purgeSensitiveTitles];
    }
}

- (void)applyLayoutModePreference {
    BOOL wantT9 = (QPSharedConfig.keyboardLayoutMode == QPKeyboardLayout9Key);
    if (!wantT9 || _englishMode) _hardwarePinyinOverride = NO;
    BOOL activeT9 = wantT9 && !_englishMode && !_hardwarePinyinOverride;
    if (_session.t9Mode != activeT9) {
        if (_session.raw.length) [self commitRawPreedit];
        _session.t9Mode = activeT9;
    }
    if (_keyGrid) _keyGrid.t9Layout = activeT9;
    if (_candidateBar) _candidateBar.t9Layout = activeT9;
}

- (void)syncPreferences {
    gSharedEngine.disableCorrections = !QPSharedConfig.correctionsEnabled;
    BOOL allowSmart = QPSharedConfig.smartRankingEnabled &&
                      (NSProcessInfo.processInfo.systemUptime >= _memoryWarningCooldownUntil);
    gSharedRanker.enabled = allowSmart;
    _session.predictionsEnabled = QPSharedConfig.predictionsEnabled;
    [self applyLayoutModePreference];
}

// Always queries secureTextEntry live (never cached across synchronous XPC boundaries).
// Only QPProxySecureConfirmedNonSecure is treated as non-secure; ConfirmedSecure and Unknown both fail closed,
// detaching `_session.learning` immediately so personal learned/pinned phrases never participate in candidate
// generation or persistence while security is active or unverified.
- (QPProxySecureStatus)queryLiveProxySecureStatus:(nullable id<UITextDocumentProxy>)proxy {
    QPProxySecureStatus status = QPQueryProxySecureStatus(proxy);
    if (status != QPProxySecureConfirmedNonSecure) {
        _session.learning = nil;
        [self purgeTransientPrivacyState:(!_session.raw.length)];
    } else if (_session.learning != gSharedLearning) {
        _session.learning = gSharedLearning;
    }
    return status;
}

- (BOOL)isSecureProxy {
    return [self queryLiveProxySecureStatus:self.textDocumentProxy] != QPProxySecureConfirmedNonSecure;
}

- (BOOL)isSystemOrProxyDark {
    return (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark) ||
           (self.textDocumentProxy.keyboardAppearance == UIKeyboardAppearanceDark);
}

- (void)reloadThemePickerIfVisible:(QPKeyboardTheme *)theme {
    if (!_themePickerView || _themePickerView.hidden) return;
    [_themePickerView reloadWithTheme:theme
                     activeIdentifier:QPSharedConfig.themeIdentifier
                               t9Mode:(QPSharedConfig.keyboardLayoutMode == QPKeyboardLayout9Key)
                           systemDark:[self isSystemOrProxyDark]];
}

- (void)updateThemeAndProxyTraits {
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    BOOL dark = [self isSystemOrProxyDark];
    NSString *identifier = QPSharedConfig.themeIdentifier;
    if (_keyGrid.theme.isTextured && ![_keyGrid.theme.identifier isEqualToString:identifier]) {
        // The visible views also own the old textures. Release those references
        // before the cache evicts the old theme and decodes the next one.
        QPKeyboardTheme *plain = [QPKeyboardTheme themeForDark:dark];
        _backgroundImageView.image = nil;
        _candidateBar.theme = plain;
        _keyGrid.theme = plain;
        _expandedView.theme = plain;
    }
    QPKeyboardTheme *theme = [QPKeyboardTheme themeWithIdentifier:identifier dark:dark];
    (self.inputView ?: self.view).backgroundColor = theme.keyboardBackground;
    _backgroundImageView.image = theme.backgroundImage;
    _backgroundImageView.hidden = (theme.backgroundImage == nil);
    _candidateBar.theme = theme;
    _keyGrid.theme = theme;
    _expandedView.theme = theme;
    [self reloadThemePickerIfVisible:theme];
    _keyGrid.showsGlobeKey = self.needsInputModeSwitchKey;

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
    _session.t9Mode = (!english && QPSharedConfig.keyboardLayoutMode == QPKeyboardLayout9Key);
    _keyGrid.englishMode = english;
    _candidateBar.englishMode = english;
    [self collapseThemePicker];
    [self collapseExpandedCandidates];
    [self refreshCandidateUI];
}

#pragma mark - Unified UITextDocumentProxy State Machine & Late Ranking

- (void)markProxyEdited {
    _lastProxyEditTime = NSProcessInfo.processInfo.systemUptime;
}

- (void)abortCompositionAndRefreshUIWithDiscard:(BOOL)discardChoices
                                         secure:(BOOL)secureNow
                                  refreshTraits:(BOOL)refreshTraits {
    _virtualCursor = 0;
    _lastDeliveredRaw = nil;
    _lastDeliveredT9Filter = nil;
    [self clearMarkedAnchors];
    if (discardChoices) [_session discardPendingChoices];
    [_session clear];
    [_session purgeIdleState];
    _keyGrid.composing = NO;
    if (_hardwarePinyinOverride) {
        _hardwarePinyinOverride = NO;
        [self applyLayoutModePreference];
    }
    [self collapseExpandedCandidates];
    if (secureNow) [self purgeTransientPrivacyState:YES];
    if (refreshTraits) [self updateThemeAndProxyTraits];
    [self refreshCandidateUI];
}

- (void)resetForSilentTargetTransitionTo:(nullable NSUUID *)newDoc
                             docSwitched:(BOOL)docSwitched
                                  secure:(BOOL)secureNow
                          discardChoices:(BOOL)discardChoices {
    BOOL wasMarked = _hasMarkedText;
    _hasMarkedText = NO;
    _needsUnmarkBeforeNextEdit = (!docSwitched && wasMarked);
    _lastSpaceTime = 0;
    if (docSwitched && newDoc) _lastDocumentID = newDoc;
    [self abortCompositionAndRefreshUIWithDiscard:discardChoices secure:secureNow refreshTraits:docSwitched];
}

- (void)resetForSilentProxySwitchTo:(nullable NSUUID *)newDoc
                             secure:(BOOL)secureNow
                     discardChoices:(BOOL)discardChoices {
    [self resetForSilentTargetTransitionTo:newDoc docSwitched:YES secure:secureNow discardChoices:discardChoices];
}

- (void)applyPostRPCDocState:(nullable NSUUID *)afterDoc
                       docOK:(BOOL)afterOK
                    switched:(BOOL)switched
                 markMutated:(BOOL)markMutated {
    if (switched) {
        _hasMarkedText = NO;
        _needsUnmarkBeforeNextEdit = NO;
        _lastSpaceTime = 0;
        _lastDocumentID = afterDoc;
    } else if (!afterOK && markMutated) {
        _hasMarkedText = NO;
        _needsUnmarkBeforeNextEdit = YES;
    }
}

- (BOOL)checkLateRankingProxy:(id<UITextDocumentProxy>)proxy
                  expectedDoc:(NSUUID *)beforeDoc
             savedAnchorValid:(BOOL)anchorValid
            outTargetVerified:(BOOL *)outTargetVerified {
    if (outTargetVerified) *outTargetVerified = NO;
    NSUUID *afterDoc = nil;
    BOOL afterDocOK = QPQueryProxyDocumentID(proxy, &afterDoc);
    QPProxySecureStatus secStatus = [self queryLiveProxySecureStatus:proxy];
    BOOL docSwitched = (beforeDoc && afterDocOK && afterDoc && ![beforeDoc isEqual:afterDoc]);
    BOOL turnedSecure = (secStatus == QPProxySecureConfirmedSecure && anchorValid);
    if (docSwitched || turnedSecure) {
        [self resetForSilentTargetTransitionTo:afterDoc
                                   docSwitched:docSwitched
                                        secure:(secStatus != QPProxySecureConfirmedNonSecure)
                                discardChoices:YES];
        return YES;
    }
    if (outTargetVerified) {
        *outTargetVerified = (beforeDoc && afterDocOK && afterDoc && [beforeDoc isEqual:afterDoc] &&
                              secStatus == QPProxySecureConfirmedNonSecure);
    }
    return NO;
}

// Executes a two-step host mutation (e.g. deleteBackward + insertText, or insertText + adjustCursor),
// re-verifying documentIdentifier and optional non-secure state between the two XPC calls so step 2
// can NEVER mutate a newly focused field B.
- (BOOL)performTwoStepWriteInProxy:(id<UITextDocumentProxy>)proxy
                       expectedDoc:(nullable NSUUID *)beforeDoc
                  requireNonSecure:(BOOL)requireNonSecure
                         firstStep:(void (NS_NOESCAPE ^)(void))firstStep
                        secondStep:(void (NS_NOESCAPE ^)(void))secondStep
                       outSwitched:(nullable BOOL *)outSwitched {
    if (outSwitched) *outSwitched = NO;
    [self markProxyEdited];
    BOOL firstOK = QPProxyPerformWrite(proxy, firstStep);
    NSUUID *midDoc = nil;
    BOOL midDocOK = QPQueryProxyDocumentID(proxy, &midDoc);
    BOOL midSwitched = midDocOK && QPProxyDocumentSwitched(beforeDoc, midDoc);
    BOOL midSec = ([self queryLiveProxySecureStatus:proxy] != QPProxySecureConfirmedNonSecure);
    if (midSwitched) {
        if (outSwitched) *outSwitched = YES;
        [self resetForSilentProxySwitchTo:midDoc secure:midSec discardChoices:YES];
        return NO;
    }
    if (!firstOK || !midDocOK || (requireNonSecure && midSec)) {
        return NO;
    }
    [self markProxyEdited];
    BOOL secondOK = QPProxyPerformWrite(proxy, secondStep);
    NSUUID *endDoc = nil;
    BOOL endDocOK = QPQueryProxyDocumentID(proxy, &endDoc);
    BOOL endSwitched = endDocOK && QPProxyDocumentSwitched(beforeDoc, endDoc);
    BOOL endSec = ([self queryLiveProxySecureStatus:proxy] != QPProxySecureConfirmedNonSecure);
    if (endSwitched) {
        if (outSwitched) *outSwitched = YES;
        [self resetForSilentProxySwitchTo:endDoc secure:endSec discardChoices:YES];
        return NO;
    }
    return secondOK && endDocOK && (!requireNonSecure || !endSec);
}

- (void)handleLateRankingRefresh:(dispatch_block_t)apply {
    UIWindow *win = self.view.window ?: self.inputView.window;
    if (_englishMode || _isDisappearing || !win || !_session.raw.length) return;
    if (_candidateBar.hasActiveCandidateTouch || _expandedView.hasActiveCandidateTouch ||
        _candidateMenuOverlay != nil) return;

    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    // Capture non-secure anchor validity BEFORE querying live secure status (which purges `_markedAnchor`).
    const BOOL hadNonSecureAnchor = _markedAnchor.valid;
    NSUUID *currentDoc = nil;
    BOOL docOK = QPQueryProxyDocumentID(proxy, &currentDoc);
    QPProxySecureStatus secStatus = [self queryLiveProxySecureStatus:proxy];

    BOOL preSwitched = docOK && currentDoc != nil &&
                       ((_lastDocumentID != nil && ![_lastDocumentID isEqual:currentDoc]) ||
                        (_lastDocumentID == nil && (_session.raw.length > 0 || _hasMarkedText)));
    BOOL turnedSecure = (secStatus == QPProxySecureConfirmedSecure &&
                         (hadNonSecureAnchor || _session.raw.length > 0 || _hasMarkedText));
    if (preSwitched || turnedSecure) {
        [self resetForSilentTargetTransitionTo:currentDoc
                                   docSwitched:preSwitched
                                        secure:(secStatus != QPProxySecureConfirmedNonSecure)
                                discardChoices:YES];
        return;
    }

    const BOOL isT9 = _session.t9Mode;
    // Abandon asynchronous lateRanking whenever target identity or non-secure status cannot be verified.
    if (!proxy || !docOK || secStatus != QPProxySecureConfirmedNonSecure ||
        (_lastDocumentID != nil && currentDoc == nil) ||
        (isT9 && _hasMarkedText && (currentDoc == nil || _lastDocumentID == nil))) {
        return;
    }

    NSArray<Candidate *> *prevItems = _session.items;
    NSString *prevPreedit = isT9 ? ([self formattedInlinePreedit] ?: @"") : @"";
    apply();

    if (isT9 && _hasMarkedText && !_needsUnmarkBeforeNextEdit) {
        NSString *nextPreedit = [self formattedInlinePreedit];
        if (nextPreedit.length > 0 && ![nextPreedit isEqualToString:prevPreedit]) {
            NSUUID *beforeDoc = currentDoc;
            QPMarkedAnchorState savedAnchor __attribute__((cleanup(QPClearMarkedAnchor))) = _markedAnchor;
            BOOL savedReported = _proxyReportedMarkedPresence;
            QPMarkedAnchorState nextAnchor __attribute__((cleanup(QPClearMarkedAnchor))) = savedAnchor;
            QPUpdateMarkedAnchorPending(&nextAnchor, nextPreedit);

            [self markProxyEdited];
            BOOL setMarkedThrew = NO;
            @try {
                [proxy setMarkedText:nextPreedit selectedRange:NSMakeRange(nextPreedit.length, 0)];
            } @catch (NSException *e) {
                (void)e;
                setMarkedThrew = YES;
            }

            BOOL targetVerified = NO;
            if ([self checkLateRankingProxy:proxy
                                expectedDoc:beforeDoc
                           savedAnchorValid:savedAnchor.valid
                          outTargetVerified:&targetVerified]) {
                return;
            }

            if (setMarkedThrew) {
                BOOL hostAcceptedNext = NO;
                if (targetVerified && savedAnchor.valid &&
                    !QPAnchorTagEqual(nextAnchor.pending, savedAnchor.pending)) {
                    @try {
                        NSString *nowBefore = proxy.documentContextBeforeInput ?: @"";
                        hostAcceptedNext = QPMarkedAnchorMatchesActiveBefore(&nextAnchor, nowBefore);
                    } @catch (NSException *e) {
                        (void)e;
                    }
                    if ([self checkLateRankingProxy:proxy
                                        expectedDoc:beforeDoc
                                   savedAnchorValid:savedAnchor.valid
                                  outTargetVerified:&targetVerified]) {
                        return;
                    }
                }
                // Re-verify document identity and secure state right after any context read, then issue one
                // idempotent synchronizing setMarkedText: whenever targetVerified holds.
                if (!hostAcceptedNext && targetVerified) {
                    BOOL retryThrew = NO;
                    [self markProxyEdited];
                    @try {
                        [proxy setMarkedText:nextPreedit selectedRange:NSMakeRange(nextPreedit.length, 0)];
                    } @catch (NSException *e) {
                        (void)e;
                        retryThrew = YES;
                    }
                    BOOL retryVerified = NO;
                    if ([self checkLateRankingProxy:proxy
                                        expectedDoc:beforeDoc
                                   savedAnchorValid:savedAnchor.valid
                                  outTargetVerified:&retryVerified]) {
                        return;
                    }
                    if (!retryThrew && retryVerified) {
                        hostAcceptedNext = YES;
                    }
                }
                if (!hostAcceptedNext) {
                    QPMarkedAnchorState reconciledAnchor __attribute__((cleanup(QPClearMarkedAnchor))) = savedAnchor;
                    if (reconciledAnchor.valid) {
                        reconciledAnchor.previous = nextAnchor.pending;
                    }
                    _markedAnchor = reconciledAnchor;
                    _proxyReportedMarkedPresence = savedReported;
                    [_session restoreItems:prevItems];
                    [self refreshCandidateUI];
                    return;
                }
            } else if (!targetVerified) {
                [self refreshCandidateUI];
                return;
            }

            _markedAnchor = nextAnchor;
            _lastDeliveredRaw = [_session.raw copy];
            _lastDeliveredT9Filter = [_session.t9FilterSyllable copy];
            BOOL hasAny = NO;
            NSUUID *obsDoc = nil;
            QPProxyContextReadStatus presSt = QPProxyReadVerifiedHasTextOrSelection(proxy,
                                                                                    beforeDoc,
                                                                                    YES,
                                                                                    &hasAny,
                                                                                    &obsDoc);
            if (presSt.docSwitched || presSt.secureStatus == QPProxySecureConfirmedSecure) {
                [self resetForSilentTargetTransitionTo:obsDoc
                                           docSwitched:presSt.docSwitched
                                                secure:(presSt.secureStatus != QPProxySecureConfirmedNonSecure)
                                        discardChoices:YES];
                return;
            }
            if (presSt.secureStatus != QPProxySecureConfirmedNonSecure) {
                [self purgeTransientPrivacyState:NO];
            } else if (presSt.ok && hasAny) {
                _proxyReportedMarkedPresence = YES;
            }
        }
    }
    [self refreshCandidateUI];
}

- (void)textWillChange:(id<UITextInput>)textInput {
    (void)textInput;
    _lastSpaceTime = 0;
    [self syncPreferences];
}

- (void)textDidChange:(id<UITextInput>)textInput {
    (void)textInput;
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    NSUUID *ownedDoc = _lastDocumentID;
    NSUUID *docID = nil;
    BOOL docOK = QPQueryProxyDocumentID(proxy, &docID);
    BOOL docChanged = docOK && docID != nil &&
                      ((ownedDoc != nil && ![docID isEqual:ownedDoc]) ||
                       (ownedDoc == nil &&
                        (_session.raw.length > 0 || _hasMarkedText || _virtualCursor > 0 || _session.context.length > 0)));
    if (docOK && docID) _lastDocumentID = docID;

    const BOOL hadNonSecureAnchor = _markedAnchor.valid;
    QPProxySecureStatus secStatus = [self queryLiveProxySecureStatus:proxy];
    BOOL secure = (secStatus != QPProxySecureConfirmedNonSecure);

    if (!docChanged && docOK && _hasMarkedText && !secure) {
        BOOL initialHasAny = NO;
        NSUUID *obsDoc = nil;
        QPProxyContextReadStatus presSt = QPProxyReadVerifiedHasTextOrSelection(proxy,
                                                                                docID,
                                                                                (docID != nil),
                                                                                &initialHasAny,
                                                                                &obsDoc);
        if (presSt.docSwitched) {
            docChanged = YES;
            if (obsDoc) _lastDocumentID = obsDoc;
        } else if (!presSt.docOK) {
            docOK = NO;
        }
        if (presSt.secureStatus != QPProxySecureConfirmedNonSecure) {
            [self purgeTransientPrivacyState:(!_session.raw.length)];
            secStatus = presSt.secureStatus;
            secure = YES;
        } else if (presSt.ok && initialHasAny) {
            _proxyReportedMarkedPresence = YES;
        }
    }

    NSTimeInterval elapsed = NSProcessInfo.processInfo.systemUptime - _lastProxyEditTime;
    if (!docChanged && _session.raw.length && _hasMarkedText) {
        if (secure) {
            if (secStatus != QPProxySecureConfirmedSecure && !hadNonSecureAnchor && elapsed < 0.42) return;
        } else if (hadNonSecureAnchor && docOK) {
            BOOL keepComposing = NO;
            @autoreleasepool {
                NSString *nowBefore = @"";
                NSString *nowAfter = @"";
                BOOL hasTextOrSel = NO;
                NSUUID *obsDoc = nil;
                QPProxyContextReadStatus ctxSt = QPProxyReadVerifiedSurroundingContext(proxy,
                                                                                       docID,
                                                                                       (docID != nil),
                                                                                       &nowBefore,
                                                                                       &nowAfter,
                                                                                       &hasTextOrSel,
                                                                                       &obsDoc);
                if (ctxSt.docSwitched) {
                    docChanged = YES;
                    if (obsDoc) _lastDocumentID = obsDoc;
                } else if (!ctxSt.docOK) {
                    docOK = NO;
                }
                if (ctxSt.ok) {
                    // Preserve composition across XPC echoes and streaming web DOM updates when surrounding
                    // anchors remain intact, while immediately catching Clear (x) taps & cursor jumps.
                    keepComposing = QPMarkedAnchorMatchesSurroundingContext(&_markedAnchor,
                                                                            nowBefore,
                                                                            nowAfter,
                                                                            _proxyReportedMarkedPresence,
                                                                            hasTextOrSel,
                                                                            elapsed < 0.42);
                } else if (ctxSt.secureStatus != QPProxySecureConfirmedNonSecure) {
                    [self purgeTransientPrivacyState:NO];
                    secStatus = ctxSt.secureStatus;
                    secure = YES;
                }
            }
            if (keepComposing) return;
        } else if (docOK && elapsed < 0.42) {
            return;
        }
    } else if (!docChanged && !_session.raw.length && elapsed < 0.42) {
        if (!secure && docOK && (_virtualCursor > 0 || _session.context.length > 0 || _session.predicting)) {
            BOOL keepPostCommitState = NO;
            @autoreleasepool {
                NSString *nowBefore = @"";
                NSString *nowAfter = @"";
                BOOL hasTextOrSel = NO;
                NSUUID *obsDoc = nil;
                QPProxyContextReadStatus ctxSt = QPProxyReadVerifiedSurroundingContext(proxy,
                                                                                       docID,
                                                                                       (docID != nil),
                                                                                       &nowBefore,
                                                                                       &nowAfter,
                                                                                       &hasTextOrSel,
                                                                                       &obsDoc);
                if (ctxSt.docSwitched) {
                    docChanged = YES;
                    if (obsDoc) _lastDocumentID = obsDoc;
                } else if (!ctxSt.docOK) {
                    docOK = NO;
                }
                if (ctxSt.ok) {
                    BOOL hasAny = hasTextOrSel || nowBefore.length > 0 || nowAfter.length > 0;
                    if (hasAny) {
                        NSString *ctx = _session.context;
                        if (!ctx.length) {
                            keepPostCommitState = YES;
                        } else if (nowBefore.length > 0) {
                            NSUInteger checkLen = MIN(nowBefore.length, ctx.length);
                            NSString *tail = [nowBefore substringFromIndex:nowBefore.length - checkLen];
                            keepPostCommitState = [ctx hasSuffix:tail];
                        }
                    }
                } else if (ctxSt.secureStatus != QPProxySecureConfirmedNonSecure) {
                    [self purgeTransientPrivacyState:YES];
                    secStatus = ctxSt.secureStatus;
                    secure = YES;
                }
            }
            if (keepPostCommitState) return;
        } else if (docOK) {
            return;
        }
    }

    // External cursor jump, field wipe, or field switch: require positive non-nil document identity match
    // against `ownedDoc` immediately before calling `unmarkText` so a newly focused field B or anonymous
    // nil-ID proxy (`nil -> nil`) NEVER receives `unmarkText`.
    _lastSpaceTime = 0;
    _needsUnmarkBeforeNextEdit = NO;
    if (_hasMarkedText) {
        if (!docChanged && docOK && ownedDoc != nil) {
            NSUUID *unmarkDoc = nil;
            BOOL unmarkDocOK = QPQueryProxyDocumentID(proxy, &unmarkDoc);
            if (unmarkDocOK && QPProxyDocumentConfirmedSame(ownedDoc, unmarkDoc)) {
                [self markProxyEdited];
                QPProxyPerformWrite(proxy, ^{ [proxy unmarkText]; });
            } else if (unmarkDocOK && unmarkDoc) {
                _lastDocumentID = unmarkDoc;
            }
        }
        _hasMarkedText = NO;
    }
    [self abortCompositionAndRefreshUIWithDiscard:YES secure:secure refreshTraits:YES];
}

#pragma mark - Preedit & Commit Delivery

- (NSString *)formattedInlinePreedit {
    if (!_session.raw.length) return @"";
    NSString *tail = [self formattedPreeditTail];
    NSString *prefix = _session.inlinePrefix;
    return prefix.length ? [prefix stringByAppendingString:tail] : tail;
}

- (NSString *)formattedPreeditTail {
    if (_session.t9Mode || [_session.raw hasPrefix:@";"]) return _session.preedit;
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

- (QPProxyContinuityState)verifyActiveProxyContinuity:(nullable id<UITextDocumentProxy>)proxy {
    if (!proxy) return QPProxyContinuityUnverified;
    BOOL hasActiveTargetState = (_session.raw.length > 0 || _session.commit.length > 0 ||
                                 _hasMarkedText || _needsUnmarkBeforeNextEdit);
    NSUUID *curDoc = nil;
    BOOL docOK = QPQueryProxyDocumentID(proxy, &curDoc);
    if (!hasActiveTargetState) {
        if (docOK && curDoc && _lastDocumentID && ![_lastDocumentID isEqual:curDoc]) {
            _virtualCursor = 0;
            _lastSpaceTime = 0;
            _lastDocumentID = curDoc;
            [_session purgeIdleState];
        } else if (docOK && curDoc && !_lastDocumentID) {
            _lastDocumentID = curDoc;
        }
        return QPProxyContinuityIntact;
    }
    if (!docOK || (_lastDocumentID != nil && curDoc == nil)) {
        return QPProxyContinuityUnverified;
    }
    if (curDoc != nil && (_lastDocumentID == nil || ![_lastDocumentID isEqual:curDoc])) {
        BOOL sec = ([self queryLiveProxySecureStatus:proxy] != QPProxySecureConfirmedNonSecure);
        [self resetForSilentProxySwitchTo:curDoc secure:sec discardChoices:YES];
        return QPProxyContinuitySwitched;
    }
    if (_markedAnchor.valid) {
        BOOL hasPrefix = _session.inlinePrefix.length > 0;
        QPProxySecureStatus status = [self queryLiveProxySecureStatus:proxy];
        if (status == QPProxySecureConfirmedSecure || (hasPrefix && status != QPProxySecureConfirmedNonSecure)) {
            [self resetForSilentTargetTransitionTo:curDoc docSwitched:NO secure:YES discardChoices:YES];
            return QPProxyContinuitySwitched;
        }
    }
    return QPProxyContinuityIntact;
}

- (BOOL)reconcilePendingUnmarkInProxy:(nullable id<UITextDocumentProxy>)proxy closeOrphanMark:(BOOL)closeOrphanMark {
    if (!proxy) return NO;
    BOOL needDeferredUnmark = (_needsUnmarkBeforeNextEdit || (closeOrphanMark && _hasMarkedText && !_session.raw.length));
    if (needDeferredUnmark && [self verifyActiveProxyContinuity:proxy] != QPProxyContinuityIntact) {
        return NO;
    }
    NSUUID *beforeDoc = nil;
    if (!QPQueryProxyDocumentID(proxy, &beforeDoc)) return NO;
    if (needDeferredUnmark && !QPProxyDocumentConfirmedSame(_lastDocumentID, beforeDoc)) {
        // Without positive non-nil document identity continuity, never send a deferred `unmarkText` across turns.
        _needsUnmarkBeforeNextEdit = NO;
        if (closeOrphanMark && !_session.raw.length) {
            _hasMarkedText = NO;
            _lastDeliveredRaw = nil;
            _lastDeliveredT9Filter = nil;
            [self clearMarkedAnchors];
        }
        return YES;
    }

    if (_needsUnmarkBeforeNextEdit) {
        BOOL retryFailed = NO;
        @try {
            [self markProxyEdited];
            [proxy unmarkText];
            _needsUnmarkBeforeNextEdit = NO;
        } @catch (NSException *e) {
            (void)e;
            retryFailed = YES;
        }
        NSUUID *afterDoc = nil;
        BOOL afterOK = QPQueryProxyDocumentID(proxy, &afterDoc);
        BOOL switched = afterOK && QPProxyDocumentSwitched(beforeDoc, afterDoc);
        if (switched || !afterOK || retryFailed) {
            [self applyPostRPCDocState:afterDoc docOK:afterOK switched:switched markMutated:YES];
            [self abortCompositionAndRefreshUIWithDiscard:NO secure:NO refreshTraits:NO];
            return NO;
        }
    }

    if (closeOrphanMark && _hasMarkedText && !_session.raw.length) {
        BOOL orphanUnmarkFailed = NO;
        @try {
            [self markProxyEdited];
            [proxy unmarkText];
            _hasMarkedText = NO;
        } @catch (NSException *e) {
            (void)e;
            _hasMarkedText = NO;
            _needsUnmarkBeforeNextEdit = YES;
            orphanUnmarkFailed = YES;
        }
        _lastDeliveredRaw = nil;
        _lastDeliveredT9Filter = nil;
        [self clearMarkedAnchors];
        NSUUID *afterDoc = nil;
        BOOL afterOK = QPQueryProxyDocumentID(proxy, &afterDoc);
        BOOL switched = afterOK && QPProxyDocumentSwitched(beforeDoc, afterDoc);
        if (switched || !afterOK || orphanUnmarkFailed) {
            if (switched) {
                [self applyPostRPCDocState:afterDoc docOK:afterOK switched:YES markMutated:NO];
            } else if (!afterOK && !orphanUnmarkFailed) {
                _hasMarkedText = NO;
            }
            [self abortCompositionAndRefreshUIWithDiscard:NO secure:NO refreshTraits:NO];
            return NO;
        }
    }
    return YES;
}

// Confirm or clear an active IME composition via setMarkedText + unmarkText (W3C/WebKit compositionend),
// re-verifying documentIdentifier between the two RPCs so unmarkText is NEVER sent to a newly focused field B.
- (BOOL)setAndUnmarkText:(NSString *)text
                 inProxy:(id<UITextDocumentProxy>)proxy
             expectedDoc:(nullable NSUUID *)beforeDoc
       outSwitchedOrLost:(nullable BOOL *)outSwitchedOrLost {
    if (outSwitchedOrLost) *outSwitchedOrLost = NO;
    @try {
        [proxy setMarkedText:text selectedRange:NSMakeRange(text.length, 0)];
    } @catch (NSException *e) {
        (void)e;
        [self clearMarkedAnchors];
        NSUUID *errDoc = nil;
        BOOL errOK = QPQueryProxyDocumentID(proxy, &errDoc);
        if (errOK && QPProxyDocumentSwitched(beforeDoc, errDoc)) {
            [self applyPostRPCDocState:errDoc docOK:YES switched:YES markMutated:YES];
            _lastDeliveredRaw = nil;
            _lastDeliveredT9Filter = nil;
            if (outSwitchedOrLost) *outSwitchedOrLost = YES;
        } else if (!text.length) {
            _hasMarkedText = NO;
            _needsUnmarkBeforeNextEdit = YES;
        }
        return NO;
    }
    _lastDeliveredRaw = nil;
    _lastDeliveredT9Filter = nil;
    [self clearMarkedAnchors];

    NSUUID *midDoc = nil;
    BOOL midOK = QPQueryProxyDocumentID(proxy, &midDoc);
    BOOL midSwitched = midOK && QPProxyDocumentSwitched(beforeDoc, midDoc);
    if (!midOK || midSwitched) {
        [self applyPostRPCDocState:midDoc docOK:midOK switched:midSwitched markMutated:YES];
        if (outSwitchedOrLost) *outSwitchedOrLost = YES;
        return NO;
    }

    @try {
        [proxy unmarkText];
        _hasMarkedText = NO;
    } @catch (NSException *e) {
        (void)e;
        _hasMarkedText = NO;
        NSUUID *errDoc = nil;
        BOOL errOK = QPQueryProxyDocumentID(proxy, &errDoc);
        if (errOK && QPProxyDocumentSwitched(beforeDoc, errDoc)) {
            [self applyPostRPCDocState:errDoc docOK:YES switched:YES markMutated:YES];
            if (outSwitchedOrLost) *outSwitchedOrLost = YES;
        } else {
            _needsUnmarkBeforeNextEdit = YES;
        }
        return NO;
    }
    return YES;
}

- (BOOL)commitTextToProxy:(NSString *)text {
    if (!text.length) return NO;
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (!proxy) return NO;
    NSUUID *beforeDoc = nil;
    if (!QPQueryProxyDocumentID(proxy, &beforeDoc)) return NO;
    [self markProxyEdited];
    if (![self reconcilePendingUnmarkInProxy:proxy closeOrphanMark:NO]) return NO;

    if (_hasMarkedText) {
        if (![self setAndUnmarkText:text inProxy:proxy expectedDoc:beforeDoc outSwitchedOrLost:NULL]) {
            return NO;
        }
    } else {
        @try {
            [proxy insertText:text];
        } @catch (NSException *e) {
            (void)e;
            return NO;
        }
    }

    NSUUID *afterDoc = nil;
    BOOL afterOK = QPQueryProxyDocumentID(proxy, &afterDoc);
    if (QPProxyDocumentChangedOrLost(beforeDoc, afterOK, afterDoc)) {
        _hasMarkedText = NO;
        if (afterOK) {
            _needsUnmarkBeforeNextEdit = NO;
            _lastDocumentID = afterDoc;
        }
        _lastDeliveredRaw = nil;
        _lastDeliveredT9Filter = nil;
        return NO;
    }
    return YES;
}

- (BOOL)deliverSessionToProxy {
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (!proxy) return NO;
    if ([self verifyActiveProxyContinuity:proxy] != QPProxyContinuityIntact) return NO;
    NSUUID *initialDoc = nil;
    if (!QPQueryProxyDocumentID(proxy, &initialDoc)) return NO;
    if (!_hasMarkedText && initialDoc) _lastDocumentID = initialDoc;
    // UIKit may process unmarkText after a subsequent setMarkedText. Keep a partial
    // selection and its remaining pinyin in one mark until the final commit.
    NSString *prefix = _session.inlinePrefix ?: @"";
    NSString *segment = _session.commit ?: @"";
    NSString *tail = _session.raw.length ? [self formattedPreeditTail] : @"";
    NSString *selected = prefix.length ? [prefix stringByAppendingString:segment] : segment;
    NSString *pending = tail.length && selected.length ? [selected stringByAppendingString:tail] : tail;
    NSString *commit = pending.length ? nil : selected;
    BOOL partial = pending.length && segment.length;
    BOOL secure = [self isSecureProxy];
    if ((prefix.length || partial) && secure) {
        [self resetForSilentTargetTransitionTo:initialDoc docSwitched:NO secure:YES discardChoices:YES];
        return NO;
    }

    [self markProxyEdited];
    if (![self reconcilePendingUnmarkInProxy:proxy closeOrphanMark:NO]) return NO;
    if (commit.length) {
        BOOL committed = [self commitTextToProxy:commit];
        NSUUID *afterCommitDoc = nil;
        BOOL afterCommitOK = QPQueryProxyDocumentID(proxy, &afterCommitDoc);
        BOOL afterCommitSec = ([self queryLiveProxySecureStatus:proxy] != QPProxySecureConfirmedNonSecure);
        BOOL switchedDuringCommit = afterCommitOK && QPProxyDocumentSwitched(initialDoc, afterCommitDoc);
        if (!committed || !afterCommitOK || switchedDuringCommit) {
            [self applyPostRPCDocState:afterCommitDoc docOK:afterCommitOK switched:switchedDuringCommit markMutated:NO];
            [self abortCompositionAndRefreshUIWithDiscard:YES
                                                   secure:afterCommitSec
                                            refreshTraits:switchedDuringCommit];
            return NO;
        }
        secure = secure || afterCommitSec;
        _lastDeliveredRaw = nil;
        _lastDeliveredT9Filter = nil;
        NSUInteger startLoc = _virtualCursor + prefix.length;
        _session.inlinePrefix = nil;
        _virtualCursor += commit.length;
        if (!secure && gSharedRanker.enabled) {
            [_session recordOutput:commit endingAt:_virtualCursor client:nil];
        } else {
            [_session resetContext];
        }
        if (!secure && _session.learning && !_session.learning.paused) {
            if ([_session hasPendingLearningForCommit:NO]) {
                Session *session = _session;
                BOOL saved = [session.learning performBatch:^{
                    [session flushPendingChoices];
                    if (segment.length) [session confirmedAt:startLoc];
                }];
                if (!saved) {
                    [session discardPendingChoices];
                    [session breakPhrase];
                }
            } else if (segment.length) {
                [_session confirmedAt:startLoc];
            }
        } else {
            [_session discardPendingChoices];
            [_session breakPhrase];
        }
        [_session scheduleIdleCleanupIfNeeded];
    }

    NSUUID *nowDoc = nil;
    BOOL nowDocOK = QPQueryProxyDocumentID(proxy, &nowDoc);
    BOOL nowSwitched = nowDocOK && QPProxyDocumentSwitched(initialDoc, nowDoc);
    if (!nowDocOK || nowSwitched) {
        BOOL nowSec = [self isSecureProxy];
        [self applyPostRPCDocState:nowDoc docOK:nowDocOK switched:nowSwitched markMutated:NO];
        [self abortCompositionAndRefreshUIWithDiscard:YES secure:nowSec refreshTraits:nowSwitched];
        return NO;
    }

    if (pending.length) {
        QPMarkedAnchorState savedAnchor __attribute__((cleanup(QPClearMarkedAnchor))) = _markedAnchor;
        BOOL savedReported = _proxyReportedMarkedPresence;
        if (!secure) {
            if (!_hasMarkedText) {
                NSString *nowBefore = @"";
                NSString *nowAfter = @"";
                NSUUID *postReadDoc = nil;
                QPProxyContextReadStatus ctxSt;
                @autoreleasepool {
                    ctxSt = QPProxyReadVerifiedSurroundingContext(proxy,
                                                                  initialDoc,
                                                                  YES,
                                                                  &nowBefore,
                                                                  &nowAfter,
                                                                  NULL,
                                                                  &postReadDoc);
                }
                if (ctxSt.docSwitched) {
                    BOOL postReadSec = (ctxSt.secureStatus != QPProxySecureConfirmedNonSecure);
                    if (postReadSec) [self purgeTransientPrivacyState:YES];
                    [self applyPostRPCDocState:postReadDoc docOK:YES switched:YES markMutated:NO];
                    [self abortCompositionAndRefreshUIWithDiscard:YES
                                                           secure:postReadSec
                                                    refreshTraits:YES];
                    return NO;
                }
                if (ctxSt.docOK && ctxSt.secureStatus != QPProxySecureConfirmedNonSecure) {
                    [self purgeTransientPrivacyState:NO];
                    secure = YES;
                    [self clearMarkedAnchors];
                } else if (!ctxSt.ok || !ctxSt.docOK) {
                    [self clearMarkedAnchors];
                    [_session clear];
                    _keyGrid.composing = NO;
                    [self collapseExpandedCandidates];
                    [self refreshCandidateUI];
                    return NO;
                } else {
                    QPCaptureMarkedAnchorOrigin(&_markedAnchor, nowBefore, nowAfter);
                    _proxyReportedMarkedPresence = NO;
                    QPUpdateMarkedAnchorPending(&_markedAnchor, pending);
                }
            } else {
                QPUpdateMarkedAnchorPending(&_markedAnchor, pending);
            }
        } else {
            [self clearMarkedAnchors];
        }

        [self markProxyEdited];
        @try {
            [proxy setMarkedText:pending selectedRange:NSMakeRange(pending.length, 0)];
            NSUUID *postSetDoc = nil;
            BOOL postSetOK = QPQueryProxyDocumentID(proxy, &postSetDoc);
            BOOL postSetSec = ([self queryLiveProxySecureStatus:proxy] != QPProxySecureConfirmedNonSecure);
            BOOL postSetSwitched = postSetOK && QPProxyDocumentSwitched(initialDoc, postSetDoc);
            if (!postSetOK || postSetSwitched) {
                [self applyPostRPCDocState:postSetDoc docOK:postSetOK switched:postSetSwitched markMutated:YES];
                _lastSpaceTime = 0;
                [self abortCompositionAndRefreshUIWithDiscard:YES secure:postSetSec refreshTraits:postSetSwitched];
                return NO;
            }
            if (postSetSec) {
                [self clearMarkedAnchors];
            }
            _hasMarkedText = YES;
            if (initialDoc) _lastDocumentID = initialDoc;
            _lastDeliveredRaw = [_session.raw copy];
            _lastDeliveredT9Filter = [_session.t9FilterSyllable copy];
            if (!postSetSec) {
                BOOL hasAny = NO;
                NSUUID *obsDoc = nil;
                QPProxyContextReadStatus presSt = QPProxyReadVerifiedHasTextOrSelection(proxy,
                                                                                        initialDoc,
                                                                                        YES,
                                                                                        &hasAny,
                                                                                        &obsDoc);
                if (presSt.docSwitched) {
                    BOOL obsSec = (presSt.secureStatus != QPProxySecureConfirmedNonSecure);
                    [self applyPostRPCDocState:obsDoc docOK:YES switched:YES markMutated:YES];
                    _lastSpaceTime = 0;
                    [self abortCompositionAndRefreshUIWithDiscard:YES secure:obsSec refreshTraits:YES];
                    return NO;
                }
                if (presSt.secureStatus != QPProxySecureConfirmedNonSecure) {
                    [self purgeTransientPrivacyState:NO];
                    [self clearMarkedAnchors];
                } else if (presSt.ok && hasAny) {
                    _proxyReportedMarkedPresence = YES;
                }
            }
            if (partial) {
                if (postSetSec || !_markedAnchor.valid) {
                    [self resetForSilentTargetTransitionTo:postSetDoc docSwitched:NO secure:YES discardChoices:YES];
                    return NO;
                }
                [_session stageInlineCommitAt:_virtualCursor + prefix.length];
            }
        } @catch (NSException *e) {
            (void)e;
            NSUUID *errDoc = nil;
            BOOL errOK = QPQueryProxyDocumentID(proxy, &errDoc);
            if (errOK && QPProxyDocumentSwitched(initialDoc, errDoc)) {
                BOOL errSec = [self isSecureProxy];
                [self applyPostRPCDocState:errDoc docOK:YES switched:YES markMutated:YES];
                [self abortCompositionAndRefreshUIWithDiscard:YES secure:errSec refreshTraits:YES];
                return NO;
            }
            if (partial) {
                [self abortCompositionAndRefreshUIWithDiscard:YES secure:[self isSecureProxy] refreshTraits:NO];
                return NO;
            }
            if (_hasMarkedText) {
                _markedAnchor = savedAnchor;
                _proxyReportedMarkedPresence = savedReported;
            } else {
                [self clearMarkedAnchors];
            }
            BOOL canRestoreDelivered = (_hasMarkedText && _lastDeliveredRaw.length);
            NSString *delivered = canRestoreDelivered ? _lastDeliveredRaw : @"";
            NSString *deliveredFilter = canRestoreDelivered ? _lastDeliveredT9Filter : nil;
            [_session restoreRaw:delivered t9Filter:deliveredFilter];
            _keyGrid.composing = (_session.raw.length > 0);
            if (!_session.raw.length) [self collapseExpandedCandidates];
            [self refreshCandidateUI];
            return NO;
        }
    } else if (_hasMarkedText) {
        BOOL switchedOrLost = NO;
        if (![self setAndUnmarkText:@"" inProxy:proxy expectedDoc:initialDoc outSwitchedOrLost:&switchedOrLost] &&
            switchedOrLost) {
            _lastSpaceTime = 0;
            [self abortCompositionAndRefreshUIWithDiscard:YES secure:[self isSecureProxy] refreshTraits:YES];
            return NO;
        }
    } else {
        _lastDeliveredRaw = nil;
        _lastDeliveredT9Filter = nil;
    }

    _keyGrid.composing = (_session.raw.length > 0);
    if (!_session.raw.length) {
        if (_hardwarePinyinOverride) {
            _hardwarePinyinOverride = NO;
            [self applyLayoutModePreference];
        }
        [self collapseExpandedCandidates];
    }
    [self refreshCandidateUI];
    return YES;
}

- (NSString *)fallbackLiteralForSession {
    if (!_session.raw.length) return @"";
    NSString *literal = (_session.t9Mode && ![_session.raw hasPrefix:@";"])
                      ? [_session.preedit stringByReplacingOccurrencesOfString:@" " withString:@""]
                      : ([_session.raw hasPrefix:@";xm"] ? [_session.raw substringFromIndex:3] : _session.raw);
    if (!literal.length) literal = _session.preedit;
    return literal ?: @"";
}

- (BOOL)commitRawPreedit {
    if (!_session.raw.length) return YES;
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (!proxy) return NO;
    if ([self verifyActiveProxyContinuity:proxy] != QPProxyContinuityIntact) return NO;
    if ([_session key:kVK_Return characters:@"\r" flags:0]) {
        return [self deliverSessionToProxy];
    }
    NSString *raw = [self fallbackLiteralForSession];
    [_session clear];
    NSUUID *beforeDoc = nil;
    if (!QPQueryProxyDocumentID(proxy, &beforeDoc)) {
        [_session purgeIdleState];
        _keyGrid.composing = NO;
        [self collapseExpandedCandidates];
        [self refreshCandidateUI];
        return NO;
    }
    [self markProxyEdited];
    BOOL ok = YES;
    if (raw.length) {
        ok = [self commitTextToProxy:raw];
        if (ok) [_session scheduleIdleCleanupIfNeeded];
        else [_session purgeIdleState];
    } else if (_hasMarkedText) {
        BOOL switchedOrLost = NO;
        ok = [self setAndUnmarkText:@"" inProxy:proxy expectedDoc:beforeDoc outSwitchedOrLost:&switchedOrLost];
        if (switchedOrLost) _lastSpaceTime = 0;
        [_session purgeIdleState];
    }
    _lastDeliveredRaw = nil;
    _lastDeliveredT9Filter = nil;
    NSUUID *afterDoc = nil;
    BOOL afterOK = QPQueryProxyDocumentID(proxy, &afterDoc);
    if (QPProxyDocumentChangedOrLost(beforeDoc, afterOK, afterDoc)) {
        _hasMarkedText = NO;
        if (afterOK) {
            _needsUnmarkBeforeNextEdit = NO;
            _lastDocumentID = afterDoc;
        }
        _lastSpaceTime = 0;
        ok = NO;
    }
    _keyGrid.composing = NO;
    if (_hardwarePinyinOverride) {
        _hardwarePinyinOverride = NO;
        [self applyLayoutModePreference];
    }
    [self collapseExpandedCandidates];
    [self refreshCandidateUI];
    return ok;
}

#pragma mark - Candidate Bar & Expanded Grid Updates

- (NSArray<Candidate *> *)effectiveCandidates {
    if (_englishMode) return @[];
    NSArray<Candidate *> *items = _session.items ?: @[];
    if (items.count || !_session.raw.length) return items;
    NSString *literalText = [self fallbackLiteralForSession];
    if (!literalText.length) return @[];
    Candidate *literal = [Candidate new];
    literal.text = literalText;
    literal.consumed = _session.raw.length;
    return @[literal];
}

- (void)reloadExpandedCandidatesWithItems:(NSArray<Candidate *> *)items {
    if (_session.t9Mode && _session.t9Syllables.count > 0) {
        [_expandedView reloadWithCandidates:items
                                  syllables:_session.t9Syllables
                           selectedSyllable:_session.t9FilterSyllable];
    } else {
        [_expandedView reloadWithCandidates:items syllables:nil selectedSyllable:nil];
    }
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

    NSArray<Candidate *> *items = [self effectiveCandidates];
    if (items.count > 0) {
        [self dismissActionToast];
    }
    if (items.count && _themePickerView && !_themePickerView.hidden) {
        [self collapseThemePicker];
    }
    [_candidateBar updateWithCandidates:items predicting:_session.predicting preedit:_session.preedit];
    if (!_expandedView.hidden) {
        if (items.count <= 1 || _session.predicting) {
            [self collapseExpandedCandidates];
        } else {
            [self reloadExpandedCandidatesWithItems:items];
        }
    }
}

- (void)collapseExpandedCandidates {
    if (_expandedView.hidden) return;
    _expandedView.hidden = YES;
    _keyGrid.hidden = NO;
    _candidateBar.expanded = NO;
}

#pragma mark - QPKeyGridDelegate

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

- (BOOL)commitTopCandidateOrRaw {
    while (_session.raw.length && _session.items.count && !_session.predicting) {
        NSUInteger prevLen = _session.raw.length;
        if (![_session choose:0]) break;
        if (![self deliverSessionToProxy]) return NO;
        if (_session.raw.length >= prevLen) break;
    }
    if (_session.raw.length) {
        return [self commitRawPreedit];
    }
    return YES;
}

- (void)verifyContextContinuity {
    if (_session.raw.length || !_session.context.length) return;
    if ([self isSecureProxy]) {
        _virtualCursor = 0;
        [_session purgeIdleState];
        return;
    }
    NSString *before = @"";
    if (!QPProxyReadBeforeContext(self.textDocumentProxy, &before) || !before.length || [self isSecureProxy]) {
        _virtualCursor = 0;
        [_session purgeIdleState];
        return;
    }
    NSString *ctx = _session.context;
    NSUInteger checkLen = MIN(before.length, ctx.length);
    NSString *tail = [before substringFromIndex:before.length - checkLen];
    if (![ctx hasSuffix:tail]) {
        _virtualCursor = 0;
        [_session purgeIdleState];
    }
}

- (void)insertDirectPunctuationOrSymbol:(NSString *)text {
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (!proxy) return;
    if ([self verifyActiveProxyContinuity:proxy] == QPProxyContinuityUnverified) return;
    NSUUID *beforeDoc = nil;
    if (!QPQueryProxyDocumentID(proxy, &beforeDoc)) return;
    if (_session.raw.length) {
        BOOL isDigit = (text.length == 1 && [text characterAtIndex:0] >= '0' && [text characterAtIndex:0] <= '9');
        if (!isDigit && [_session key:0 characters:text flags:0]) {
            [self deliverSessionToProxy];
            return;
        }
        if (![self commitTopCandidateOrRaw]) return;
        NSUUID *afterDoc = nil;
        BOOL afterOK = QPQueryProxyDocumentID(proxy, &afterDoc);
        if (QPProxyDocumentChangedOrLost(beforeDoc, afterOK, afterDoc)) return;
    }
    if (![self reconcilePendingUnmarkInProxy:proxy closeOrphanMark:YES]) return;
    if ([text isEqualToString:@"“”"]) {
        BOOL switched = NO;
        [self performTwoStepWriteInProxy:proxy
                             expectedDoc:beforeDoc
                        requireNonSecure:NO
                               firstStep:^{ [proxy insertText:@"“”"]; }
                              secondStep:^{ [proxy adjustTextPositionByCharacterOffset:-1]; }
                             outSwitched:&switched];
        if (!switched) {
            _virtualCursor = 0;
            [_session purgeIdleState];
            [self refreshCandidateUI];
        }
        return;
    }
    BOOL preSec = [self isSecureProxy];
    [self markProxyEdited];
    if (!QPProxyPerformWrite(proxy, ^{ [proxy insertText:text]; })) return;
    NSUUID *postInsertDoc = nil;
    BOOL postInsertDocOK = QPQueryProxyDocumentID(proxy, &postInsertDoc);
    BOOL postSec = [self isSecureProxy];
    if (postInsertDocOK && QPProxyDocumentSwitched(beforeDoc, postInsertDoc)) {
        [self resetForSilentProxySwitchTo:postInsertDoc secure:postSec discardChoices:YES];
        return;
    }
    if (!preSec && !postSec && postInsertDocOK && text.length == 1 && [@"，。？！：；、" containsString:text]) {
        _virtualCursor += text.length;
        [_session recordOutput:text endingAt:_virtualCursor client:nil];
        [_session scheduleIdleCleanupIfNeeded];
    } else {
        _virtualCursor = 0;
        [_session purgeIdleState];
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
        if ([self verifyActiveProxyContinuity:self.textDocumentProxy] != QPProxyContinuityIntact) return;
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
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (!proxy) return;
    BOOL wasComposing = (_session.raw.length > 0 || _hasMarkedText || _needsUnmarkBeforeNextEdit);
    QPProxyContinuityState cont = [self verifyActiveProxyContinuity:proxy];
    if (cont != QPProxyContinuityIntact && wasComposing) return;
    NSUUID *beforeDoc = nil;
    if (!QPQueryProxyDocumentID(proxy, &beforeDoc)) return;
    if (_session.raw.length) {
        if (![self commitRawPreedit]) return;
        NSUUID *afterDoc = nil;
        BOOL afterOK = QPQueryProxyDocumentID(proxy, &afterDoc);
        if (QPProxyDocumentChangedOrLost(beforeDoc, afterOK, afterDoc)) return;
    }
    if (![self reconcilePendingUnmarkInProxy:proxy closeOrphanMark:YES]) return;
    if (_session.predicting) {
        [_session dismissPrediction];
        [self refreshCandidateUI];
    }
    [_session purgeIdleState];
    [self markProxyEdited];
    // In IM boxes where Return == Send, '\r' inserts a multi-line break in UITextView without triggering Send.
    NSString *nl = (proxy.returnKeyType == UIReturnKeySend) ? @"\r" : @"\n";
    @try {
        [proxy insertText:nl];
    } @catch (NSException *e) {
        (void)e;
        return;
    }
    [self showToast:@"已换行"];
}

- (void)keyGrid:(QPKeyGridView *)grid didTapText:(NSString *)text {
    (void)grid;
    [self dismissActionToast];
    if (!_inHardwareKeyDispatch && _hardwarePinyinOverride && !_session.raw.length) {
        _hardwarePinyinOverride = NO;
        [self applyLayoutModePreference];
    }
    _lastSpaceTime = 0;
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if ([self verifyActiveProxyContinuity:proxy] == QPProxyContinuityUnverified) return;
    (void)[self queryLiveProxySecureStatus:proxy];
    [self verifyContextContinuity];
    if (_englishMode || _keyGrid.page != QPKeyPageLetters) {
        [self insertDirectPunctuationOrSymbol:text];
        return;
    }
    BOOL isTouchAsciiDigit = !_inHardwareKeyDispatch && !_session.t9Mode &&
                             text.length == 1 &&
                             [text characterAtIndex:0] >= '0' && [text characterAtIndex:0] <= '9';
    if (isTouchAsciiDigit) {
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
    if (_session.raw.length) {
        id<UITextDocumentProxy> proxy = self.textDocumentProxy;
        if ([self verifyActiveProxyContinuity:proxy] != QPProxyContinuityIntact) return;
        (void)[self queryLiveProxySecureStatus:proxy];
        if ([_session key:0 characters:@"'" flags:0]) {
            [self deliverSessionToProxy];
        }
    }
}

- (void)keyGridDidTapBackspace:(QPKeyGridView *)grid accelerated:(BOOL)accelerated {
    (void)grid;
    _lastSpaceTime = 0;
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (_session.raw.length || _hasMarkedText || _needsUnmarkBeforeNextEdit) {
        if ([self verifyActiveProxyContinuity:proxy] != QPProxyContinuityIntact) return;
    }
    (void)[self queryLiveProxySecureStatus:proxy];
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
    [_session purgeIdleState];
    NSUUID *beforeDoc = nil;
    if (!QPQueryProxyDocumentID(proxy, &beforeDoc)) return;
    if (![self reconcilePendingUnmarkInProxy:proxy closeOrphanMark:YES]) return;
    if (accelerated) {
        [self performTwoStepWriteInProxy:proxy
                             expectedDoc:beforeDoc
                        requireNonSecure:NO
                               firstStep:^{ [proxy deleteBackward]; }
                              secondStep:^{ [proxy deleteBackward]; }
                             outSwitched:NULL];
    } else {
        [self markProxyEdited];
        QPProxyPerformWrite(proxy, ^{ [proxy deleteBackward]; });
    }
}

- (void)keyGridDidTapSpace:(QPKeyGridView *)grid {
    (void)grid;
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (!proxy) return;
    BOOL wasComposing = (_session.raw.length > 0 || _hasMarkedText || _needsUnmarkBeforeNextEdit);
    QPProxyContinuityState cont = [self verifyActiveProxyContinuity:proxy];
    if (cont != QPProxyContinuityIntact && wasComposing) return;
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

    NSUUID *beforeDoc = nil;
    if (!QPQueryProxyDocumentID(proxy, &beforeDoc)) return;
    if (![self reconcilePendingUnmarkInProxy:proxy closeOrphanMark:YES]) return;
    BOOL secure = [self isSecureProxy];
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (!secure && QPSharedConfig.doubleSpacePeriodEnabled && (now - _lastSpaceTime) < 0.32) {
        NSString *before = @"";
        BOOL readOK = QPProxyReadBeforeContext(proxy, &before);
        NSUUID *afterReadDoc = nil;
        BOOL afterReadDocOK = QPQueryProxyDocumentID(proxy, &afterReadDoc);
        BOOL afterReadSec = ([self queryLiveProxySecureStatus:proxy] != QPProxySecureConfirmedNonSecure);
        BOOL readSwitched = afterReadDocOK && QPProxyDocumentSwitched(beforeDoc, afterReadDoc);
        if (readSwitched) {
            _lastSpaceTime = 0;
            [self resetForSilentProxySwitchTo:afterReadDoc secure:afterReadSec discardChoices:YES];
            return;
        }
        if (!readOK || !afterReadDocOK) {
            _lastSpaceTime = 0;
            [_session purgeIdleState];
            return;
        }
        if (afterReadSec) {
            secure = YES;
        } else if (before.length >= 2 && [before hasSuffix:@" "]) {
            unichar prev = [before characterAtIndex:before.length - 2];
            if (prev != ' ' && prev != '\n') {
                // Reset _lastSpaceTime before mutating so a failed or interrupted replacement never double-deletes on retry.
                _lastSpaceTime = 0;
                NSString *periodText = _englishMode ? @". " : @"。";
                BOOL switched = NO;
                [self performTwoStepWriteInProxy:proxy
                                     expectedDoc:beforeDoc
                                requireNonSecure:YES
                                       firstStep:^{ [proxy deleteBackward]; }
                                      secondStep:^{ [proxy insertText:periodText]; }
                                     outSwitched:&switched];
                if (!switched) {
                    [_session purgeIdleState];
                }
                return;
            }
        }
    }
    _lastSpaceTime = secure ? 0 : now;
    [self markProxyEdited];
    if (!QPProxyPerformWrite(proxy, ^{ [proxy insertText:@" "]; })) {
        _lastSpaceTime = 0;
    }
    [_session purgeIdleState];
}

- (void)keyGridDidTapReturn:(QPKeyGridView *)grid {
    (void)grid;
    _lastSpaceTime = 0;
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (!proxy) return;
    BOOL wasComposing = (_session.raw.length > 0 || _hasMarkedText || _needsUnmarkBeforeNextEdit);
    QPProxyContinuityState cont = [self verifyActiveProxyContinuity:proxy];
    if (cont != QPProxyContinuityIntact && wasComposing) return;
    if (_session.raw.length) {
        [self commitRawPreedit];
        return;
    }
    if (_session.predicting) {
        [_session dismissPrediction];
        [self refreshCandidateUI];
    }
    [_session purgeIdleState];
    if (![self reconcilePendingUnmarkInProxy:proxy closeOrphanMark:YES]) return;
    [self markProxyEdited];
    QPProxyPerformWrite(proxy, ^{ [proxy insertText:@"\n"]; });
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
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (![self reconcilePendingUnmarkInProxy:proxy closeOrphanMark:YES]) return;
    [self markProxyEdited];
    if (!QPProxyPerformWrite(proxy, ^{ [proxy adjustTextPositionByCharacterOffset:offset]; })) return;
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
    // On Face ID / Dynamic Island devices (needsInputModeSwitchKey == NO), strictly deduplicate
    // UITouchPhaseEnded callbacks so advanceToNextInputMode never double-fires.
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

#pragma mark - Candidate Selection, Theme Switcher & Overlays

- (NSInteger)resolvedSessionIndexForCandidate:(nullable Candidate *)expected fallbackIndex:(NSUInteger)index {
    NSArray<Candidate *> *items = _session.items;
    if (!items.count) return NSNotFound;
    if (!expected) return (index < items.count) ? (NSInteger)index : NSNotFound;
    if (index < items.count) {
        Candidate *cur = items[index];
        if ([cur.text isEqualToString:expected.text] && cur.consumed == expected.consumed) {
            return (NSInteger)index;
        }
    }
    for (NSUInteger i = 0; i < items.count; ++i) {
        Candidate *cur = items[i];
        if ([cur.text isEqualToString:expected.text] && cur.consumed == expected.consumed) {
            return (NSInteger)i;
        }
    }
    return NSNotFound;
}

- (void)candidateBar:(QPCandidateBarView *)bar
  didSelectCandidate:(nullable Candidate *)candidate
             atIndex:(NSUInteger)index {
    (void)bar;
    [self selectCandidate:candidate atIndex:index];
}

- (void)expandedView:(QPExpandedCandidatesView *)view
  didSelectCandidate:(nullable Candidate *)candidate
             atIndex:(NSUInteger)index {
    (void)view;
    [self selectCandidate:candidate atIndex:index];
}

- (void)expandedView:(QPExpandedCandidatesView *)view
   didSelectSyllable:(nullable NSString *)syllable {
    (void)view;
    [UIDevice.currentDevice playInputClick];
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if ([self verifyActiveProxyContinuity:proxy] != QPProxyContinuityIntact) return;
    (void)[self queryLiveProxySecureStatus:proxy];
    if ([_session selectT9Syllable:syllable]) {
        [self deliverSessionToProxy];
    }
}

- (void)selectCandidate:(nullable Candidate *)expected atIndex:(NSUInteger)index {
    [UIDevice.currentDevice playInputClick];
    if ([self verifyActiveProxyContinuity:self.textDocumentProxy] != QPProxyContinuityIntact) return;
    if (_session.items.count) {
        NSInteger resolved = [self resolvedSessionIndexForCandidate:expected fallbackIndex:index];
        if (resolved == NSNotFound) return;
        if ([_session choose:resolved]) {
            [self deliverSessionToProxy];
        }
        return;
    }
    if (_session.raw.length && index == 0) {
        NSString *literal = [self fallbackLiteralForSession];
        if (!expected || [expected.text isEqualToString:literal]) {
            [self commitRawPreedit];
        }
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
    [self collapseThemePicker];
    if (_expandedView.hidden) {
        NSArray<Candidate *> *items = [self effectiveCandidates];
        if (items.count <= 1 || _session.predicting) return;
        [self reloadExpandedCandidatesWithItems:items];
        _expandedView.hidden = NO;
        _keyGrid.hidden = YES;
        _candidateBar.expanded = YES;
    } else {
        [self collapseExpandedCandidates];
    }
}

- (void)candidateBarDidToggleLayoutMode:(QPCandidateBarView *)bar {
    (void)bar;
    [self keyGridPlayFeedback:_keyGrid isModifier:YES];
    [self dismissCandidateActionMenu];
    QPKeyboardLayoutMode nextMode = (QPSharedConfig.keyboardLayoutMode == QPKeyboardLayout9Key)
                                  ? QPKeyboardLayout26Key
                                  : QPKeyboardLayout9Key;
    if (nextMode == QPKeyboardLayout9Key && _englishMode && !_proxyForcedEnglish) {
        _englishMode = NO;
        _keyGrid.englishMode = NO;
        _candidateBar.englishMode = NO;
    }
    QPSharedConfig.keyboardLayoutMode = nextMode;
    _keyGrid.page = QPKeyPageLetters;
    [self applyLayoutModePreference];
    [self reloadThemePickerIfVisible:_keyGrid.theme];
    [self refreshCandidateUI];
    [self showToast:(nextMode == QPKeyboardLayout9Key) ? @"已切换「九宫格」" : @"已切换「26 键」"];
}

- (void)candidateBarDidToggleThemePicker:(QPCandidateBarView *)bar {
    (void)bar;
    [UIDevice.currentDevice playInputClick];
    [self dismissCandidateActionMenu];
    if (_themePickerView && !_themePickerView.hidden) {
        [self collapseThemePicker];
        return;
    }
    [self collapseExpandedCandidates];
    QPThemePickerView *picker = [[QPThemePickerView alloc] initWithFrame:_keyGrid.frame];
    __weak KeyboardViewController *weakSelf = self;
    picker.onSelectTheme = ^(NSString *tid) {
        KeyboardViewController *vc = weakSelf;
        if (!vc) return;
        [vc keyGridPlayFeedback:vc->_keyGrid isModifier:YES];
        [vc collapseThemePicker];
        QPSharedConfig.themeIdentifier = tid;
        [vc updateThemeAndProxyTraits];
        [vc refreshCandidateUI];
        [vc showToast:[NSString stringWithFormat:@"已切换「%@」", [QPKeyboardTheme displayNameForIdentifier:tid]]];
    };
    picker.onClose = ^{
        [weakSelf collapseThemePicker];
    };
    picker.verticalFold = _keyGrid.verticalFold;
    [_contentView addSubview:picker];
    _themePickerView = picker;

    _keyGrid.hidden = YES;
    _candidateBar.themePickerOpen = YES;
    [self reloadThemePickerIfVisible:_keyGrid.theme];
}

- (void)collapseThemePicker {
    if (!_themePickerView) return;
    [_themePickerView removeFromSuperview];
    _themePickerView = nil;
    _candidateBar.themePickerOpen = NO;
    if (_expandedView.hidden) {
        _keyGrid.hidden = NO;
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

- (void)candidateBar:(QPCandidateBarView *)bar
didLongPressCandidate:(nullable Candidate *)candidate
             atIndex:(NSUInteger)index
          sourceView:(UIView *)view {
    (void)bar;
    NSInteger resolved = [self resolvedSessionIndexForCandidate:candidate fallbackIndex:index];
    if (resolved == NSNotFound || ![_session canManage:resolved]) return;
    [self dismissCandidateActionMenu];
    _managedCandidateIndex = (NSUInteger)resolved;

    if (QPSharedConfig.hapticsEnabled) {
        if (!_hapticLight) _hapticLight = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [_hapticLight impactOccurred];
    }

    BOOL dark = [self isSystemOrProxyDark];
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

- (void)applyManagedCandidateAction:(WordPreference)action toastPrefix:(NSString *)prefix {
    NSUInteger idx = _managedCandidateIndex;
    [self dismissCandidateActionMenu];
    if (idx >= _session.items.count || ![_session canManage:(NSInteger)idx]) return;
    NSString *word = _session.items[idx].text;
    if ([_session manage:(NSInteger)idx action:action]) {
        [self showToast:[NSString stringWithFormat:@"%@「%@」", prefix, word]];
        if (_hasMarkedText) [self deliverSessionToProxy];
        else [self refreshCandidateUI];
    }
}

- (void)onCandidateMenuPin {
    [self applyManagedCandidateAction:WordPin toastPrefix:@"已置顶"];
}

- (void)onCandidateMenuForget {
    [self applyManagedCandidateAction:WordForget toastPrefix:@"已移除"];
}

- (void)dismissActionToast {
    [_actionToast removeFromSuperview];
    _actionToast = nil;
}

- (void)showToast:(NSString *)message {
    [self dismissActionToast];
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
    CGFloat hostW = CGRectGetWidth(_contentView.bounds);
    if (hostW < 40.0) hostW = CGRectGetWidth(self.view.bounds);
    CGFloat toastY = MAX(54.0, CGRectGetMinY(_keyGrid.frame) + 8.0);
    lbl.frame = CGRectMake((hostW - w) * 0.5, toastY, w, 28.0);
    [_contentView addSubview:lbl];
    _actionToast = lbl;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->_actionToast == lbl) {
            [UIView animateWithDuration:0.2 animations:^{ lbl.alpha = 0; }
                             completion:^(BOOL finished) { (void)finished; [lbl removeFromSuperview]; }];
        }
    });
}

#pragma mark - External Hardware Keyboard (iPad Magic / Bluetooth Keyboard)

static NSString *QPMappedChineseHardwarePunctuation(unichar c) {
    switch (c) {
        case ',': return @"，";
        case '.': return @"。";
        case '?': return @"？";
        case '!': return @"！";
        case ':': return @"：";
        case '(': return @"（";
        case ')': return @"）";
        case '[': return @"【";
        case ']': return @"】";
        case '\\': return @"、";
        default: return nil;
    }
}

- (void)handleHardwareCompositionText:(NSString *)text {
    if (!_session.raw.length && _session.t9Mode) {
        _hardwarePinyinOverride = YES;
        [self applyLayoutModePreference];
    } else if (_session.t9Mode && _session.raw.length > 0 && ![_session.raw hasPrefix:@";"]) {
        if (![self commitTopCandidateOrRaw]) return;
        _hardwarePinyinOverride = YES;
        [self applyLayoutModePreference];
    }
    _inHardwareKeyDispatch = YES;
    [self keyGrid:_keyGrid didTapText:text];
    _inHardwareKeyDispatch = NO;
    if (!_session.raw.length && _hardwarePinyinOverride) {
        _hardwarePinyinOverride = NO;
        [self applyLayoutModePreference];
    }
}

- (BOOL)handleHardwareKeyInput:(NSString * _Nullable)characters
                 modifierFlags:(UIKeyModifierFlags)flags
                       keyCode:(UIKeyboardHIDUsage)keyCode {
    BOOL isShiftKey = (keyCode == UIKeyboardHIDUsageKeyboardLeftShift ||
                       keyCode == UIKeyboardHIDUsageKeyboardRightShift);
    if (!isShiftKey) {
        _hardwareShiftTapArmed = NO;
    }
    if (flags & (UIKeyModifierCommand | UIKeyModifierControl | UIKeyModifierAlternate)) {
        if (_session.raw.length) [self commitRawPreedit];
        return NO;
    }
    if (_englishMode) {
        return NO;
    }

    NSString *chars = characters ?: @"";
    unichar c = (chars.length == 1) ? [chars characterAtIndex:0] : 0;

    if (_session.raw.length > 0) {
        if (keyCode == UIKeyboardHIDUsageKeyboardEscape) {
            [_session clear];
            [self deliverSessionToProxy];
            return YES;
        }
        if (keyCode == UIKeyboardHIDUsageKeyboardDeleteOrBackspace) {
            [self keyGridDidTapBackspace:_keyGrid accelerated:NO];
            return YES;
        }
        if (keyCode == UIKeyboardHIDUsageKeyboardReturnOrEnter ||
            keyCode == UIKeyboardHIDUsageKeypadEnter || c == '\r' || c == '\n') {
            [self keyGridDidTapReturn:_keyGrid];
            if (!_session.raw.length && _hardwarePinyinOverride) {
                _hardwarePinyinOverride = NO;
                [self applyLayoutModePreference];
            }
            return YES;
        }
        if (keyCode == UIKeyboardHIDUsageKeyboardSpacebar || c == ' ') {
            [self keyGridDidTapSpace:_keyGrid];
            return YES;
        }
        if (!(flags & UIKeyModifierShift) && c >= '1' && c <= '9') {
            NSArray<Candidate *> *items = [self effectiveCandidates];
            NSUInteger idx = (NSUInteger)(c - '1');
            if (idx < items.count) {
                [self selectCandidate:items[idx] atIndex:idx];
            }
            return YES;
        }
        if (c == '\'') {
            [self keyGridDidTapApostrophe:_keyGrid];
            return YES;
        }
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) {
            [self handleHardwareCompositionText:chars];
            return YES;
        }
        NSString *mapped = QPMappedChineseHardwarePunctuation(c);
        if (mapped) {
            [self insertDirectPunctuationOrSymbol:mapped];
            return YES;
        }
        return NO;
    }

    BOOL shiftedOrCaps = ((flags & (UIKeyModifierShift | UIKeyModifierAlphaShift)) != 0);
    if (!shiftedOrCaps && c >= 'a' && c <= 'z') {
        [self handleHardwareCompositionText:chars];
        return YES;
    }
    if (!shiftedOrCaps && c == ';') {
        [self handleHardwareCompositionText:@";"];
        return YES;
    }
    NSString *mapped = QPMappedChineseHardwarePunctuation(c);
    if (mapped) {
        _lastSpaceTime = 0;
        [self verifyContextContinuity];
        [self insertDirectPunctuationOrSymbol:mapped];
        return YES;
    }
    if (_session.predicting && !isShiftKey) {
        [_session dismissPrediction];
        [self refreshCandidateUI];
    }
    return NO;
}

#ifdef QINGPIN_TESTING
- (void)setSimulatedFoldRegionInKeyboard:(CGRect)foldInContent {
    _simulatedFoldRegion = foldInContent;
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
}
#endif

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    NSMutableSet<UIPress *> *unhandled = nil;
    for (UIPress *press in presses) {
        UIKey *key = press.key;
        if (!key) {
            if (!unhandled) unhandled = [NSMutableSet set];
            [unhandled addObject:press];
            continue;
        }
        UIKeyboardHIDUsage code = key.keyCode;
        UIKeyModifierFlags flags = key.modifierFlags;
        if (code == UIKeyboardHIDUsageKeyboardLeftShift || code == UIKeyboardHIDUsageKeyboardRightShift) {
            UIKeyModifierFlags nonShift = flags & ~(UIKeyModifierShift);
            _hardwareShiftTapArmed = (nonShift == 0 && !_proxyForcedEnglish);
            if (!unhandled) unhandled = [NSMutableSet set];
            [unhandled addObject:press];
            continue;
        }
        if (![self handleHardwareKeyInput:key.characters modifierFlags:flags keyCode:code]) {
            if (!unhandled) unhandled = [NSMutableSet set];
            [unhandled addObject:press];
        }
    }
    if (unhandled.count) {
        [super pressesBegan:unhandled withEvent:event];
    }
}

- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    for (UIPress *press in presses) {
        UIKey *key = press.key;
        if (!key) continue;
        if ((key.keyCode == UIKeyboardHIDUsageKeyboardLeftShift ||
             key.keyCode == UIKeyboardHIDUsageKeyboardRightShift) && _hardwareShiftTapArmed) {
            _hardwareShiftTapArmed = NO;
            if (_session.raw.length) {
                [self commitRawPreedit];
                if (_hardwarePinyinOverride) {
                    _hardwarePinyinOverride = NO;
                    [self applyLayoutModePreference];
                }
            }
            [self keyGridDidToggleLanguage:_keyGrid];
            [self showToast:_englishMode ? @"已切换「英文」" : @"已切换「中文」"];
        }
    }
    [super pressesEnded:presses withEvent:event];
}

- (void)pressesCancelled:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    _hardwareShiftTapArmed = NO;
    [super pressesCancelled:presses withEvent:event];
}

@end
