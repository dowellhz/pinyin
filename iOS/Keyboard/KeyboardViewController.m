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

#include <string.h>

enum { QPMarkedAnchorWindow = 16 };

// Irreversible rolling hash anchor around the marked insertion point.
// Stores ZERO host characters or NSStrings in memory and is completely skipped during secure input.
typedef struct {
    uint64_t beforeSuffixHashes[QPMarkedAnchorWindow + 1];
    uint64_t afterPrefixHash;
    uint64_t activeBeforeHash;
    uint64_t prevActiveBeforeHash;
    uint8_t beforeTailCap;
    uint8_t afterHeadLen;
    uint8_t activeBeforeLen;
    uint8_t prevActiveBeforeLen;
    BOOL valid;
    BOOL beforeNonEmpty;
    BOOL afterNonEmpty;
    BOOL hasPrevActive;
} QPMarkedAnchorState;

static uint64_t QPFnv1aStepRange(uint64_t h, NSString *s, NSRange range) {
    for (NSUInteger i = 0; i < range.length; ++i) {
        h ^= (uint64_t)[s characterAtIndex:range.location + i];
        h *= 1099511628211ULL;
    }
    return h;
}

static void QPCaptureMarkedAnchorOrigin(QPMarkedAnchorState *st, NSString *before, NSString *after) {
    memset(st, 0, sizeof(*st));
    st->valid = YES;
    NSUInteger bLen = before.length;
    NSUInteger bWin = MIN(bLen, (NSUInteger)QPMarkedAnchorWindow);
    st->beforeNonEmpty = (bLen > 0);
    st->beforeTailCap = (uint8_t)bWin;
    for (NSUInteger k = 0; k <= bWin; ++k) {
        st->beforeSuffixHashes[k] = QPFnv1aStepRange(14695981039346656037ULL, before, NSMakeRange(bLen - k, k));
    }
    NSUInteger aLen = after.length;
    NSUInteger aWin = MIN(aLen, (NSUInteger)QPMarkedAnchorWindow);
    st->afterNonEmpty = (aLen > 0);
    st->afterHeadLen = (uint8_t)aWin;
    st->afterPrefixHash = QPFnv1aStepRange(14695981039346656037ULL, after, NSMakeRange(0, aWin));
}

static void QPUpdateMarkedAnchorPending(QPMarkedAnchorState *st, NSString *pending) {
    if (!st->valid) return;
    if (st->activeBeforeLen > 0 || st->activeBeforeHash != 0) {
        st->prevActiveBeforeLen = st->activeBeforeLen;
        st->prevActiveBeforeHash = st->activeBeforeHash;
        st->hasPrevActive = YES;
    }
    NSUInteger m = pending.length;
    NSUInteger mWin = MIN(m, (NSUInteger)QPMarkedAnchorWindow);
    NSUInteger takeOrig = MIN((NSUInteger)st->beforeTailCap, (NSUInteger)QPMarkedAnchorWindow - mWin);
    st->activeBeforeLen = (uint8_t)(takeOrig + mWin);
    st->activeBeforeHash = QPFnv1aStepRange(st->beforeSuffixHashes[takeOrig], pending, NSMakeRange(m - mWin, mWin));
}

static BOOL QPQueryProxyDocumentID(id<UITextDocumentProxy> proxy, NSUUID * __autoreleasing *outDocID) {
    if (outDocID) *outDocID = nil;
    if (!proxy || ![proxy respondsToSelector:@selector(documentIdentifier)]) return NO;
    @try {
        NSUUID *doc = proxy.documentIdentifier;
        if (outDocID) *outDocID = doc;
        return YES;
    } @catch (NSException *e) {
        (void)e;
        return NO;
    }
}

static NSUUID *QPProxyDocumentID(id<UITextDocumentProxy> proxy) {
    NSUUID *doc = nil;
    QPQueryProxyDocumentID(proxy, &doc);
    return doc;
}

static BOOL QPProxyDocumentSwitched(NSUUID *beforeDoc, NSUUID *afterDoc) {
    if (beforeDoc == nil && afterDoc == nil) return NO;
    if (beforeDoc == nil || afterDoc == nil) return YES;
    return ![beforeDoc isEqual:afterDoc];
}

static BOOL QPProxyDocumentChangedOrLost(NSUUID *beforeDoc, BOOL afterOK, NSUUID *afterDoc) {
    if (!afterOK) return YES;
    return QPProxyDocumentSwitched(beforeDoc, afterDoc);
}

static BOOL QPQueryProxySecure(id<UITextDocumentProxy> proxy, BOOL *outSecure) {
    if (outSecure) *outSecure = NO;
    if (!proxy) return NO;
    if (![proxy respondsToSelector:@selector(isSecureTextEntry)]) return YES;
    @try {
        BOOL sec = proxy.secureTextEntry;
        if (outSecure) *outSecure = sec;
        return YES;
    } @catch (NSException *e) {
        (void)e;
        return NO;
    }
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
    UIView *_themePickerView;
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
    BOOL _isDisappearing;
    BOOL _cachedSecureProxy;
    BOOL _hasCachedSecureProxy;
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
            UIWindow *win = vc ? (vc.view.window ?: vc.inputView.window) : nil;
            if (!vc || vc->_englishMode || vc->_isDisappearing || !win || !vc->_session.raw.length) return;
            if (vc->_candidateBar.hasActiveCandidateTouch || vc->_expandedView.hasActiveCandidateTouch ||
                vc->_candidateMenuOverlay != nil) return;
            id<UITextDocumentProxy> proxy = vc.textDocumentProxy;
            NSUUID *currentDoc = nil;
            BOOL docOK = QPQueryProxyDocumentID(proxy, &currentDoc);
            vc->_hasCachedSecureProxy = NO;
            BOOL nowSecure = NO;
            BOOL secOK = QPQueryProxySecure(proxy, &nowSecure);
            if (secOK) {
                vc->_cachedSecureProxy = nowSecure;
                vc->_hasCachedSecureProxy = YES;
                if (nowSecure) {
                    [vc purgeTransientPrivacyState:(!vc->_session.raw.length)];
                }
            }
            BOOL preSwitched = docOK && currentDoc != nil &&
                               ((vc->_lastDocumentID != nil && ![vc->_lastDocumentID isEqual:currentDoc]) ||
                                (vc->_lastDocumentID == nil && (vc->_session.raw.length > 0 || vc->_hasMarkedText)));
            if (preSwitched || (secOK && nowSecure)) {
                if (preSwitched || (nowSecure && vc->_markedAnchor.valid)) {
                    vc->_virtualCursor = 0;
                    vc->_hasMarkedText = NO;
                    vc->_needsUnmarkBeforeNextEdit = NO;
                    vc->_lastDeliveredRaw = nil;
                    vc->_lastDeliveredT9Filter = nil;
                    vc->_lastSpaceTime = 0;
                    if (currentDoc) vc->_lastDocumentID = currentDoc;
                    [vc clearMarkedAnchors];
                    [vc->_session clear];
                    [vc->_session purgeIdleState];
                    vc->_keyGrid.composing = NO;
                    [vc collapseExpandedCandidates];
                    if (nowSecure) [vc purgeTransientPrivacyState:YES];
                    [vc updateThemeAndProxyTraits];
                    [vc refreshCandidateUI];
                }
                return;
            }
            const BOOL isT9 = vc->_session.t9Mode;
            // Abandon asynchronous lateRanking whenever target identity or secure status cannot be verified.
            if (!proxy || !docOK || !secOK ||
                (vc->_lastDocumentID != nil && currentDoc == nil) ||
                (isT9 && vc->_hasMarkedText && (currentDoc == nil || vc->_lastDocumentID == nil))) {
                return;
            }
            NSArray<Candidate *> *prevItems = vc->_session.items;
            NSString *prevPreedit = isT9 ? ([vc formattedInlinePreedit] ?: @"") : @"";
            apply();
            if (isT9 && vc->_hasMarkedText && !vc->_needsUnmarkBeforeNextEdit) {
                NSString *nextPreedit = [vc formattedInlinePreedit];
                if (nextPreedit.length > 0 && ![nextPreedit isEqualToString:prevPreedit] && proxy) {
                    NSUUID *beforeDoc = currentDoc;
                    QPMarkedAnchorState savedAnchor = vc->_markedAnchor;
                    BOOL savedReported = vc->_proxyReportedMarkedPresence;
                    QPMarkedAnchorState nextAnchor = savedAnchor;
                    QPUpdateMarkedAnchorPending(&nextAnchor, nextPreedit);
                    [vc markProxyEdited];
                    BOOL setMarkedThrew = NO;
                    @try {
                        [proxy setMarkedText:nextPreedit selectedRange:NSMakeRange(nextPreedit.length, 0)];
                    } @catch (NSException *e) {
                        (void)e;
                        setMarkedThrew = YES;
                    }
                    NSUUID *afterDoc = nil;
                    BOOL afterDocOK = QPQueryProxyDocumentID(proxy, &afterDoc);
                    vc->_hasCachedSecureProxy = NO;
                    BOOL afterSecure = NO;
                    BOOL afterSecOK = QPQueryProxySecure(proxy, &afterSecure);
                    if (afterSecOK) {
                        vc->_cachedSecureProxy = afterSecure;
                        vc->_hasCachedSecureProxy = YES;
                        if (afterSecure) [vc purgeTransientPrivacyState:(!vc->_session.raw.length)];
                    }
                    void (^cleanupSwitched)(NSUUID *, BOOL) = ^(NSUUID *newDoc, BOOL secNow) {
                        vc->_virtualCursor = 0;
                        vc->_hasMarkedText = NO;
                        vc->_needsUnmarkBeforeNextEdit = NO;
                        vc->_lastDeliveredRaw = nil;
                        vc->_lastDeliveredT9Filter = nil;
                        vc->_lastSpaceTime = 0;
                        if (newDoc) vc->_lastDocumentID = newDoc;
                        [vc clearMarkedAnchors];
                        [vc->_session clear];
                        [vc->_session purgeIdleState];
                        vc->_keyGrid.composing = NO;
                        [vc collapseExpandedCandidates];
                        if (secNow) [vc purgeTransientPrivacyState:YES];
                        [vc updateThemeAndProxyTraits];
                        [vc refreshCandidateUI];
                    };
                    BOOL switched = (beforeDoc && afterDocOK && afterDoc && ![beforeDoc isEqual:afterDoc]) ||
                                    (afterSecOK && afterSecure && savedAnchor.valid);
                    if (switched) {
                        cleanupSwitched(afterDoc, afterSecOK && afterSecure);
                        return;
                    }
                    BOOL targetVerified = (beforeDoc && afterDocOK && afterDoc && [beforeDoc isEqual:afterDoc] &&
                                           afterSecOK && !afterSecure);
                    if (setMarkedThrew) {
                        BOOL hostAcceptedNext = NO;
                        if (targetVerified && savedAnchor.valid &&
                            (nextAnchor.activeBeforeLen != savedAnchor.activeBeforeLen ||
                             nextAnchor.activeBeforeHash != savedAnchor.activeBeforeHash)) {
                            @try {
                                NSString *nowBefore = proxy.documentContextBeforeInput ?: @"";
                                NSUInteger bLen = nowBefore.length;
                                NSUInteger bWin = MIN(bLen, (NSUInteger)QPMarkedAnchorWindow);
                                uint64_t bHash = QPFnv1aStepRange(14695981039346656037ULL, nowBefore, NSMakeRange(bLen - bWin, bWin));
                                if (bWin == nextAnchor.activeBeforeLen && bHash == nextAnchor.activeBeforeHash) {
                                    hostAcceptedNext = YES;
                                }
                            } @catch (NSException *e) {
                                (void)e;
                            }
                            NSUUID *postCtxDoc = nil;
                            BOOL postCtxDocOK = QPQueryProxyDocumentID(proxy, &postCtxDoc);
                            vc->_hasCachedSecureProxy = NO;
                            BOOL postCtxSec = NO;
                            BOOL postCtxSecOK = QPQueryProxySecure(proxy, &postCtxSec);
                            if (postCtxSecOK) {
                                vc->_cachedSecureProxy = postCtxSec;
                                vc->_hasCachedSecureProxy = YES;
                                if (postCtxSec) [vc purgeTransientPrivacyState:(!vc->_session.raw.length)];
                            }
                            BOOL postCtxSwitched = (beforeDoc && postCtxDocOK && postCtxDoc && ![beforeDoc isEqual:postCtxDoc]) ||
                                                   (postCtxSecOK && postCtxSec && savedAnchor.valid);
                            if (postCtxSwitched) {
                                cleanupSwitched(postCtxDoc, postCtxSecOK && postCtxSec);
                                return;
                            }
                            targetVerified = (beforeDoc && postCtxDocOK && postCtxDoc && [beforeDoc isEqual:postCtxDoc] &&
                                              postCtxSecOK && !postCtxSec);
                        }
                        // Re-verify document identity and secure state right after any context read, then issue one
                        // idempotent synchronizing setMarkedText: whenever targetVerified holds so host mark and
                        // candidate bar stay aligned even if the host hid marked text or returned stale preedit context.
                        if (!hostAcceptedNext && targetVerified) {
                            BOOL retryThrew = NO;
                            [vc markProxyEdited];
                            @try {
                                [proxy setMarkedText:nextPreedit selectedRange:NSMakeRange(nextPreedit.length, 0)];
                            } @catch (NSException *e) {
                                (void)e;
                                retryThrew = YES;
                            }
                            NSUUID *retryDoc = nil;
                            BOOL retryDocOK = QPQueryProxyDocumentID(proxy, &retryDoc);
                            vc->_hasCachedSecureProxy = NO;
                            BOOL retrySec = NO;
                            BOOL retrySecOK = QPQueryProxySecure(proxy, &retrySec);
                            if (retrySecOK) {
                                vc->_cachedSecureProxy = retrySec;
                                vc->_hasCachedSecureProxy = YES;
                                if (retrySec) [vc purgeTransientPrivacyState:(!vc->_session.raw.length)];
                            }
                            BOOL retrySwitched = (beforeDoc && retryDocOK && retryDoc && ![beforeDoc isEqual:retryDoc]) ||
                                                 (retrySecOK && retrySec && savedAnchor.valid);
                            if (retrySwitched) {
                                cleanupSwitched(retryDoc, retrySecOK && retrySec);
                                return;
                            }
                            if (!retryThrew && retryDocOK && retryDoc && [beforeDoc isEqual:retryDoc] &&
                                retrySecOK && !retrySec) {
                                hostAcceptedNext = YES;
                            }
                        }
                        if (!hostAcceptedNext) {
                            QPMarkedAnchorState reconciledAnchor = savedAnchor;
                            if (reconciledAnchor.valid) {
                                reconciledAnchor.prevActiveBeforeLen = nextAnchor.activeBeforeLen;
                                reconciledAnchor.prevActiveBeforeHash = nextAnchor.activeBeforeHash;
                                reconciledAnchor.hasPrevActive = YES;
                            }
                            vc->_markedAnchor = reconciledAnchor;
                            vc->_proxyReportedMarkedPresence = savedReported;
                            [vc->_session restoreItems:prevItems];
                            [vc refreshCandidateUI];
                            return;
                        }
                    } else if (!targetVerified) {
                        [vc refreshCandidateUI];
                        return;
                    }
                    vc->_markedAnchor = nextAnchor;
                    vc->_lastDeliveredRaw = [vc->_session.raw copy];
                    vc->_lastDeliveredT9Filter = [vc->_session.t9FilterSyllable copy];
                    @try {
                        if (proxy.hasText || proxy.selectedText.length > 0) {
                            vc->_proxyReportedMarkedPresence = YES;
                        }
                    } @catch (NSException *e) {
                        (void)e;
                    }
                }
            }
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
    [self applyLayoutModePreference];
    [self updateThemeAndProxyTraits];
    [self refreshCandidateUI];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    _isDisappearing = NO;
    _hasCachedSecureProxy = NO;
    _lastSpaceTime = 0;
    _needsUnmarkBeforeNextEdit = NO;
    _lastDeliveredRaw = nil;
    _lastDeliveredT9Filter = nil;
    NSUUID *appearDoc = QPProxyDocumentID(self.textDocumentProxy);
    if (appearDoc) _lastDocumentID = appearDoc;
    _contentView.hidden = NO;
    _heightConstraint.constant = [self preferredKeyboardHeight];
    [self syncPreferences];
    [self updateThemeAndProxyTraits];
    [self refreshCandidateUI];
}

- (void)clearMarkedAnchors {
    _proxyReportedMarkedPresence = NO;
    memset(&_markedAnchor, 0, sizeof(_markedAnchor));
}

- (void)purgeTransientPrivacyState:(BOOL)scrubCandidateButtons {
    [self clearMarkedAnchors];
    _virtualCursor = 0;
    _lastSpaceTime = 0;
    _lastDeliveredRaw = nil;
    _lastDeliveredT9Filter = nil;
    [_session discardPendingChoices];
    [_session purgeIdleState];
    if (scrubCandidateButtons) {
        [_candidateBar purgeSensitiveTitles];
        [_expandedView purgeSensitiveTitles];
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    _isDisappearing = YES;
    _hasCachedSecureProxy = NO;
    _needsUnmarkBeforeNextEdit = NO;
    _lastDeliveredRaw = nil;
    _lastDeliveredT9Filter = nil;
    [_keyGrid cancelActiveInteractions];
    [self dismissCandidateActionMenu];
    [self collapseThemePicker];
    [self collapseExpandedCandidates];
    [_actionToast removeFromSuperview];
    _actionToast = nil;
    if (_hasMarkedText) {
        @try {
            [self markProxyEdited];
            [self.textDocumentProxy setMarkedText:@"" selectedRange:NSMakeRange(0, 0)];
            [self.textDocumentProxy unmarkText];
        } @catch (NSException *e) { (void)e; }
        _hasMarkedText = NO;
    }
    [_session clear];
    _keyGrid.composing = NO;
    [self purgeTransientPrivacyState:YES];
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
    if (_themePickerView) {
        _themePickerView.frame = bodyFrame;
        [self layoutThemePickerCards];
    }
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
    [self collapseThemePicker];
    if (!_session.raw.length) {
        [self purgeTransientPrivacyState:YES];
        [self refreshCandidateUI];
    }
    [QPKeyboardTheme purgeMemoryCache];
}

#pragma mark - Preferences & Proxy Inspection

- (void)applyLayoutModePreference {
    BOOL wantT9 = (QPSharedConfig.keyboardLayoutMode == QPKeyboardLayout9Key);
    BOOL activeT9 = wantT9 && !_englishMode;
    if (_session.t9Mode != activeT9) {
        if (_session.raw.length) [self commitRawPreedit];
        _session.t9Mode = activeT9;
    }
    if (_keyGrid) {
        _keyGrid.t9Layout = wantT9;
    }
    if (_candidateBar) {
        _candidateBar.t9Layout = wantT9;
    }
}

- (void)syncPreferences {
    gSharedEngine.disableCorrections = !QPSharedConfig.correctionsEnabled;
    BOOL allowSmart = QPSharedConfig.smartRankingEnabled &&
                      (NSProcessInfo.processInfo.systemUptime >= _memoryWarningCooldownUntil);
    gSharedRanker.enabled = allowSmart;
    gSharedLearning.paused = QPSharedConfig.learningPaused;
    _session.predictionsEnabled = QPSharedConfig.predictionsEnabled;
    [self applyLayoutModePreference];
}

- (BOOL)isSecureProxy {
    if (_hasCachedSecureProxy) return _cachedSecureProxy;
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    BOOL sec = NO;
    if (!QPQueryProxySecure(proxy, &sec)) {
        // Fail closed when secureTextEntry cannot be verified: never cache as non-secure,
        // and purge transient privacy state so unknown security status cannot record words or context.
        [self purgeTransientPrivacyState:(!_session.raw.length)];
        return YES;
    }
    _cachedSecureProxy = sec;
    _hasCachedSecureProxy = YES;
    if (sec) {
        [self purgeTransientPrivacyState:(!_session.raw.length)];
    }
    return sec;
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
    if (_themePickerView && !_themePickerView.hidden) {
        [self rebuildThemePickerCardsWithTheme:theme];
    }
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

#pragma mark - Text Proxy Lifecycle

- (void)textWillChange:(id<UITextInput>)textInput {
    (void)textInput;
    _hasCachedSecureProxy = NO;
    _lastSpaceTime = 0;
    [self syncPreferences];
}

- (void)markProxyEdited {
    _lastProxyEditTime = NSProcessInfo.processInfo.systemUptime;
}

- (void)textDidChange:(id<UITextInput>)textInput {
    (void)textInput;
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    NSUUID *docID = QPProxyDocumentID(proxy);
    BOOL docChanged = docID != nil &&
                      ((_lastDocumentID != nil && ![docID isEqual:_lastDocumentID]) ||
                       (_lastDocumentID == nil &&
                        (_session.raw.length > 0 || _hasMarkedText || _virtualCursor > 0 || _session.context.length > 0)));
    if (docID) _lastDocumentID = docID;

    _hasCachedSecureProxy = NO;
    BOOL secure = [self isSecureProxy];

    if (!docChanged && _hasMarkedText && (proxy.hasText || proxy.selectedText.length > 0)) {
        _proxyReportedMarkedPresence = YES;
    }

    NSTimeInterval elapsed = NSProcessInfo.processInfo.systemUptime - _lastProxyEditTime;
    if (!docChanged && _session.raw.length && _hasMarkedText) {
        if (secure) {
            if (elapsed < 0.42) return;
        } else if (_markedAnchor.valid) {
            BOOL keepComposing = NO;
            @autoreleasepool {
                NSString *nowBefore = proxy.documentContextBeforeInput ?: @"";
                NSString *nowAfter = proxy.documentContextAfterInput ?: @"";
                NSUInteger bLen = nowBefore.length;
                NSUInteger bWin = MIN(bLen, (NSUInteger)QPMarkedAnchorWindow);
                uint64_t bHash = QPFnv1aStepRange(14695981039346656037ULL, nowBefore, NSMakeRange(bLen - bWin, bWin));
                NSUInteger aLen = nowAfter.length;
                NSUInteger aWin = MIN(aLen, (NSUInteger)QPMarkedAnchorWindow);
                uint64_t aHash = QPFnv1aStepRange(14695981039346656037ULL, nowAfter, NSMakeRange(0, aWin));

                BOOL sameBefore = (bWin == _markedAnchor.beforeTailCap &&
                                   bHash == _markedAnchor.beforeSuffixHashes[_markedAnchor.beforeTailCap]) ||
                                  (bWin == _markedAnchor.activeBeforeLen &&
                                   bHash == _markedAnchor.activeBeforeHash) ||
                                  (elapsed < 0.42 && _markedAnchor.hasPrevActive &&
                                   bWin == _markedAnchor.prevActiveBeforeLen &&
                                   bHash == _markedAnchor.prevActiveBeforeHash);
                BOOL sameAfter = (aWin == _markedAnchor.afterHeadLen && aHash == _markedAnchor.afterPrefixHash);
                BOOL nowHasAnyText = proxy.hasText || proxy.selectedText.length > 0 || bLen > 0 || aLen > 0;
                BOOL wiped = (_proxyReportedMarkedPresence || _markedAnchor.beforeNonEmpty || _markedAnchor.afterNonEmpty) &&
                             !nowHasAnyText;
                // Preserve composition across XPC echoes and streaming web DOM updates when surrounding
                // anchors remain intact, while immediately catching 100ms/500ms Clear (x) taps & cursor jumps.
                keepComposing = (!wiped && sameBefore && sameAfter);
            }
            if (keepComposing) {
                return;
            }
        } else if (elapsed < 0.42) {
            return;
        }
    } else if (!docChanged && !_session.raw.length && elapsed < 0.42) {
        if (!secure && (_virtualCursor > 0 || _session.context.length > 0 || _session.predicting)) {
            BOOL keepPostCommitState = NO;
            @autoreleasepool {
                NSString *nowBefore = proxy.documentContextBeforeInput ?: @"";
                NSString *nowAfter = proxy.documentContextAfterInput ?: @"";
                BOOL hasAny = proxy.hasText || proxy.selectedText.length > 0 ||
                              nowBefore.length > 0 || nowAfter.length > 0;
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
            }
            if (keepPostCommitState) return;
        } else {
            return;
        }
    }

    // External cursor jump, field wipe, or field switch: close any active composition cleanly before reset.
    _virtualCursor = 0;
    _lastSpaceTime = 0;
    _needsUnmarkBeforeNextEdit = NO;
    _lastDeliveredRaw = nil;
    _lastDeliveredT9Filter = nil;
    [self clearMarkedAnchors];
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
        [_session purgeIdleState];
        _keyGrid.composing = NO;
        [self collapseExpandedCandidates];
    } else {
        [_session purgeIdleState];
    }
    [self updateThemeAndProxyTraits];
    [self refreshCandidateUI];
}

#pragma mark - Preedit & Commit Delivery

- (NSString *)formattedInlinePreedit {
    if (!_session.raw.length) return @"";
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

typedef NS_ENUM(NSUInteger, QPProxyContinuityState) {
    QPProxyContinuityIntact = 0,
    QPProxyContinuitySwitched,
    QPProxyContinuityUnverified
};

- (void)resetForSilentProxySwitchTo:(nullable NSUUID *)newDoc secure:(BOOL)secureNow {
    _virtualCursor = 0;
    _hasMarkedText = NO;
    _needsUnmarkBeforeNextEdit = NO;
    _lastDeliveredRaw = nil;
    _lastDeliveredT9Filter = nil;
    _lastSpaceTime = 0;
    if (newDoc) _lastDocumentID = newDoc;
    [self clearMarkedAnchors];
    [_session discardPendingChoices];
    [_session clear];
    [_session purgeIdleState];
    _keyGrid.composing = NO;
    [self collapseExpandedCandidates];
    if (secureNow) [self purgeTransientPrivacyState:YES];
    [self updateThemeAndProxyTraits];
    [self refreshCandidateUI];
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
        _hasCachedSecureProxy = NO;
        BOOL sec = NO;
        BOOL secOK = QPQueryProxySecure(proxy, &sec);
        if (secOK) {
            _cachedSecureProxy = sec;
            _hasCachedSecureProxy = YES;
        }
        [self resetForSilentProxySwitchTo:curDoc secure:(!secOK || sec)];
        return QPProxyContinuitySwitched;
    }
    return QPProxyContinuityIntact;
}

- (BOOL)reconcilePendingUnmarkInProxy:(nullable id<UITextDocumentProxy>)proxy closeOrphanMark:(BOOL)closeOrphanMark {
    if (!proxy) return NO;
    if ((_needsUnmarkBeforeNextEdit || (closeOrphanMark && _hasMarkedText && !_session.raw.length)) &&
        [self verifyActiveProxyContinuity:proxy] != QPProxyContinuityIntact) {
        return NO;
    }
    NSUUID *beforeDoc = nil;
    if (!QPQueryProxyDocumentID(proxy, &beforeDoc)) return NO;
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
            _virtualCursor = 0;
            _lastDeliveredRaw = nil;
            _lastDeliveredT9Filter = nil;
            if (switched) {
                _hasMarkedText = NO;
                _needsUnmarkBeforeNextEdit = NO;
                _lastSpaceTime = 0;
                _lastDocumentID = afterDoc;
            } else if (!afterOK) {
                _needsUnmarkBeforeNextEdit = YES;
            }
            [self clearMarkedAnchors];
            [_session clear];
            [_session purgeIdleState];
            _keyGrid.composing = NO;
            [self collapseExpandedCandidates];
            [self refreshCandidateUI];
            return NO;
        }
    }
    if (closeOrphanMark && _hasMarkedText && !_session.raw.length) {
        BOOL orphanUnmarkFailed = NO;
        @try {
            [self markProxyEdited];
            [proxy unmarkText];
            _hasMarkedText = NO;
            _lastDeliveredRaw = nil;
            _lastDeliveredT9Filter = nil;
        } @catch (NSException *e) {
            (void)e;
            _hasMarkedText = NO;
            _needsUnmarkBeforeNextEdit = YES;
            _lastDeliveredRaw = nil;
            _lastDeliveredT9Filter = nil;
            orphanUnmarkFailed = YES;
        }
        [self clearMarkedAnchors];
        NSUUID *afterDoc = nil;
        BOOL afterOK = QPQueryProxyDocumentID(proxy, &afterDoc);
        BOOL switched = afterOK && QPProxyDocumentSwitched(beforeDoc, afterDoc);
        if (switched || !afterOK || orphanUnmarkFailed) {
            _virtualCursor = 0;
            if (switched) {
                _hasMarkedText = NO;
                _needsUnmarkBeforeNextEdit = NO;
                _lastSpaceTime = 0;
                _lastDocumentID = afterDoc;
            } else if (!afterOK && !orphanUnmarkFailed) {
                _hasMarkedText = NO;
            }
            [_session clear];
            [_session purgeIdleState];
            _keyGrid.composing = NO;
            [self collapseExpandedCandidates];
            [self refreshCandidateUI];
            return NO;
        }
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
        // Confirm active IME composition via setMarkedText + unmarkText (W3C/WebKit confirmComposition / compositionend).
        // Re-verify documentIdentifier between the two RPCs so if the proxy switched to field B (including UUID -> nil)
        // after setMarkedText: returned normally, we NEVER call unmarkText on B's preedit!
        @try {
            [proxy setMarkedText:text selectedRange:NSMakeRange(text.length, 0)];
        } @catch (NSException *e) {
            (void)e;
            [self clearMarkedAnchors];
            NSUUID *errDoc = nil;
            BOOL errOK = QPQueryProxyDocumentID(proxy, &errDoc);
            if (errOK && QPProxyDocumentSwitched(beforeDoc, errDoc)) {
                _hasMarkedText = NO;
                _needsUnmarkBeforeNextEdit = NO;
                _lastDeliveredRaw = nil;
                _lastDeliveredT9Filter = nil;
                _lastDocumentID = errDoc;
            }
            return NO;
        }
        _lastDeliveredRaw = nil;
        _lastDeliveredT9Filter = nil;
        [self clearMarkedAnchors];
        NSUUID *midDoc = nil;
        BOOL midOK = QPQueryProxyDocumentID(proxy, &midDoc);
        if (!midOK || QPProxyDocumentSwitched(beforeDoc, midDoc)) {
            _hasMarkedText = NO;
            if (midOK) {
                _needsUnmarkBeforeNextEdit = NO;
                _lastDocumentID = midDoc;
            } else {
                _needsUnmarkBeforeNextEdit = YES;
            }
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
                _needsUnmarkBeforeNextEdit = NO;
                _lastDocumentID = errDoc;
            } else {
                _needsUnmarkBeforeNextEdit = YES;
            }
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
    if (!afterOK || QPProxyDocumentSwitched(beforeDoc, afterDoc)) {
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
    NSString *commit = _session.commit;
    NSString *pending = [self formattedInlinePreedit];
    BOOL secure = [self isSecureProxy];

    [self markProxyEdited];
    if (![self reconcilePendingUnmarkInProxy:proxy closeOrphanMark:NO]) return NO;
    if (commit.length) {
        BOOL committed = [self commitTextToProxy:commit];
        secure = secure || [self isSecureProxy];
        NSUUID *afterCommitDoc = nil;
        BOOL afterCommitOK = QPQueryProxyDocumentID(proxy, &afterCommitDoc);
        BOOL switchedDuringCommit = afterCommitOK && QPProxyDocumentSwitched(initialDoc, afterCommitDoc);
        if (!committed || !afterCommitOK || switchedDuringCommit) {
            _virtualCursor = 0;
            _lastDeliveredRaw = nil;
            _lastDeliveredT9Filter = nil;
            if (switchedDuringCommit) {
                _hasMarkedText = NO;
                _needsUnmarkBeforeNextEdit = NO;
                _lastSpaceTime = 0;
                _lastDocumentID = afterCommitDoc;
            }
            [self clearMarkedAnchors];
            [_session clear];
            [_session purgeIdleState];
            _keyGrid.composing = NO;
            [self collapseExpandedCandidates];
            [self refreshCandidateUI];
            return NO;
        }
        _lastDeliveredRaw = nil;
        _lastDeliveredT9Filter = nil;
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
            [_session discardPendingChoices];
            [_session breakPhrase];
        }
        [_session scheduleIdleCleanupIfNeeded];
    }

    NSUUID *nowDoc = nil;
    BOOL nowDocOK = QPQueryProxyDocumentID(proxy, &nowDoc);
    if (!nowDocOK || QPProxyDocumentSwitched(initialDoc, nowDoc)) {
        _virtualCursor = 0;
        if (nowDocOK) {
            _hasMarkedText = NO;
            _needsUnmarkBeforeNextEdit = NO;
            _lastSpaceTime = 0;
            _lastDocumentID = nowDoc;
        }
        _lastDeliveredRaw = nil;
        _lastDeliveredT9Filter = nil;
        [self clearMarkedAnchors];
        [_session clear];
        [_session purgeIdleState];
        _keyGrid.composing = NO;
        [self collapseExpandedCandidates];
        [self refreshCandidateUI];
        return NO;
    }

    if (pending.length) {
        QPMarkedAnchorState savedAnchor = _markedAnchor;
        BOOL savedReported = _proxyReportedMarkedPresence;
        if (!secure) {
            if (!_hasMarkedText) {
                @autoreleasepool {
                    QPCaptureMarkedAnchorOrigin(&_markedAnchor,
                                                proxy.documentContextBeforeInput ?: @"",
                                                proxy.documentContextAfterInput ?: @"");
                }
                _proxyReportedMarkedPresence = NO;
            }
            QPUpdateMarkedAnchorPending(&_markedAnchor, pending);
        } else {
            [self clearMarkedAnchors];
        }
        @try {
            [proxy setMarkedText:pending selectedRange:NSMakeRange(pending.length, 0)];
            NSUUID *postSetDoc = nil;
            BOOL postSetOK = QPQueryProxyDocumentID(proxy, &postSetDoc);
            if (!postSetOK || QPProxyDocumentSwitched(initialDoc, postSetDoc)) {
                _virtualCursor = 0;
                _hasMarkedText = NO;
                if (postSetOK) {
                    _needsUnmarkBeforeNextEdit = NO;
                    _lastDocumentID = postSetDoc;
                } else {
                    _needsUnmarkBeforeNextEdit = YES;
                }
                _lastDeliveredRaw = nil;
                _lastDeliveredT9Filter = nil;
                _lastSpaceTime = 0;
                [self clearMarkedAnchors];
                [_session clear];
                [_session purgeIdleState];
                _keyGrid.composing = NO;
                [self collapseExpandedCandidates];
                [self refreshCandidateUI];
                return NO;
            }
            _hasMarkedText = YES;
            if (initialDoc) _lastDocumentID = initialDoc;
            _lastDeliveredRaw = [_session.raw copy];
            _lastDeliveredT9Filter = [_session.t9FilterSyllable copy];
            if (proxy.hasText || proxy.selectedText.length > 0) {
                _proxyReportedMarkedPresence = YES;
            }
        } @catch (NSException *e) {
            (void)e;
            NSUUID *errDoc = nil;
            BOOL errOK = QPQueryProxyDocumentID(proxy, &errDoc);
            if (errOK && QPProxyDocumentSwitched(initialDoc, errDoc)) {
                _virtualCursor = 0;
                _hasMarkedText = NO;
                _needsUnmarkBeforeNextEdit = NO;
                _lastDeliveredRaw = nil;
                _lastDeliveredT9Filter = nil;
                _lastSpaceTime = 0;
                _lastDocumentID = errDoc;
                [self clearMarkedAnchors];
                [_session clear];
                [_session purgeIdleState];
                _keyGrid.composing = NO;
                [self collapseExpandedCandidates];
                [self refreshCandidateUI];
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
        @try {
            [proxy setMarkedText:@"" selectedRange:NSMakeRange(0, 0)];
            NSUUID *midDoc = nil;
            BOOL midOK = QPQueryProxyDocumentID(proxy, &midDoc);
            if (!midOK || QPProxyDocumentSwitched(initialDoc, midDoc)) {
                _virtualCursor = 0;
                _hasMarkedText = NO;
                if (midOK) {
                    _needsUnmarkBeforeNextEdit = NO;
                    _lastDocumentID = midDoc;
                } else {
                    _needsUnmarkBeforeNextEdit = YES;
                }
                _lastDeliveredRaw = nil;
                _lastDeliveredT9Filter = nil;
                _lastSpaceTime = 0;
                [self clearMarkedAnchors];
                [_session clear];
                [_session purgeIdleState];
                _keyGrid.composing = NO;
                [self collapseExpandedCandidates];
                [self refreshCandidateUI];
                return NO;
            }
            [proxy unmarkText];
            _hasMarkedText = NO;
        } @catch (NSException *e) {
            (void)e;
            _hasMarkedText = NO;
            NSUUID *errDoc = nil;
            BOOL errOK = QPQueryProxyDocumentID(proxy, &errDoc);
            if (errOK && QPProxyDocumentSwitched(initialDoc, errDoc)) {
                _needsUnmarkBeforeNextEdit = NO;
                _lastDocumentID = errDoc;
            } else {
                _needsUnmarkBeforeNextEdit = YES;
            }
        }
        _lastDeliveredRaw = nil;
        _lastDeliveredT9Filter = nil;
        [self clearMarkedAnchors];
    } else {
        _lastDeliveredRaw = nil;
        _lastDeliveredT9Filter = nil;
    }

    _keyGrid.composing = (_session.raw.length > 0);
    if (!_session.raw.length) [self collapseExpandedCandidates];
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
        @try {
            [proxy setMarkedText:@"" selectedRange:NSMakeRange(0, 0)];
            NSUUID *midDoc = nil;
            BOOL midOK = QPQueryProxyDocumentID(proxy, &midDoc);
            if (!midOK || QPProxyDocumentSwitched(beforeDoc, midDoc)) {
                _hasMarkedText = NO;
                if (midOK) {
                    _needsUnmarkBeforeNextEdit = NO;
                    _lastDocumentID = midDoc;
                } else {
                    _needsUnmarkBeforeNextEdit = YES;
                }
                _lastSpaceTime = 0;
                ok = NO;
            } else {
                [proxy unmarkText];
                _hasMarkedText = NO;
            }
        } @catch (NSException *e) {
            (void)e;
            _hasMarkedText = NO;
            NSUUID *errDoc = nil;
            BOOL errOK = QPQueryProxyDocumentID(proxy, &errDoc);
            if (errOK && QPProxyDocumentSwitched(beforeDoc, errDoc)) {
                _needsUnmarkBeforeNextEdit = NO;
                _lastDocumentID = errDoc;
            } else {
                _needsUnmarkBeforeNextEdit = YES;
            }
            ok = NO;
        }
        [_session purgeIdleState];
    }
    _lastDeliveredRaw = nil;
    _lastDeliveredT9Filter = nil;
    NSUUID *afterDoc = nil;
    BOOL afterOK = QPQueryProxyDocumentID(proxy, &afterDoc);
    if (!afterOK || QPProxyDocumentSwitched(beforeDoc, afterDoc)) {
        _hasMarkedText = NO;
        if (afterOK) {
            _needsUnmarkBeforeNextEdit = NO;
            _lastDocumentID = afterDoc;
        }
        _lastSpaceTime = 0;
        ok = NO;
    }
    _keyGrid.composing = NO;
    [self collapseExpandedCandidates];
    [self refreshCandidateUI];
    return ok;
}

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
    if (items.count && _themePickerView && !_themePickerView.hidden) {
        [self collapseThemePicker];
    }
    [_candidateBar updateWithCandidates:items predicting:_session.predicting preedit:_session.preedit];
    if (!_expandedView.hidden) {
        if (items.count <= 1 || _session.predicting) {
            [self collapseExpandedCandidates];
        } else if (_session.t9Mode && _session.t9Syllables.count > 0) {
            [_expandedView reloadWithCandidates:items
                                      syllables:_session.t9Syllables
                               selectedSyllable:_session.t9FilterSyllable];
        } else {
            [_expandedView reloadWithCandidates:items syllables:nil selectedSyllable:nil];
        }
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
    NSString *before = self.textDocumentProxy.documentContextBeforeInput;
    if (!before.length) {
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
    QPProxyContinuityState cont = [self verifyActiveProxyContinuity:proxy];
    if (cont == QPProxyContinuityUnverified) return;
    NSUUID *beforeDoc = nil;
    if (!QPQueryProxyDocumentID(proxy, &beforeDoc)) return;
    if (_session.raw.length) {
        BOOL isDigit = (text.length == 1 && [text characterAtIndex:0] >= '0' && [text characterAtIndex:0] <= '9');
        if (!isDigit && [_session key:0 characters:text flags:0]) {
            [self deliverSessionToProxy];
            return;
        }
        if (![self commitTopCandidateOrRaw]) {
            return;
        }
        NSUUID *afterDoc = nil;
        BOOL afterOK = QPQueryProxyDocumentID(proxy, &afterDoc);
        if (QPProxyDocumentChangedOrLost(beforeDoc, afterOK, afterDoc)) {
            return;
        }
    }
    if (![self reconcilePendingUnmarkInProxy:proxy closeOrphanMark:YES]) return;
    if ([text isEqualToString:@"“”"]) {
        [self markProxyEdited];
        @try {
            [proxy insertText:@"“”"];
            [proxy adjustTextPositionByCharacterOffset:-1];
        } @catch (NSException *e) {
            (void)e;
            return;
        }
        _virtualCursor = 0;
        [_session purgeIdleState];
        [self refreshCandidateUI];
        return;
    }
    [self markProxyEdited];
    @try {
        [proxy insertText:text];
    } @catch (NSException *e) {
        (void)e;
        return;
    }
    if (![self isSecureProxy] && text.length == 1 && [@"，。？！：；、" containsString:text]) {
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
    // In IM boxes where Return == Send (e.g. WeChat without independent send button), '\r' inserts
    // a multi-line break in UITextView without matching shouldChangeText's [text isEqualToString:@"\n"] Send hook!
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
    _lastSpaceTime = 0;
    if ([self verifyActiveProxyContinuity:self.textDocumentProxy] == QPProxyContinuityUnverified) return;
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
    if (_session.raw.length) {
        if ([self verifyActiveProxyContinuity:self.textDocumentProxy] != QPProxyContinuityIntact) return;
        if ([_session key:0 characters:@"'" flags:0]) {
            [self deliverSessionToProxy];
        }
    }
}

- (void)keyGridDidTapBackspace:(QPKeyGridView *)grid accelerated:(BOOL)accelerated {
    (void)grid;
    _lastSpaceTime = 0;
    if (_session.raw.length || _hasMarkedText || _needsUnmarkBeforeNextEdit) {
        if ([self verifyActiveProxyContinuity:self.textDocumentProxy] != QPProxyContinuityIntact) return;
    }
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
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if (![self reconcilePendingUnmarkInProxy:proxy closeOrphanMark:YES]) return;
    [self markProxyEdited];
    [proxy deleteBackward];
    if (accelerated) [proxy deleteBackward];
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

    if (![self reconcilePendingUnmarkInProxy:proxy closeOrphanMark:YES]) return;
    BOOL secure = [self isSecureProxy];
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (!secure && QPSharedConfig.doubleSpacePeriodEnabled && (now - _lastSpaceTime) < 0.32) {
        NSString *before = proxy.documentContextBeforeInput;
        if (before.length >= 2 && [before hasSuffix:@" "]) {
            unichar prev = [before characterAtIndex:before.length - 2];
            if (prev != ' ' && prev != '\n') {
                _lastSpaceTime = 0;
                [self markProxyEdited];
                [proxy deleteBackward];
                [proxy insertText:_englishMode ? @". " : @"。"];
                [_session purgeIdleState];
                return;
            }
        }
    }
    _lastSpaceTime = secure ? 0 : now;
    [self markProxyEdited];
    [proxy insertText:@" "];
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
    [proxy insertText:@"\n"];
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
    if (![self reconcilePendingUnmarkInProxy:self.textDocumentProxy closeOrphanMark:YES]) return;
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
    if ([self verifyActiveProxyContinuity:self.textDocumentProxy] != QPProxyContinuityIntact) return;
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
        if (_session.t9Mode && _session.t9Syllables.count > 0) {
            [_expandedView reloadWithCandidates:items
                                      syllables:_session.t9Syllables
                               selectedSyllable:_session.t9FilterSyllable];
        } else {
            [_expandedView reloadWithCandidates:items syllables:nil selectedSyllable:nil];
        }
        _expandedView.hidden = NO;
        _keyGrid.hidden = YES;
        _candidateBar.expanded = YES;
    } else {
        [self collapseExpandedCandidates];
    }
}

static UIColor *QPKbdSwatchHex(uint32_t hex) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0
                           green:((hex >> 8) & 0xFF) / 255.0
                            blue:(hex & 0xFF) / 255.0
                           alpha:1.0];
}

static void QPDrawMiniKeyboardKey(QPKeyboardTheme *theme,
                                  CGRect f,
                                  NSString *label,
                                  BOOL isFunction,
                                  BOOL isSelect,
                                  BOOL isConfirm) {
    UIColor *fg = nil;
    if (theme.isTextured) {
        UIImage *img = nil;
        BOOL aspectFit = NO;
        if (isConfirm) {
            img = theme.confirmKeyImage;
            fg = theme.confirmKeyTextColor;
        } else if (isSelect) {
            img = theme.selectKeyImage ?: theme.letterKeyImage;
            fg = theme.spaceKeyTextColor;
        } else if (isFunction) {
            img = theme.functionKeyImage;
            fg = theme.systemKeyTextColor;
        } else {
            img = theme.letterKeyImage;
            fg = theme.keyTextColor;
            aspectFit = theme.letterUsesAspectFit;
        }
        [QPKeyboardTheme drawSliceImage:img
                                 inRect:CGRectInset(f, -0.8, -1.6)
                              aspectFit:aspectFit
                            highlighted:NO
                              lightTint:NO];
    } else {
        UIColor *fill = isConfirm ? theme.confirmKeyColor
                      : (isFunction ? theme.systemKeyColor : theme.letterKeyColor);
        fg = isConfirm ? theme.confirmKeyTextColor
           : (isFunction ? theme.systemKeyTextColor
                         : (isSelect ? theme.spaceKeyTextColor : theme.keyTextColor));
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:f cornerRadius:6.8];
        [fill setFill];
        [path fill];
        [theme.keyBorderColor setStroke];
        path.lineWidth = 0.8;
        [path stroke];
    }

    if (!label.length) return;
    if ([label isEqualToString:@"⌫"]) {
        UIImageSymbolConfiguration *scfg = [UIImageSymbolConfiguration configurationWithPointSize:19.0
                                                                                           weight:UIFontWeightMedium];
        UIImage *simg = [[UIImage systemImageNamed:@"delete.left" withConfiguration:scfg]
            imageWithTintColor:fg renderingMode:UIImageRenderingModeAlwaysOriginal];
        if (simg) {
            CGSize sz = simg.size;
            [simg drawInRect:CGRectMake(CGRectGetMidX(f) - sz.width * 0.5,
                                        CGRectGetMidY(f) - sz.height * 0.5 + theme.keyLegendYOffset,
                                        sz.width, sz.height)];
            return;
        }
    }
    CGFloat ptSize = (isConfirm || isSelect) ? 17.0 : (isFunction ? 15.5 : 22.0);
    UIFont *font = [theme fontOfSize:ptSize weight:UIFontWeightSemibold];
    NSDictionary *attrs = @{NSFontAttributeName: font, NSForegroundColorAttributeName: fg};
    CGSize sz = [label sizeWithAttributes:attrs];
    [label drawAtPoint:CGPointMake(CGRectGetMidX(f) - sz.width * 0.5,
                                   CGRectGetMidY(f) - sz.height * 0.5 + theme.keyLegendYOffset)
        withAttributes:attrs];
}

static void QPDrawMiniT9Key(QPKeyboardTheme *theme,
                            CGRect f,
                            NSString *number,
                            NSString *label) {
    UIColor *fg = theme.keyTextColor;
    if (theme.isTextured) {
        UIImage *img = theme.t9KeyImage ?: theme.letterKeyImage;
        [QPKeyboardTheme drawSliceImage:img
                                 inRect:CGRectInset(f, -0.8, -1.6)
                              aspectFit:NO
                            highlighted:NO
                              lightTint:NO];
    } else {
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:f cornerRadius:6.8];
        [theme.letterKeyColor setFill];
        [path fill];
        [theme.keyBorderColor setStroke];
        path.lineWidth = 0.8;
        [path stroke];
    }
    UIFont *numFont = [theme fontOfSize:13.0 weight:UIFontWeightRegular];
    NSDictionary *numAttrs = @{
        NSFontAttributeName: numFont,
        NSForegroundColorAttributeName: [fg colorWithAlphaComponent:0.86]
    };
    CGSize numSz = [number sizeWithAttributes:numAttrs];
    BOOL cjk = (label.length > 0 && [label characterAtIndex:0] > 0x7F);
    UIFont *lblFont = [theme fontOfSize:(cjk ? 19.5 : 21.0) weight:UIFontWeightSemibold];
    NSDictionary *lblAttrs = @{NSFontAttributeName: lblFont, NSForegroundColorAttributeName: fg};
    CGSize lblSz = [label sizeWithAttributes:lblAttrs];
    CGFloat totalH = numSz.height + lblSz.height - 2.0;
    CGFloat topY = CGRectGetMidY(f) - totalH * 0.5 + theme.keyLegendYOffset;
    [number drawAtPoint:CGPointMake(CGRectGetMidX(f) - numSz.width * 0.5, topY) withAttributes:numAttrs];
    [label drawAtPoint:CGPointMake(CGRectGetMidX(f) - lblSz.width * 0.5, topY + numSz.height - 2.0)
        withAttributes:lblAttrs];
}

static UIImage *QPRenderMiniT9KeyboardPreview(NSString *identifier, BOOL dark) {
    @autoreleasepool {
        const CGFloat refW = 393.0;
        const CGFloat refH = 306.0;
        const CGFloat outW = 92.0;
        const CGFloat outH = 71.5;

        QPKeyboardTheme *theme = [QPKeyboardTheme themeWithIdentifier:identifier dark:dark];
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = 3.0;
        fmt.opaque = YES;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(outW, outH)
                                                                                   format:fmt];
        return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
            CGContextRef ctx = rctx.CGContext;
            CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
            CGContextScaleCTM(ctx, outW / refW, outH / refH);

            [theme.keyboardBackground setFill];
            CGContextFillRect(ctx, CGRectMake(0, 0, refW, refH));
            if (theme.backgroundImage) {
                CGSize imgSz = theme.backgroundImage.size;
                CGFloat sc = MAX(refW / MAX(1.0, imgSz.width), refH / MAX(1.0, imgSz.height));
                CGFloat dw = imgSz.width * sc;
                CGFloat dh = imgSz.height * sc;
                [theme.backgroundImage drawInRect:CGRectMake((refW - dw) * 0.5, (refH - dh) * 0.5, dw, dh)];
            }

            CGRect barFrame = CGRectMake(6.0, 9.0, refW - 12.0, 40.0);
            if (theme.candidateImage) {
                [QPKeyboardTheme drawSliceImage:theme.candidateImage
                                         inRect:CGRectInset(barFrame, -1.0, -1.5)
                                      aspectFit:NO
                                    highlighted:NO
                                      lightTint:NO];
            } else {
                UIBezierPath *bp = [UIBezierPath bezierPathWithRoundedRect:barFrame cornerRadius:7.5];
                [theme.candidateCardColor setFill];
                [bp fill];
                [theme.candidateCardBorderColor setStroke];
                bp.lineWidth = 0.9;
                [bp stroke];
            }
            NSString *sample = @"字在输入法";
            NSDictionary *candAttrs = @{
                NSFontAttributeName: [theme fontOfSize:20.5 weight:UIFontWeightSemibold],
                NSForegroundColorAttributeName: theme.candidatePrimaryTextColor
            };
            CGSize candSz = [sample sizeWithAttributes:candAttrs];
            [sample drawAtPoint:CGPointMake(CGRectGetMinX(barFrame) + 14.0,
                                            CGRectGetMidY(barFrame) - candSz.height * 0.5)
                 withAttributes:candAttrs];

            CGFloat sidePad = 6.0, hGap = 4.0, vGap = 10.0, keyH = 51.0;
            CGFloat sideW = 50.0;
            CGFloat t9W = (refW - 2.0 * sidePad - 2.0 * sideW - 4.0 * hGap) / 3.0;
            CGFloat y0 = 60.0;
            NSArray<NSArray<NSString *> *> *t9Labels = @[
                @[@"1", @"符号", @"2", @"ABC", @"3", @"DEF"],
                @[@"4", @"GHI", @"5", @"JKL", @"6", @"MNO"],
                @[@"7", @"PQRS", @"8", @"TUV", @"9", @"WXYZ"]
            ];
            NSArray<NSString *> *leftFn = @[@"分词", @"，", @"。"];
            NSArray<NSString *> *rightFn = @[@"⌫", @"？", @"！"];
            for (NSUInteger r = 0; r < 3; ++r) {
                CGFloat yr = y0 + r * (keyH + vGap);
                QPDrawMiniKeyboardKey(theme, CGRectMake(sidePad, yr, sideW, keyH), leftFn[r], YES, NO, NO);
                for (NSUInteger c = 0; c < 3; ++c) {
                    CGFloat xc = sidePad + sideW + hGap + c * (t9W + hGap);
                    QPDrawMiniT9Key(theme, CGRectMake(xc, yr, t9W, keyH),
                                    t9Labels[r][c * 2], t9Labels[r][c * 2 + 1]);
                }
                QPDrawMiniKeyboardKey(theme, CGRectMake(refW - sidePad - sideW, yr, sideW, keyH), rightFn[r], YES, NO, NO);
            }

            CGFloat y3 = y0 + 3.0 * (keyH + vGap);
            CGFloat modeW = 57.0, langW = 57.0, retW = 86.0;
            CGFloat curX = sidePad;
            QPDrawMiniKeyboardKey(theme, CGRectMake(curX, y3, modeW, keyH), @"123", YES, NO, NO);
            curX += modeW + hGap;
            CGFloat spaceW = refW - curX - (langW + hGap + retW + sidePad) - hGap;
            QPDrawMiniKeyboardKey(theme, CGRectMake(curX, y3, spaceW, keyH), @"选词", NO, YES, NO);
            curX += spaceW + hGap;
            QPDrawMiniKeyboardKey(theme, CGRectMake(curX, y3, langW, keyH), @"中/英", YES, NO, NO);
            curX += langW + hGap;
            QPDrawMiniKeyboardKey(theme, CGRectMake(curX, y3, refW - sidePad - curX, keyH), @"确认", NO, NO, YES);
        }];
    }
}

// Generates a crisp @3x scaled-down full-keyboard miniature preview (393x306 -> 92x71.5pt = 276x215px)
// matching the 4x2 card image aspect ratio so Q..P, '字在输入法', and '确认' show 100% intact with zero edge crop.
static UIImage *QPRenderMiniFullKeyboardPreview(NSString *identifier, BOOL dark) {
    @autoreleasepool {
        const CGFloat refW = 393.0;
        const CGFloat refH = 306.0;
        const CGFloat outW = 92.0;
        const CGFloat outH = 71.5;

        QPKeyboardTheme *theme = [QPKeyboardTheme themeWithIdentifier:identifier dark:dark];
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = 3.0;
        fmt.opaque = YES;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(outW, outH)
                                                                                   format:fmt];
        return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
            CGContextRef ctx = rctx.CGContext;
            CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
            CGContextScaleCTM(ctx, outW / refW, outH / refH);

            [theme.keyboardBackground setFill];
            CGContextFillRect(ctx, CGRectMake(0, 0, refW, refH));
            if (theme.backgroundImage) {
                CGSize imgSz = theme.backgroundImage.size;
                CGFloat sc = MAX(refW / MAX(1.0, imgSz.width), refH / MAX(1.0, imgSz.height));
                CGFloat dw = imgSz.width * sc;
                CGFloat dh = imgSz.height * sc;
                [theme.backgroundImage drawInRect:CGRectMake((refW - dw) * 0.5, (refH - dh) * 0.5, dw, dh)];
            }

            // Candidate bar
            CGRect barFrame = CGRectMake(8.0, 9.0, refW - 16.0, 40.0);
            if (theme.candidateImage) {
                [QPKeyboardTheme drawSliceImage:theme.candidateImage
                                         inRect:CGRectInset(barFrame, -1.0, -1.5)
                                      aspectFit:NO
                                    highlighted:NO
                                      lightTint:NO];
            } else {
                UIBezierPath *bp = [UIBezierPath bezierPathWithRoundedRect:barFrame cornerRadius:7.5];
                [theme.candidateCardColor setFill];
                [bp fill];
                [theme.candidateCardBorderColor setStroke];
                bp.lineWidth = 0.9;
                [bp stroke];
            }
            NSString *sample = @"字在输入法";
            NSDictionary *candAttrs = @{
                NSFontAttributeName: [theme fontOfSize:20.5 weight:UIFontWeightSemibold],
                NSForegroundColorAttributeName: theme.candidatePrimaryTextColor
            };
            CGSize candSz = [sample sizeWithAttributes:candAttrs];
            [sample drawAtPoint:CGPointMake(CGRectGetMinX(barFrame) + 14.0,
                                            CGRectGetMidY(barFrame) - candSz.height * 0.5)
                 withAttributes:candAttrs];

            // 4 full QWERTY key rows proportioned cleanly inside 393x306
            CGFloat sidePad = 8.0, hGap = 4.8, vGap = 12.0, keyH = 49.0;
            CGFloat unitW = (refW - 2.0 * sidePad - 9.0 * hGap) / 10.0;
            CGFloat y0 = 61.0;

            NSArray<NSString *> *r1 = @[@"Q",@"W",@"E",@"R",@"T",@"Y",@"U",@"I",@"O",@"P"];
            for (NSUInteger i = 0; i < r1.count; ++i) {
                CGRect kf = CGRectMake(sidePad + i * (unitW + hGap), y0, unitW, keyH);
                QPDrawMiniKeyboardKey(theme, kf, r1[i], NO, NO, NO);
            }

            NSArray<NSString *> *r2 = @[@"A",@"S",@"D",@"F",@"G",@"H",@"J",@"K",@"L"];
            CGFloat y1 = y0 + keyH + vGap;
            CGFloat r2Gap = hGap + 0.25;
            CGFloat r2W = r2.count * unitW + (r2.count - 1) * r2Gap;
            CGFloat r2X = (refW - r2W) * 0.5;
            for (NSUInteger i = 0; i < r2.count; ++i) {
                CGRect kf = CGRectMake(r2X + i * (unitW + r2Gap), y1, unitW, keyH);
                QPDrawMiniKeyboardKey(theme, kf, r2[i], NO, NO, NO);
            }

            NSArray<NSString *> *r3 = @[@"Z",@"X",@"C",@"V",@"B",@"N",@"M"];
            CGFloat y2 = y1 + keyH + vGap;
            CGFloat modW = round(refW * 0.1231);
            QPDrawMiniKeyboardKey(theme, CGRectMake(sidePad, y2, modW, keyH), @"分词", YES, NO, NO);
            CGFloat r3Gap = hGap + 0.5;
            CGFloat r3KeyW = unitW + 0.3;
            CGFloat r3W = r3.count * r3KeyW + (r3.count - 1) * r3Gap;
            CGFloat r3X = (refW - r3W) * 0.5;
            for (NSUInteger i = 0; i < r3.count; ++i) {
                CGRect kf = CGRectMake(r3X + i * (r3KeyW + r3Gap), y2, r3KeyW, keyH);
                QPDrawMiniKeyboardKey(theme, kf, r3[i], NO, NO, NO);
            }
            QPDrawMiniKeyboardKey(theme, CGRectMake(refW - sidePad - modW, y2, modW, keyH), @"⌫", YES, NO, NO);

            CGFloat y3 = y2 + keyH + vGap;
            CGFloat r4Gap = 5.5;
            CGFloat langW = round(refW * 0.1340);
            CGFloat retW = round(refW * 0.2270);
            CGFloat curX = sidePad;
            QPDrawMiniKeyboardKey(theme, CGRectMake(curX, y3, modW, keyH), @"123", YES, NO, NO);
            curX += modW + r4Gap;
            CGFloat spaceW = refW - curX - (langW + r4Gap + retW + sidePad) - r4Gap;
            QPDrawMiniKeyboardKey(theme, CGRectMake(curX, y3, spaceW, keyH), @"选词", NO, YES, NO);
            curX += spaceW + r4Gap;
            QPDrawMiniKeyboardKey(theme, CGRectMake(curX, y3, langW, keyH), @"中/英", YES, NO, NO);
            curX += langW + r4Gap;
            QPDrawMiniKeyboardKey(theme, CGRectMake(curX, y3, refW - sidePad - curX, keyH), @"确认", NO, NO, YES);
        }];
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
    [self applyLayoutModePreference];
    if (_themePickerView && !_themePickerView.hidden) {
        [self rebuildThemePickerCardsWithTheme:_keyGrid.theme];
    }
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
    _themePickerView = [[UIView alloc] initWithFrame:_keyGrid.frame];
    _themePickerView.opaque = NO;
    _themePickerView.accessibilityIdentifier = @"kbd_theme_picker";
    [_contentView addSubview:_themePickerView];

    _keyGrid.hidden = YES;
    _candidateBar.themePickerOpen = YES;
    [self rebuildThemePickerCardsWithTheme:_keyGrid.theme];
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

- (void)rebuildThemePickerCardsWithTheme:(QPKeyboardTheme *)theme {
    if (!_themePickerView) return;
    for (UIView *sub in _themePickerView.subviews) [sub removeFromSuperview];

    NSArray<NSString *> *ids = [QPKeyboardTheme availableThemeIdentifiers];
    NSString *activeID = QPSharedConfig.themeIdentifier;
    BOOL isT9Mode = (QPSharedConfig.keyboardLayoutMode == QPKeyboardLayout9Key);
    BOOL sysDark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark) ||
                   (self.textDocumentProxy.keyboardAppearance == UIKeyboardAppearanceDark);

    // Pre-render 7 compact @3x miniature thumbnails (~0.21 MiB each), then restore active theme cache.
    NSMutableArray<UIImage *> *thumbs = [NSMutableArray arrayWithCapacity:ids.count];
    for (NSString *tid in ids) {
        UIImage *img = isT9Mode ? QPRenderMiniT9KeyboardPreview(tid, sysDark)
                                : QPRenderMiniFullKeyboardPreview(tid, sysDark);
        [thumbs addObject:img ?: [UIImage new]];
    }
    [QPKeyboardTheme purgeMemoryCache];
    (void)[QPKeyboardTheme themeWithIdentifier:activeID dark:sysDark];

    UIColor *cardBg = theme.dark ? QPKbdSwatchHex(0x1E1E1E) : QPKbdSwatchHex(0xFFFFFF);
    UIColor *primaryCol = theme.dark ? QPKbdSwatchHex(0xF0F0F0) : QPKbdSwatchHex(0x181818);
    UIColor *secondaryCol = theme.dark ? QPKbdSwatchHex(0xA4A4A4) : QPKbdSwatchHex(0x5E5D5A);
    UIColor *activeBorder = theme.dark ? QPKbdSwatchHex(0xF2F2F2) : QPKbdSwatchHex(0x181818);
    UIColor *idleBorder = theme.dark ? [UIColor colorWithWhite:1.0 alpha:0.15]
                                     : [UIColor colorWithWhite:0.0 alpha:0.11];

    NSUInteger totalCells = ids.count + 1; // 7 themes + 1 "返回键盘" cell = compact 4x2 grid
    for (NSUInteger i = 0; i < totalCells; ++i) {
        UIControl *cell = [[UIControl alloc] initWithFrame:CGRectZero];
        cell.layer.cornerRadius = 9.0;
        cell.layer.cornerCurve = kCACornerCurveContinuous;
        cell.clipsToBounds = YES;

        if (i < ids.count) {
            NSString *tid = ids[i];
            BOOL isSelected = [tid isEqualToString:activeID];

            cell.backgroundColor = cardBg;
            cell.layer.borderWidth = isSelected ? 1.9 : 0.7;
            cell.layer.borderColor = (isSelected ? activeBorder : idleBorder).CGColor;
            cell.tag = (NSInteger)i;
            cell.isAccessibilityElement = YES;
            cell.accessibilityLabel = [QPKeyboardTheme displayNameForIdentifier:tid];
            cell.accessibilityIdentifier = [NSString stringWithFormat:@"in_kbd_theme_%@", tid];
            [cell addTarget:self action:@selector(onInKeyboardThemeCellTap:) forControlEvents:UIControlEventTouchUpInside];

            UIImageView *iv = [[UIImageView alloc] initWithImage:thumbs[i]];
            iv.tag = 10;
            iv.contentMode = UIViewContentModeScaleAspectFill;
            iv.layer.cornerRadius = 5.5;
            iv.layer.cornerCurve = kCACornerCurveContinuous;
            iv.layer.borderWidth = 0.4;
            iv.layer.borderColor = (theme.dark ? [UIColor colorWithWhite:1.0 alpha:0.10]
                                               : [UIColor colorWithWhite:0.0 alpha:0.08]).CGColor;
            iv.clipsToBounds = YES;
            iv.userInteractionEnabled = NO;
            [cell addSubview:iv];

            UILabel *titleLbl = [[UILabel alloc] initWithFrame:CGRectZero];
            titleLbl.tag = 14;
            titleLbl.text = [QPKeyboardTheme displayNameForIdentifier:tid];
            titleLbl.font = [UIFont systemFontOfSize:11.8 weight:isSelected ? UIFontWeightSemibold : UIFontWeightMedium];
            titleLbl.textColor = isSelected ? primaryCol : secondaryCol;
            titleLbl.textAlignment = NSTextAlignmentCenter;
            titleLbl.adjustsFontSizeToFitWidth = YES;
            titleLbl.minimumScaleFactor = 0.82;
            titleLbl.userInteractionEnabled = NO;
            [cell addSubview:titleLbl];
        } else {
            cell.backgroundColor = theme.isTextured
                                 ? [theme.systemKeyColor colorWithAlphaComponent:0.90]
                                 : theme.systemKeyColor;
            cell.layer.borderWidth = 0.7;
            cell.layer.borderColor = idleBorder.CGColor;
            cell.tag = -1;
            cell.isAccessibilityElement = YES;
            cell.accessibilityLabel = @"返回键盘";
            cell.accessibilityIdentifier = @"in_kbd_theme_close";
            [cell addTarget:self action:@selector(collapseThemePicker) forControlEvents:UIControlEventTouchUpInside];

            UILabel *backLbl = [[UILabel alloc] initWithFrame:CGRectZero];
            backLbl.tag = 14;
            backLbl.text = @"返回键盘";
            backLbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
            backLbl.textColor = theme.systemKeyTextColor;
            backLbl.textAlignment = NSTextAlignmentCenter;
            backLbl.userInteractionEnabled = NO;
            [cell addSubview:backLbl];
        }
        [_themePickerView addSubview:cell];
    }
    [self layoutThemePickerCards];
}

- (void)layoutThemePickerCards {
    if (!_themePickerView || !_themePickerView.subviews.count) return;
    CGFloat W = CGRectGetWidth(_themePickerView.bounds);
    CGFloat H = CGRectGetHeight(_themePickerView.bounds);
    if (W < 40.0 || H < 40.0) return;

    CGFloat padX = 8.0, padTop = 4.0, padBottom = 8.0, gapX = 7.0, gapY = 7.0;
    CGFloat cellW = floor((W - padX * 2.0 - gapX * 3.0) / 4.0);
    CGFloat cellH = floor((H - padTop - padBottom - gapY) / 2.0);

    NSArray<UIView *> *cells = _themePickerView.subviews;
    for (NSUInteger i = 0; i < cells.count; ++i) {
        UIView *cell = cells[i];
        NSUInteger row = i / 4;
        NSUInteger col = i % 4;
        CGFloat x = padX + col * (cellW + gapX);
        CGFloat y = padTop + row * (cellH + gapY);
        cell.frame = CGRectMake(x, y, cellW, cellH);

        UIView *iv = [cell viewWithTag:10];
        UILabel *titleLbl = (UILabel *)[cell viewWithTag:14];
        if (iv) {
            CGFloat inset = 4.5;
            CGFloat footerH = 24.0;
            CGFloat imgH = MAX(32.0, cellH - inset - footerH);
            iv.frame = CGRectMake(inset, inset, MAX(20.0, cellW - inset * 2.0), imgH);
            titleLbl.frame = CGRectMake(3.0, cellH - footerH, MAX(10.0, cellW - 6.0), footerH - 1.0);
        } else if (titleLbl) {
            titleLbl.frame = cell.bounds;
        }
    }
}

- (void)onInKeyboardThemeCellTap:(UIControl *)sender {
    NSArray<NSString *> *ids = [QPKeyboardTheme availableThemeIdentifiers];
    if (sender.tag < 0 || (NSUInteger)sender.tag >= ids.count) return;
    [self keyGridPlayFeedback:_keyGrid isModifier:YES];
    NSString *tid = ids[(NSUInteger)sender.tag];
    [self collapseThemePicker];
    QPSharedConfig.themeIdentifier = tid;
    [self updateThemeAndProxyTraits];
    [self refreshCandidateUI];
    [self showToast:[NSString stringWithFormat:@"已切换「%@」", [QPKeyboardTheme displayNameForIdentifier:tid]]];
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
        if (_hasMarkedText) [self deliverSessionToProxy];
        else [self refreshCandidateUI];
    }
}

- (void)onCandidateMenuForget {
    NSUInteger idx = _managedCandidateIndex;
    [self dismissCandidateActionMenu];
    if (idx >= _session.items.count || ![_session canManage:(NSInteger)idx]) return;
    NSString *word = _session.items[idx].text;
    if ([_session manage:(NSInteger)idx action:WordForget]) {
        [self showToast:[NSString stringWithFormat:@"已移除「%@」", word]];
        if (_hasMarkedText) [self deliverSessionToProxy];
        else [self refreshCandidateUI];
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
