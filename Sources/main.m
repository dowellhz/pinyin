#import <InputMethodKit/InputMethodKit.h>
#import "Client.h"
#import "Panel.h"
#import "InputModes.h"
#import "Install.h"
#import <Carbon/Carbon.h>
#import <mach/mach.h>

static Engine *engine;
static Panel *panel;
static SmartRanker *smart;
static LearnedWords *learning;
static InputModes *modes;
static QuickText *shortcuts;
static BOOL predictions;

static NSURL *vocabularyFile(void) {
    NSURL *dir=[NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                  inDomains:NSUserDomainMask].firstObject;
    return [dir URLByAppendingPathComponent:@"QingPin/vocabulary.tsv"];
}

static void modeTip(NSRect caret, BOOL hasCaret, BOOL useEnglish) {
    static NSPanel *tip;
    static NSUInteger stamp;
    if (!hasCaret || NSHeight(caret)<=0) caret.origin=NSEvent.mouseLocation;
    if (!tip) {
        tip=[[NSPanel alloc] initWithContentRect:NSMakeRect(0,0,44,34)
            styleMask:NSWindowStyleMaskBorderless|NSWindowStyleMaskNonactivatingPanel
            backing:NSBackingStoreBuffered defer:NO];
        tip.level=CGWindowLevelForKey(kCGPopUpMenuWindowLevelKey);
        tip.backgroundColor=NSColor.clearColor;
        tip.opaque=NO;
        tip.ignoresMouseEvents=YES;
        tip.hidesOnDeactivate=NO;
        tip.collectionBehavior=NSWindowCollectionBehaviorCanJoinAllSpaces|NSWindowCollectionBehaviorFullScreenAuxiliary;
        NSTextField *label=[NSTextField labelWithString:@""];
        label.frame=NSMakeRect(0,6,44,23);
        label.font=[NSFont systemFontOfSize:17 weight:NSFontWeightMedium];
        label.alignment=NSTextAlignmentCenter;
        label.textColor=[NSColor colorWithSRGBRed:0.12 green:0.37 blue:0.25 alpha:1];
        tip.contentView.wantsLayer=YES;
        tip.contentView.layer.cornerRadius=9;
        tip.contentView.layer.backgroundColor=[NSColor colorWithSRGBRed:.90 green:.97 blue:.93 alpha:1].CGColor;
        [tip.contentView addSubview:label];
    }
    [(NSTextField *)tip.contentView.subviews.firstObject setStringValue:useEnglish ? @"英" : @"中"];
    NSRect frame=NSMakeRect(NSMinX(caret),NSMinY(caret)-39,44,34);
    for (NSScreen *screen in NSScreen.screens)
        if (NSPointInRect(caret.origin,screen.frame)) frame=[tip constrainFrameRect:frame toScreen:screen];
    [tip setFrame:frame display:YES];
    [tip orderFrontRegardless];
    NSUInteger current=++stamp;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,540*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        if (current==stamp) [tip orderOut:nil];
    });
}

@interface QingInputController : IMKInputController
@end

#ifdef QINGPIN_TESTING
extern BOOL (*QPTestSecureInputHook)(void);
#endif

static BOOL controllerSecureInputActive(void) {
#ifdef QINGPIN_TESTING
    if (QPTestSecureInputHook) return QPTestSecureInputHook();
#endif
    return IsSecureEventInputEnabled();
}

static __weak QingInputController *owner;

static BOOL canStartCompositionEvent(NSEvent *event, BOOL useEnglish) {
    if (useEnglish || !event || event.type != NSEventTypeKeyDown) return NO;
    if (event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                               NSEventModifierFlagControl | NSEventModifierFlagCapsLock)) return NO;
    NSString *chars = event.characters;
    if (chars.length != 1) return NO;
    unichar c = [chars characterAtIndex:0];
    return c == ';' || (c >= 'a' && c <= 'z');
}

enum { NilFocusDisplacedCap = 8 };

@implementation QingInputController {
    Session *_session;
    ShiftTap *_shift;
    const void *_boundClientPtr;
    __weak id<IMKTextInput> _weakBoundClient;
    const void *_foreignMarkClientPtr;
    NSRange _foreignMarkRange;
    NSString *_foreignMarkClientID;
    NSTimeInterval _foreignMarkVerifiedTime;
    BOOL _foreignMarkNeedsReverify;
    const void *_nilFocusDisplaced[NilFocusDisplacedCap];
    NSUInteger _nilFocusDisplacedCount;
    BOOL _boundClientHadFocus;
    BOOL _deferredUnderNilFocus;
    NSRect _caret;
    BOOL _hasCaret;
    BOOL _handlingEvent;
    BOOL _hasIMKServer;
#ifdef QINGPIN_TESTING
    InputModes *_testModes;
    __weak id<IMKTextInput> _testClient;
    BOOL _headlessTest;
    BOOL _manualFocusOverride;
    BOOL _candidatesVisible;
    void (^_candidateClickHandler)(NSInteger index);
#endif
}

- (InputModes *)activeModes {
#ifdef QINGPIN_TESTING
    if (_testModes) return _testModes;
#endif
    return modes;
}

- (id<IMKTextInput>)currentClient {
#ifdef QINGPIN_TESTING
    if (_headlessTest) return _testClient;
#endif
    return self.client;
}

- (BOOL)isHeadlessTest {
#ifdef QINGPIN_TESTING
    return _headlessTest;
#else
    return NO;
#endif
}

- (void)clearNilFocusDisplaced {
    _nilFocusDisplacedCount = 0;
}

- (void)clearForeignMarkTracking {
    _foreignMarkClientPtr = NULL;
    _foreignMarkRange = NSMakeRange(NSNotFound, 0);
    _foreignMarkClientID = nil;
    _foreignMarkVerifiedTime = 0;
    _foreignMarkNeedsReverify = NO;
}

- (void)recordForeignMarkForClient:(const void *)ptr range:(NSRange)range clientID:(NSString *)clientID {
    _foreignMarkClientPtr = ptr;
    _foreignMarkRange = range;
    _foreignMarkClientID = [clientID copy];
    _foreignMarkVerifiedTime = NSProcessInfo.processInfo.systemUptime;
    _foreignMarkNeedsReverify = NO;
}

- (BOOL)foreignMarkVerificationStale {
    if (!_foreignMarkClientPtr) return NO;
    if (_foreignMarkNeedsReverify || _foreignMarkVerifiedTime <= 0) return YES;
    NSTimeInterval limit = _session.contextIdleTimeout > 0 ? _session.contextIdleTimeout : 15.0;
    return (NSProcessInfo.processInfo.systemUptime - _foreignMarkVerifiedTime) > limit;
}

- (void)recordNilFocusDisplaced:(const void *)ptr {
    if (!ptr) return;
    for (NSUInteger i = 0; i < _nilFocusDisplacedCount; ++i) {
        if (_nilFocusDisplaced[i] == ptr) return;
    }
    if (_nilFocusDisplacedCount < NilFocusDisplacedCap) {
        _nilFocusDisplaced[_nilFocusDisplacedCount++] = ptr;
    } else {
        memmove(_nilFocusDisplaced, _nilFocusDisplaced + 1, (NilFocusDisplacedCap - 1) * sizeof(const void *));
        _nilFocusDisplaced[NilFocusDisplacedCap - 1] = ptr;
    }
}

- (BOOL)isNilFocusDisplaced:(const void *)ptr {
    if (!ptr) return NO;
    for (NSUInteger i = 0; i < _nilFocusDisplacedCount; ++i) {
        if (_nilFocusDisplaced[i] == ptr) return YES;
    }
    return NO;
}

- (void)forgetNilFocusDisplaced:(const void *)ptr {
    if (!ptr) return;
    NSUInteger dst = 0;
    for (NSUInteger i = 0; i < _nilFocusDisplacedCount; ++i) {
        if (_nilFocusDisplaced[i] != ptr) {
            _nilFocusDisplaced[dst++] = _nilFocusDisplaced[i];
        }
    }
    _nilFocusDisplacedCount = dst;
}

- (id<IMKTextInput>)effectiveBoundClient {
    id<IMKTextInput> current = [self currentClient];
    if (!current && !_boundClientHadFocus) {
        current = _weakBoundClient;
    }
    return current;
}

- (void)configureSessionWithEngine:(Engine *)eng
                            ranker:(SmartRanker *)rk
                          learning:(LearnedWords *)lrn
                            client:(id)client {
    _session = [[Session alloc] initWithEngine:eng];
    _boundClientPtr = (__bridge const void *)client;
    _weakBoundClient = client;
    [self clearForeignMarkTracking];
    [self clearNilFocusDisplaced];
    _boundClientHadFocus = (client != nil && [self currentClient] == client);
    _deferredUnderNilFocus = NO;
    [_session activateForClient:client];
    if (!self.isHeadlessTest) {
        _session.onLimitReached = ^{ NSBeep(); };
    }
    _session.learning = lrn;
    _session.ranker = rk;
    __weak QingInputController *weakSelf = self;
    _session.refreshCandidates = ^(dispatch_block_t apply) {
        QingInputController *controller = weakSelf;
        if (!controller || controller != owner) return;
        Session *s = controller->_session;
        if (!s.clientActive || !s.raw.length) return;
        id<IMKTextInput> current = [controller effectiveBoundClient];
        if (!current || ![s isBoundToClient:current]) {
            if ([controller currentClient]) [controller hidePalettes];
            return;
        }
        BOOL visible = panel.isVisible;
#ifdef QINGPIN_TESTING
        if (controller->_headlessTest) visible = controller->_candidatesVisible;
#endif
        if (!visible || controller.activeModes.useEnglish ||
            controllerSecureInputActive() || (!controller.isHeadlessTest && NSEvent.pressedMouseButtons)) return;
        // Never issue out-of-band host IPC in lateRanking when focus has never been confirmed:
        // drop the late reorder while keeping the user's current preedit and candidates editable.
        if (![controller currentClient]) return;
        apply();
        // Never query IMKTextInput attributesForCharacterIndex: out-of-band after handleEvent: returned;
        // reuse the cached inline caret so lateRanking cannot collide with an incoming client keystroke RPC.
        [controller showCandidates:current queryCaret:NO];
    };
    _session.quickText = shortcuts;
    _shift = [ShiftTap new];
}

#ifdef QINGPIN_TESTING
- (Session *)session { return _session; }
- (BOOL)candidatesVisible { return _candidatesVisible; }
- (void (^)(NSInteger))candidateClickHandler { return _candidateClickHandler; }
- (void)setSimulatedFocusedClient:(id<IMKTextInput>)client {
    _manualFocusOverride = YES;
    _testClient = client;
}
- (instancetype)initForTestingWithEngine:(Engine *)testEngine
                                  ranker:(SmartRanker *)testRanker
                                learning:(LearnedWords *)testLearning
                                   modes:(InputModes *)testModes
                                  client:(id<IMKTextInput>)testClient {
    if ((self = [super init])) {
        _headlessTest = YES;
        _hasIMKServer = NO;
        _testModes = testModes ?: [[InputModes alloc] initWithDefaults:nil];
        _testClient = testClient;
        [self configureSessionWithEngine:testEngine ranker:testRanker learning:testLearning client:testClient];
    }
    return self;
}
#endif

- (id)initWithServer:(IMKServer *)server delegate:(id)delegate client:(id)client {
    if ((self = [super initWithServer:server delegate:delegate client:client])) {
        _hasIMKServer = (server != nil);
        [self configureSessionWithEngine:engine ranker:smart learning:learning client:client];
    }
    return self;
}

- (void)activateServer:(id)sender {
    if (_hasIMKServer) [super activateServer:sender];
#ifdef QINGPIN_TESTING
    if (_headlessTest) {
        _manualFocusOverride = NO;
        _testClient = sender;
    }
#endif
    _hasCaret = NO;
    const void *senderPtr = (__bridge const void *)sender;
    _boundClientPtr = senderPtr;
    _weakBoundClient = sender;
    if (_foreignMarkClientPtr == senderPtr) {
        _foreignMarkNeedsReverify = YES;
    } else {
        [self clearForeignMarkTracking];
    }
    [self clearNilFocusDisplaced];
    _boundClientHadFocus = (sender != nil && [self currentClient] == sender);
    _deferredUnderNilFocus = NO;
    if (owner == self) [self hidePalettes];
    [_session activateForClient:sender];
    [_shift cancel];
    if (!self.isHeadlessTest) {
        _session.application = NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier;
        _session.predictionsEnabled = predictions;
        [modes enter:_session.application];
        if (!modes.useEnglish) [smart warmUp];
    }
}
- (void)addOption:(NSString *)title menu:(NSMenu *)menu action:(SEL)action checked:(BOOL)value {
    NSMenuItem *item=[menu addItemWithTitle:title action:action keyEquivalent:@""];
    item.target=self;
    item.state=value ? NSControlStateValueOn : NSControlStateValueOff;
}
- (void)changeLanguageForClient:(id<IMKTextInput>)tipClient {
    NSRect savedCaret = _caret;
    BOOL hadCaret = _hasCaret;
    id<IMKTextInput> target = tipClient ?: [self currentClient];
    if (_session.raw.length || _session.inlinePrefix.length) {
        BOOL verifyMark = _deferredUnderNilFocus || ![self currentClient] || !_boundClientHadFocus;
        _deferredUnderNilFocus = NO;
        [_session finishIn:target secure:controllerSecureInputActive() verifyMark:verifyMark];
    }
    [_session resetContext];
    [_session breakPhrase];
    [self hidePalettes];
    InputModes *activeModes = self.activeModes;
    activeModes.useEnglish = !activeModes.useEnglish;
    if (!self.isHeadlessTest) {
        NSRect caret = hadCaret ? savedCaret : NSZeroRect;
        BOOL resolved = hadCaret;
        if (!resolved && tipClient) resolved = [_session queryCaretRect:&caret inClient:tipClient];
        modeTip(caret, resolved, activeModes.useEnglish);
    }
}
- (void)changeLanguage:(id)sender {
    (void)sender;
    // Menu item clicks run outside handleEvent:; position near mouse without out-of-band client IPC.
    [self changeLanguageForClient:nil];
}
- (void)toggleShift:(id)sender { (void)sender; self.activeModes.tapEnabled=!self.activeModes.tapEnabled; [_shift cancel]; }
- (void)toggleEnglish:(id)sender {
    (void)sender;
    engine.disableEnglish=!engine.disableEnglish;
    [NSUserDefaults.standardUserDefaults setBool:engine.disableEnglish forKey:@"DisableEnglish"];
}
- (void)toggleApps:(id)sender { (void)sender; self.activeModes.remember=!self.activeModes.remember; }
- (void)resetApps:(id)sender { (void)sender; [self.activeModes forget]; }
- (void)editPhrases:(id)sender { (void)sender; if (![shortcuts edit]) NSBeep(); }
- (void)togglePredictions:(id)sender {
    (void)sender;
    predictions=!predictions;
    [NSUserDefaults.standardUserDefaults setBool:predictions forKey:@"PredictNext"];
    _session.predictionsEnabled=predictions;
    if (_session.predicting) [self hidePalettes];
}
- (void)editVocabulary:(id)sender {
    (void)sender;
    NSFileManager *fm=NSFileManager.defaultManager;
    NSURL *file=vocabularyFile();
    if (![fm fileExistsAtPath:file.path]) {
        NSString *example=@"# 每行写词语、制表符和逐字拼音。去掉示例开头的 # 即可启用。保存后在字在菜单中点重新加载。\n#字在助手\tzi zai zhu shou\n";
        if (![fm createDirectoryAtURL:file.URLByDeletingLastPathComponent withIntermediateDirectories:YES
                            attributes:@{NSFilePosixPermissions:@0700} error:nil] ||
            ![[example dataUsingEncoding:NSUTF8StringEncoding] writeToURL:file
                        options:NSDataWritingWithoutOverwriting error:nil]) { NSBeep(); return; }
    }
    NSURL *editor=[NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.apple.TextEdit"];
    if (!editor) { NSBeep(); return; }
    [NSWorkspace.sharedWorkspace openURLs:@[file] withApplicationAtURL:editor
         configuration:NSWorkspaceOpenConfiguration.configuration completionHandler:nil];
}
- (void)reloadVocabulary:(id)sender {
    (void)sender;
    NSError *error=nil;
    if (![engine loadVocabulary:vocabularyFile() error:&error]) {
        NSBeep();
        NSAlert *alert=[NSAlert new];
        alert.messageText=@"未更新扩展词库";
        alert.informativeText=error.localizedDescription ?: @"请先编辑扩展词库。";
        // Avoid -[NSAlert runModal] inside an LSUIElement IMKServer process so a backgrounded
        // alert window can never trap the input method's main runloop.
        [alert layout];
        NSWindow *win = alert.window;
        win.level = NSFloatingWindowLevel;
        if (alert.buttons.firstObject) {
            alert.buttons.firstObject.target = win;
            alert.buttons.firstObject.action = @selector(close);
        }
        [win center];
        [win makeKeyAndOrderFront:nil];
    }
}
- (void)toggleHistory:(id)sender {
    (void)sender;
    shortcuts.historyEnabled=!shortcuts.historyEnabled;
    [NSUserDefaults.standardUserDefaults setBool:shortcuts.historyEnabled forKey:@"ClipboardHistory"];
    if ([_session.raw isEqual:@";jt"]) { [_session clear]; [_session deliverTo:[self currentClient]]; [self hidePalettes]; }
}
- (void)clearHistory:(id)sender {
    (void)sender;
    [shortcuts clearHistory];
    if ([_session.raw isEqual:@";jt"]) { [_session clear]; [_session deliverTo:[self currentClient]]; [self hidePalettes]; }
}
- (void)recoverBlockedInput:(id)sender {
    (void)sender;
    [self clearForeignMarkTracking];
    [self clearNilFocusDisplaced];
    _deferredUnderNilFocus = NO;
    [_session clearUnresolvedMark];
    [_session discardPendingChoices];
    [_session clear];
    [_session resetClientState];
    [_session purgeIdleState];
    [_shift cancel];
    [self hidePalettes];
}
- (NSMenu *)menu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"字在输入法"];
    if (_foreignMarkClientPtr != NULL || _deferredUnderNilFocus) {
        [menu addItemWithTitle:@"恢复当前窗口输入" action:@selector(recoverBlockedInput:) keyEquivalent:@""].target = self;
        [menu addItem:NSMenuItem.separatorItem];
    }
    [menu addItemWithTitle:modes.useEnglish ? @"切到中文" : @"切到英文" action:@selector(changeLanguage:) keyEquivalent:@""].target=self;
    [self addOption:@"轻点 Shift 切换中英文" menu:menu action:@selector(toggleShift:) checked:modes.tapEnabled];
    [self addOption:@"中文模式下推荐英文单词" menu:menu action:@selector(toggleEnglish:) checked:!engine.disableEnglish];
    [self addOption:@"按应用记住中英文" menu:menu action:@selector(toggleApps:) checked:modes.remember];
    if (modes.remember) [menu addItemWithTitle:@"忘记应用偏好" action:@selector(resetApps:) keyEquivalent:@""].target=self;
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"编辑常用短语…" action:@selector(editPhrases:) keyEquivalent:@""].target=self;
    [self addOption:@"剪贴板历史（内存中最近 12 条）" menu:menu action:@selector(toggleHistory:) checked:shortcuts.historyEnabled];
    if (shortcuts.historyEnabled) [menu addItemWithTitle:@"清空剪贴板历史" action:@selector(clearHistory:) keyEquivalent:@""].target=self;
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"编辑扩展词库…" action:@selector(editVocabulary:) keyEquivalent:@""].target=self;
    NSString *reload=[NSString stringWithFormat:@"重新加载扩展词库（%lu 条）",(unsigned long)engine.vocabularyCount];
    [menu addItemWithTitle:reload action:@selector(reloadVocabulary:) keyEquivalent:@""].target=self;
    [menu addItem:NSMenuItem.separatorItem];
    [self addOption:@"下一词联想（Tab 接受）" menu:menu action:@selector(togglePredictions:) checked:predictions];
    if (smart) [self addOption:@"智能选词" menu:menu action:@selector(toggleSmart:) checked:smart.enabled];
    NSMenuItem *corrections = [menu addItemWithTitle:@"拼音纠错" action:@selector(toggleCorrections:) keyEquivalent:@""];
    corrections.target = self;
    corrections.state = engine.disableCorrections ? NSControlStateValueOff : NSControlStateValueOn;
    NSMenuItem *toggle = [menu addItemWithTitle:learning.paused ? @"恢复本机学习" : @"暂停本机学习"
                                        action:@selector(toggleLearning:) keyEquivalent:@""];
    toggle.target = self;
    NSMenuItem *reset = [menu addItemWithTitle:@"清空个人词库" action:nil keyEquivalent:@""];
    NSMenu *confirmation = [[NSMenu alloc] initWithTitle:@"清空个人词库"];
    [confirmation addItemWithTitle:@"确认清空所有学习记录" action:@selector(resetLearning:) keyEquivalent:@""].target = self;
    reset.submenu = confirmation;
    return menu;
}
- (void)toggleSmart:(id)sender {
    (void)sender;
    if (_session.predicting) [self hidePalettes];
    smart.enabled=!smart.enabled;
    [_session resetContext];
    [NSUserDefaults.standardUserDefaults setBool:!smart.enabled forKey:@"DisableSmartRanking"];
}
- (void)toggleCorrections:(id)sender {
    (void)sender;
    engine.disableCorrections = !engine.disableCorrections;
    [NSUserDefaults.standardUserDefaults setBool:engine.disableCorrections forKey:@"DisableCorrections"];
}
- (void)toggleLearning:(id)sender {
    (void)sender;
    if (!learning) { NSBeep(); return; }
    if (_session.predicting) [self hidePalettes];
    learning.paused = !learning.paused;
    [NSUserDefaults.standardUserDefaults setBool:learning.paused forKey:@"PauseLearning"];
    [_session discardPendingChoices];
    [_session resetContext];
    [_session breakPhrase];
}
- (void)resetLearning:(id)sender {
    (void)sender;
    if (_session.predicting) [self hidePalettes];
    if (![learning erase]) NSBeep();
    [_session discardPendingChoices];
    [_session resetContext];
    [_session breakPhrase];
}
- (NSUInteger)recognizedEvents:(id)sender { (void)sender; return NSEventMaskKeyDown | NSEventMaskFlagsChanged; }
- (void)hidePalettes {
    [_session cancelRanking];
    [_session dismissPrediction];
    _hasCaret = NO;
#ifdef QINGPIN_TESTING
    _candidatesVisible = NO;
    _candidateClickHandler = nil;
#endif
    if (owner == self) {
        if (!self.isHeadlessTest) [panel orderOut:nil];
        owner = nil;
    }
    if (_hasIMKServer) [super hidePalettes];
}
typedef NS_ENUM(NSUInteger, QPDeferredOwnershipState) {
    QPDeferredOwnershipVerified = 0,
    QPDeferredOwnershipCleared,
    QPDeferredOwnershipPausePostBlur,
    QPDeferredOwnershipPauseContinuous,
    QPDeferredOwnershipBlocked
};

- (QPDeferredOwnershipState)verifyDeferredOwnershipForClient:(id<IMKTextInput>)client
                                                  generation:(NSUInteger)expectedGen
                                                     focused:(BOOL)focusedNow
                                                 wasPostBlur:(BOOL)wasPostBlur
                                         allowContinuousEdit:(BOOL)allowContinuousEdit
                                              orphanHostMark:(BOOL *)outOrphanMark {
    BOOL orphanMark = NO;
    BOOL foreignMark = NO;
    NSRange foreignRange = NSMakeRange(NSNotFound, 0);
    NSString *foreignClientID = nil;
    BOOL unverifiedMark = NO;
    QPMarkReconcileState markState = [_session reconcileDeferredMarkInClient:client
                                                           hasOrphanHostMark:&orphanMark
                                                          hasForeignHostMark:&foreignMark
                                                            foreignMarkRange:&foreignRange
                                                             foreignClientID:&foreignClientID
                                                       hasUnverifiedHostMark:&unverifiedMark];
    if (outOrphanMark) *outOrphanMark = orphanMark;
    if (markState == QPMarkReconcileAborted ||
        !_session.clientActive || _session.clientGeneration != expectedGen ||
        ![_session isBoundToClient:client]) {
        _deferredUnderNilFocus = NO;
        if (!_session.clientActive || [_session matchesBoundClient:client]) {
            [_session clear];
            [_session resetClientState];
        }
        [self hidePalettes];
        return QPDeferredOwnershipBlocked;
    }
    if (foreignMark) {
        _deferredUnderNilFocus = NO;
        [self recordForeignMarkForClient:(__bridge const void *)client range:foreignRange clientID:foreignClientID];
        [self clearNilFocusDisplaced];
        [self hidePalettes];
        return QPDeferredOwnershipBlocked;
    }
    if (markState == QPMarkReconcileUnknown) {
        if (focusedNow) _boundClientHadFocus = YES;
        if (unverifiedMark) {
            if (_boundClientHadFocus || wasPostBlur) {
                _deferredUnderNilFocus = YES;
            }
            [self hidePalettes];
            return QPDeferredOwnershipBlocked;
        }
        if (focusedNow && !wasPostBlur && !_session.markedClientRangeSupported) {
            _deferredUnderNilFocus = NO;
            return QPDeferredOwnershipVerified;
        }
        if (wasPostBlur || focusedNow || _session.markedClientRangeSupported || !allowContinuousEdit) {
            if (_boundClientHadFocus || wasPostBlur || focusedNow) {
                _deferredUnderNilFocus = YES;
            }
            return allowContinuousEdit ? QPDeferredOwnershipPausePostBlur : QPDeferredOwnershipBlocked;
        }
        _deferredUnderNilFocus = NO;
        return QPDeferredOwnershipPauseContinuous;
    }
    if (focusedNow) _boundClientHadFocus = YES;
    _deferredUnderNilFocus = NO;
    if (!_session.hasActiveComposition) {
        [self clearNilFocusDisplaced];
        [self hidePalettes];
        return QPDeferredOwnershipCleared;
    }
    return QPDeferredOwnershipVerified;
}

- (void)manageWord:(NSMenuItem *)sender {
    if (owner!=self || controllerSecureInputActive()) return;
    id<IMKTextInput> current = [self effectiveBoundClient];
    if (!current || ![_session isBoundToClient:current]) { [self hidePalettes]; return; }
    if (_deferredUnderNilFocus || ![self currentClient] || !_boundClientHadFocus) {
        BOOL orphanMark = NO;
        QPDeferredOwnershipState state = [self verifyDeferredOwnershipForClient:current
                                                                     generation:_session.clientGeneration
                                                                        focused:([self currentClient] == current)
                                                                    wasPostBlur:_deferredUnderNilFocus
                                                            allowContinuousEdit:NO
                                                                 orphanHostMark:&orphanMark];
        if (state == QPDeferredOwnershipCleared && orphanMark) {
            [_session retractOrphanMarkInClient:current];
        }
        if (state != QPDeferredOwnershipVerified) return;
    }
    NSUInteger index=[_session.items indexOfObjectIdenticalTo:sender.representedObject];
    if (index==NSNotFound || ![_session manage:index action:sender.tag]) { NSBeep(); return; }
    [self showCandidates:current queryCaret:NO];
}

- (NSMenu *)wordMenu:(NSInteger)index {
    [_session cancelRanking];
    id<IMKTextInput> current = [self effectiveBoundClient];
    if (owner!=self || controllerSecureInputActive() || !current ||
        ![_session isBoundToClient:current]) return nil;
    if (_deferredUnderNilFocus || ![self currentClient] || !_boundClientHadFocus) {
        BOOL orphanMark = NO;
        QPDeferredOwnershipState state = [self verifyDeferredOwnershipForClient:current
                                                                     generation:_session.clientGeneration
                                                                        focused:([self currentClient] == current)
                                                                    wasPostBlur:_deferredUnderNilFocus
                                                            allowContinuousEdit:NO
                                                                 orphanHostMark:&orphanMark];
        if (state == QPDeferredOwnershipCleared && orphanMark) {
            [_session retractOrphanMarkInClient:current];
        }
        if (state != QPDeferredOwnershipVerified) return nil;
    }
    if (![_session canManage:index]) return nil;
    NSMenu *menu=[NSMenu new];
    NSArray *titles=@[@"置顶", @"降低排序", @"恢复默认排序", @"删除这条学习记录"];
    WordPreference actions[]={WordPin,WordLower,WordDefault,WordForget};
    for (NSUInteger i=0;i<titles.count;i++) {
        NSMenuItem *entry=[menu addItemWithTitle:titles[i] action:@selector(manageWord:) keyEquivalent:@""];
        entry.target=self;
        entry.tag=actions[i];
        entry.representedObject=_session.items[index];
    }
    return menu;
}

- (void)purgeForSecureInput:(id<IMKTextInput>)client {
    [self clearForeignMarkTracking];
    [_shift cancel];
    [_session clearIfSecure:YES inClient:client];
    [self hidePalettes];
}

- (void)showCandidates:(id<IMKTextInput>)client queryCaret:(BOOL)allowQuery {
    if (controllerSecureInputActive()) {
        [self purgeForSecureInput:client];
        return;
    }
    if (!_session.clientActive || ![_session matchesBoundClient:client] ||
        !_session.items.count || (!client && !_hasCaret)) {
        [self hidePalettes];
        return;
    }
    const NSUInteger caretGen = _session.clientGeneration;
    if (allowQuery && !_hasCaret && client) {
        NSRect queried = NSZeroRect;
        if (![_session queryCaretRect:&queried inClient:client] ||
            !_session.clientActive || _session.clientGeneration != caretGen ||
            ![_session matchesBoundClient:client] || !_session.items.count) {
            if (!_session.clientActive || [_session matchesBoundClient:client]) {
                [_session clear];
                [_session resetClientState];
            }
            [self hidePalettes];
            return;
        }
        if (controllerSecureInputActive()) {
            [self purgeForSecureInput:client];
            return;
        }
        _caret = queried;
        _hasCaret = NSHeight(_caret) > 0;
    }
    NSRect caret = _hasCaret ? _caret : NSZeroRect;
    if (owner != self) [owner hidePalettes];
    owner = self;
    __weak QingInputController *weakSelf = self;
    void (^onClick)(NSInteger) = ^(NSInteger index) {
        QingInputController *controller = weakSelf;
        if (!controller || owner != controller) return;
        Session *s = controller->_session;
        if (!s.clientActive) { [controller hidePalettes]; return; }
        id<IMKTextInput> clickClient = [controller effectiveBoundClient];
        if (controllerSecureInputActive()) {
            controller->_deferredUnderNilFocus = NO;
            [controller clearNilFocusDisplaced];
            [controller purgeForSecureInput:[controller currentClient]];
            return;
        }
        // When `currentClient` is unavailable after focus was previously confirmed (`_boundClientHadFocus`),
        // defer panel selection AND arm `_deferredUnderNilFocus` just like keyboard Space/digit; when newly
        // bound under transient nil focus (`!_boundClientHadFocus`), verify the mark is still owned before acting.
        if (!clickClient || ![s isBoundToClient:clickClient]) {
            if (!clickClient && controller->_boundClientHadFocus && s.clientActive && s.hasActiveComposition) {
                controller->_deferredUnderNilFocus = YES;
            }
            if (!s.clientActive) {
                [s discardPendingChoices];
                [s clear];
                [s resetClientState];
            }
            [controller hidePalettes];
            return;
        }
        const NSUInteger clickGen = s.clientGeneration;
        const BOOL wasPostBlur = controller->_deferredUnderNilFocus;
        BOOL focusedNow = ([controller currentClient] == clickClient);
        BOOL needClickReconcile = wasPostBlur || !focusedNow || !controller->_boundClientHadFocus;
        if (needClickReconcile && s.hasActiveComposition) {
            BOOL orphanHostMark = NO;
            QPDeferredOwnershipState state = [controller verifyDeferredOwnershipForClient:clickClient
                                                                               generation:clickGen
                                                                                  focused:focusedNow
                                                                              wasPostBlur:wasPostBlur
                                                                      allowContinuousEdit:NO
                                                                           orphanHostMark:&orphanHostMark];
            if (state == QPDeferredOwnershipCleared && orphanHostMark) {
                [s retractOrphanMarkInClient:clickClient];
            }
            if (state != QPDeferredOwnershipVerified) return;
        } else if (focusedNow) {
            controller->_boundClientHadFocus = YES;
            controller->_deferredUnderNilFocus = NO;
        }
        if (s.predicting) {
            [s prepareContextIn:clickClient];
            if (!s.clientActive || s.clientGeneration != clickGen ||
                ![s matchesBoundClient:clickClient] || !s.predicting) {
                [controller hidePalettes];
                return;
            }
        }
        BOOL finished = NO;
        if (index == PreviousPage || index == NextPage) {
            [s turnPage:index == PreviousPage ? -1 : 1];
        } else if (![s choose:s.pageStart + index]) {
            return;
        } else {
            if (![s deliverTo:clickClient] || !s.clientActive ||
                s.clientGeneration != clickGen || ![s matchesBoundClient:clickClient]) {
                if (!s.clientActive || [s matchesBoundClient:clickClient]) {
                    [s clear];
                    [s resetClientState];
                }
                [controller hidePalettes];
                return;
            }
            finished = !s.clientMarked;
        }
        if (finished) controller->_hasCaret = NO;
        [controller showCandidates:clickClient queryCaret:finished];
    };
#ifdef QINGPIN_TESTING
    if (_headlessTest) {
        _candidatesVisible = YES;
        _candidateClickHandler = [onClick copy];
    } else
#endif
    {
        if (!panel) panel = [Panel new];
        [panel show:_session near:caret onClick:onClick];
    }
    if (_session.predicting) {
        Candidate *hint=_session.items.firstObject;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,3*NSEC_PER_SEC),dispatch_get_main_queue(),^{
            QingInputController *controller=weakSelf;
            if (controller && owner==controller && controller->_session.items.firstObject==hint)
                [controller hidePalettes];
        });
    } else if (!self.isHeadlessTest) {
        CandidateStrip *strip=(CandidateStrip *)panel.contentView;
        strip.candidateMenu=^NSMenu *(NSInteger index) {
            QingInputController *controller=weakSelf;
            return controller ? [controller wordMenu:controller->_session.pageStart+index] : nil;
        };
    }
}

- (BOOL)handleEvent:(NSEvent *)event client:(id)sender {
    if (!sender || _handlingEvent || _session.deliveringClient) return NO;
    id<IMKTextInput> focused = [self currentClient];
    const void *senderPtr = (__bridge const void *)sender;
    if (focused && (__bridge const void *)focused != senderPtr) {
        // Host focus has already moved away from `sender` (even when `_session` was still
        // bound to `sender` and no activateServer: arrived yet): drop stale events from `sender`
        // so it cannot commit residual candidates, learn, or flip language mode.
        return NO;
    }
    BOOL needDeferredReconcile = NO;
    BOOL wasPostBlurReconcile = NO;
    if ([_session isBoundToClient:sender]) {
        if (focused) {
            BOOL firstFocusConfirm = !_boundClientHadFocus;
            _boundClientHadFocus = YES;
            if (_deferredUnderNilFocus || firstFocusConfirm) {
                wasPostBlurReconcile = _deferredUnderNilFocus;
                needDeferredReconcile = _session.hasActiveComposition;
                if (!needDeferredReconcile) _deferredUnderNilFocus = NO;
            }
        } else if (_boundClientHadFocus) {
            // Client reference is currently unavailable (`currentClient == nil`) after having reported
            // focus earlier: defer key handling while unavailable so keys do not commit into an
            // unfocused editor, and immediately purge local state if Secure Event Input turned on.
            if (controllerSecureInputActive()) {
                [self clearForeignMarkTracking];
                [_shift cancel];
                [_session clearUnresolvedMark];
                [_session discardPendingChoices];
                [_session clear];
                [_session resetClientState];
                [_session purgeIdleState];
                _deferredUnderNilFocus = NO;
                [self clearNilFocusDisplaced];
            } else {
                _deferredUnderNilFocus = YES;
                if (_foreignMarkClientPtr == senderPtr) _foreignMarkNeedsReverify = YES;
            }
            [self hidePalettes];
            return NO;
        } else {
            wasPostBlurReconcile = _deferredUnderNilFocus;
            needDeferredReconcile = _session.hasActiveComposition;
        }
    } else {
        if (event.type == NSEventTypeFlagsChanged) return NO;
        if (!focused) {
            if (!canStartCompositionEvent(event, self.activeModes.useEnglish)) return NO;
            if (_session.clientActive && _session.hasActiveComposition &&
                [self isNilFocusDisplaced:senderPtr]) {
                return NO;
            }
        }
    }
    _handlingEvent = YES;
    if (![_session isBoundToClient:sender]) {
        if (_boundClientPtr && _boundClientPtr != senderPtr) {
            [self recordNilFocusDisplaced:_boundClientPtr];
        }
        [self forgetNilFocusDisplaced:senderPtr];
        if (_foreignMarkClientPtr != senderPtr) [self clearForeignMarkTracking];
        _boundClientHadFocus = (focused != nil);
        _deferredUnderNilFocus = NO;
        _boundClientPtr = senderPtr;
        _weakBoundClient = sender;
        [_session activateForClient:sender];
#ifdef QINGPIN_TESTING
        if (_headlessTest && !_manualFocusOverride) _testClient = sender;
#endif
        _hasCaret = NO;
        [_shift cancel];
        [self hidePalettes];
    }
    const NSUInteger eventGen = _session.clientGeneration;
    @try {
        if (controllerSecureInputActive()) {
            [self purgeForSecureInput:sender];
            return NO;
        }
        if (_foreignMarkClientPtr == senderPtr && !_session.hasActiveComposition) {
            if (event.type == NSEventTypeFlagsChanged) {
                InputModes *fModes = self.activeModes;
                if (fModes.tapEnabled && [_shift flags:event.modifierFlags key:event.keyCode at:event.timestamp]) {
                    [self changeLanguageForClient:sender];
                }
                return NO;
            }
            if (!focused) {
                _foreignMarkNeedsReverify = YES;
                [self hidePalettes];
                return NO;
            }
            BOOL staleBeforeCheck = [self foreignMarkVerificationStale];
            (void)staleBeforeCheck;
            NSString *prevClientID = _foreignMarkClientID;
            NSString *updatedClientID = prevClientID;
            QPMarkReconcileState fState = [_session inspectForeignHostMarkInClient:sender
                                                                         lastRange:&_foreignMarkRange
                                                              lastClientIdentifier:&updatedClientID];
            _foreignMarkClientID = updatedClientID;
            if (fState == QPMarkReconcileIntact) {
                _foreignMarkVerifiedTime = NSProcessInfo.processInfo.systemUptime;
                _foreignMarkNeedsReverify = NO;
                [self hidePalettes];
                return NO;
            }
            if (fState == QPMarkReconcileUnknown) {
                // Timeout or re-activation triggers fresh re-verification on subsequent events,
                // NEVER automatic overwrite while the host mark state remains unverifiable.
                _foreignMarkNeedsReverify = YES;
                [self hidePalettes];
                return NO;
            }
            if (fState == QPMarkReconcileAborted || controllerSecureInputActive() ||
                !_session.clientActive || _session.clientGeneration != eventGen ||
                ![_session isBoundToClient:sender]) {
                if (controllerSecureInputActive()) {
                    [self clearForeignMarkTracking];
                    [_shift cancel];
                }
                [self hidePalettes];
                return NO;
            }
            [self clearForeignMarkTracking];
        }
        BOOL orphanHostMark = NO;
        BOOL markUnconfirmed = NO;
        BOOL unconfirmedContinuousTyping = NO;
        if (!_session.hasActiveComposition && [_session hasUnresolvedMarkForClient:sender]) {
            BOOL uOrphan = NO;
            BOOL uForeign = NO;
            NSRange uForeignRange = NSMakeRange(NSNotFound, 0);
            NSString *uForeignClientID = nil;
            BOOL uUnverified = NO;
            QPMarkReconcileState uState = [_session reconcileUnresolvedMarkInClient:sender
                                                                  hasOrphanHostMark:&uOrphan
                                                                 hasForeignHostMark:&uForeign
                                                                   foreignMarkRange:&uForeignRange
                                                                    foreignClientID:&uForeignClientID
                                                              hasUnverifiedHostMark:&uUnverified];
            if (uState == QPMarkReconcileAborted ||
                !_session.clientActive || _session.clientGeneration != eventGen ||
                ![_session isBoundToClient:sender]) {
                [self hidePalettes];
                return NO;
            }
            if (uForeign) {
                [self recordForeignMarkForClient:senderPtr range:uForeignRange clientID:uForeignClientID];
                [self hidePalettes];
                return NO;
            }
            if (uState == QPMarkReconcileUnknown && uUnverified) {
                return NO;
            }
            if (uState == QPMarkReconcileIntact ||
                (uState == QPMarkReconcileGone && uOrphan) ||
                (uState == QPMarkReconcileUnknown && !uUnverified)) {
                if (event.type == NSEventTypeKeyDown &&
                    !(event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                                             NSEventModifierFlagControl | NSEventModifierFlagCapsLock)) &&
                    (event.keyCode == kVK_Escape || event.keyCode == kVK_Delete)) {
                    [_shift cancel];
                    [_session retractOrphanMarkInClient:sender];
                    [self hidePalettes];
                    return YES;
                }
                orphanHostMark = YES;
            }
        }
        if (needDeferredReconcile) {
            QPDeferredOwnershipState state = [self verifyDeferredOwnershipForClient:sender
                                                                         generation:eventGen
                                                                            focused:(focused != nil)
                                                                        wasPostBlur:wasPostBlurReconcile
                                                                allowContinuousEdit:YES
                                                                     orphanHostMark:&orphanHostMark];
            if (state == QPDeferredOwnershipBlocked) {
                return NO;
            }
            if (state == QPDeferredOwnershipPausePostBlur) {
                markUnconfirmed = YES;
            } else if (state == QPDeferredOwnershipPauseContinuous) {
                unconfirmedContinuousTyping = YES;
            }
        }
        InputModes *activeModes = self.activeModes;
        if (event.type==NSEventTypeFlagsChanged) {
            if (!markUnconfirmed && !unconfirmedContinuousTyping && activeModes.tapEnabled &&
                [_shift flags:event.modifierFlags key:event.keyCode at:event.timestamp] &&
                !_session.raw.length && !_session.inlinePrefix.length) [self changeLanguageForClient:sender];
            return NO;
        }
        [_shift cancel];
        if (event.type != NSEventTypeKeyDown) {
            return NO;
        }
        NSUInteger key = event.keyCode;
        NSEventModifierFlags flags = event.modifierFlags;
        BOOL hasCmdOptCtrl = (flags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                                       NSEventModifierFlagControl)) != 0;
        if (activeModes.useEnglish) {
            if (orphanHostMark && !hasCmdOptCtrl) [_session retractOrphanMarkInClient:sender];
            else if (!markUnconfirmed && !unconfirmedContinuousTyping &&
                     (_session.raw.length || _session.inlinePrefix.length)) [self commitComposition:sender];
            return NO;
        }
        if (markUnconfirmed) {
            if (flags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                         NSEventModifierFlagControl | NSEventModifierFlagCapsLock)) {
                return NO;
            }
            if (key == kVK_Escape || key == kVK_Delete) {
                [_session discardPendingChoices];
                _session.inlinePrefix = nil;
                [_session clear];
                _deferredUnderNilFocus = NO;
                [_session deliverTo:sender];
                _hasCaret = NO;
                [self clearNilFocusDisplaced];
                [self hidePalettes];
                return YES;
            }
            NSString *chars = event.characters;
            unichar ch = (chars.length == 1) ? [chars characterAtIndex:0] : 0;
            if (ch >= 'a' && ch <= 'z') {
                [_session discardPendingChoices];
                [_session clear];
                [_session resetClientState];
                [_session purgeIdleState];
                _deferredUnderNilFocus = NO;
                markUnconfirmed = NO;
                _hasCaret = NO;
            } else {
                BOOL wouldCommit = (ch == ' ') || (ch >= '1' && ch <= '0' + PageSize) ||
                                   (key == kVK_Return) || (key == kVK_ANSI_KeypadEnter) || (key == kVK_Tab) ||
                                   (ch && [@",.? !:;()[]<>\\" rangeOfString:chars].location != NSNotFound);
                if (wouldCommit) {
                    if (_session.items.count) [self showCandidates:sender queryCaret:NO];
                    return YES;
                }
                return NO;
            }
        } else if (unconfirmedContinuousTyping) {
            if (flags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                         NSEventModifierFlagControl | NSEventModifierFlagCapsLock)) {
                return NO;
            }
            if (key == kVK_Delete && _session.inlinePrefix.length > 0 && _session.raw.length <= 1) {
                [_session discardPendingChoices];
                _session.inlinePrefix = nil;
                [_session clear];
                [_session deliverTo:sender];
                _hasCaret = NO;
                [self hidePalettes];
                return YES;
            }
            NSString *chars = event.characters;
            unichar ch = (chars.length == 1) ? [chars characterAtIndex:0] : 0;
            BOOL wouldCommit = (ch == ' ') || (ch >= '1' && ch <= '0' + PageSize) ||
                               (key == kVK_Return) || (key == kVK_ANSI_KeypadEnter) ||
                               (key == kVK_Tab && _session.predicting) ||
                               (ch && [@",.? !:;()[]<>\\" rangeOfString:chars].location != NSNotFound);
            if (wouldCommit) {
                if (_session.items.count) [self showCandidates:sender queryCaret:NO];
                return YES;
            }
        }
        _session.commitPaused = (markUnconfirmed || unconfirmedContinuousTyping);
        BOOL hadPrediction=_session.predicting;
        if (!self.isHeadlessTest) _session.predictionsEnabled=predictions;
        [_session prepareContextIn:sender];
        if (!_session.clientActive || _session.clientGeneration != eventGen ||
            ![_session isBoundToClient:sender]) {
            if (!_session.clientActive || [_session matchesBoundClient:sender]) {
                [_session clear];
                [_session resetClientState];
            }
            [self hidePalettes];
            return NO;
        }
        if (![_session key:key characters:event.characters flags:flags]) {
            if (orphanHostMark && !hasCmdOptCtrl) [_session retractOrphanMarkInClient:sender];
            if (hadPrediction) [self hidePalettes];
            [_session resetContext];
            return NO;
        }
        if (![_session deliverTo:sender] || !_session.clientActive ||
            _session.clientGeneration != eventGen || ![_session isBoundToClient:sender]) {
            if (!_session.clientActive || [_session matchesBoundClient:sender]) {
                [_session clear];
                [_session resetClientState];
            }
            [self hidePalettes];
            return YES;
        }
        if (!_session.clientMarked) _hasCaret = NO;
        if (!_session.hasActiveComposition) [self clearNilFocusDisplaced];
        [self showCandidates:sender queryCaret:YES];
        return YES;
    } @finally {
        _session.commitPaused = NO;
        _handlingEvent = NO;
    }
}
- (void)commitComposition:(id)sender {
    if (_session.deliveringClient) return;
    if (sender && _session.clientActive && ![_session matchesBoundClient:sender]) return;
    if (sender && !_session.clientActive && [_session isRetiredClient:sender]) return;
    id<IMKTextInput> target = sender ?: [self currentClient];
    if (target && ![_session matchesBoundClient:target]) return;
    if (target && _foreignMarkClientPtr == (__bridge const void *)target && !_session.hasActiveComposition) {
        [self clearForeignMarkTracking];
        [self hidePalettes];
        return;
    }
    BOOL verifyMark = _deferredUnderNilFocus || ![self currentClient] || !_boundClientHadFocus;
    _deferredUnderNilFocus = NO;
    [self clearNilFocusDisplaced];
    [self hidePalettes];
    [_session finishIn:target secure:controllerSecureInputActive() verifyMark:verifyMark];
}
- (void)deactivateServer:(id)sender {
    if (sender && _session.clientActive && ![_session matchesBoundClient:sender]) return;
    if (sender && !_session.clientActive) return;
    id<IMKTextInput> target = sender ?: [self currentClient];
    BOOL ownsTarget = target && [_session matchesBoundClient:target];
    BOOL verifyMark = _deferredUnderNilFocus || ![self currentClient] || !_boundClientHadFocus;
#ifdef QINGPIN_TESTING
    if (_headlessTest) {
        _manualFocusOverride = NO;
        _testClient = nil;
    }
#endif
    [_shift cancel];
    _boundClientPtr = NULL;
    _weakBoundClient = nil;
    [self clearForeignMarkTracking];
    _boundClientHadFocus = NO;
    _deferredUnderNilFocus = NO;
    [self clearNilFocusDisplaced];
    [_session invalidateClientSession];
    if (!_session.deliveringClient && !_handlingEvent) {
        [self hidePalettes];
        if (ownsTarget) {
            [_session finishIn:target secure:controllerSecureInputActive() verifyMark:verifyMark];
        } else {
            [_session discardPendingChoices];
            [_session clear];
            [_session resetClientState];
            [_session purgeIdleState];
        }
    } else {
        [self hidePalettes];
    }
    if (_hasIMKServer) [super deactivateServer:sender];
}
- (void)inputControllerWillClose {
#ifdef QINGPIN_TESTING
    if (_headlessTest) {
        _manualFocusOverride = NO;
        _testClient = nil;
    }
#endif
    _boundClientPtr = NULL;
    _weakBoundClient = nil;
    [self clearForeignMarkTracking];
    _boundClientHadFocus = NO;
    _deferredUnderNilFocus = NO;
    [self clearNilFocusDisplaced];
    [_shift cancel];
    [_session clearUnresolvedMark];
    [_session invalidateClientSession];
    if (!_session.deliveringClient && !_handlingEvent) {
        [_session discardPendingChoices];
        [_session clear];
        [_session resetClientState];
        [_session purgeIdleState];
    }
    [self hidePalettes];
    if (_hasIMKServer) [super inputControllerWillClose];
}
@end

#ifndef QINGPIN_NO_MAIN
static void measure(const char *phase) {
    struct task_vm_info info;
    mach_msg_type_number_t size = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &size) == KERN_SUCCESS)
        printf("%s phys_footprint %.2f MiB, resident %.2f MiB\n", phase,
               info.phys_footprint/1048576., info.resident_size/1048576.);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSBundle *bundle = NSBundle.mainBundle;
        BOOL check = argc == 2 && !strcmp(argv[1], "--check");
        if (!check && !QingPinInInputMethods(bundle.bundleURL))
            return RunQingPinInstaller(bundle.bundleURL);
        NSString *path = [bundle pathForResource:@"words" ofType:@"bin"];
        if (!path) return 1;
        engine = [[Engine alloc] initWithPath:path];
        if (!engine) return 1;
        NSString *name = [bundle objectForInfoDictionaryKey:@"InputMethodConnectionName"];
        if (check) {
            if (!name.length || NSClassFromString([bundle objectForInfoDictionaryKey:@"InputMethodServerControllerClass"]) != QingInputController.class) return 2;
            Session *session = [[Session alloc] initWithEngine:engine];
            for (NSString *key in @[@"n", @"h", @"s", @"j", @" "])
                [session key:0 characters:key flags:0];
            if (![session.commit isEqual:@"你好世界"] || session.raw.length) return 3;
            puts("Bundle, controller, dictionary and composition OK");
            measure("headless");
            uint32_t displays = 0;
            if (CGGetActiveDisplayList(0, NULL, &displays) != kCGErrorSuccess || !displays) {
                puts("SKIP InputMethodKit server and panel: no active display");
                return 0;
            }
            name = [name stringByAppendingString:@"_Check"];
        }
        if (!check) {
            engine.disableEnglish=[NSUserDefaults.standardUserDefaults boolForKey:@"DisableEnglish"];
            engine.disableCorrections = [NSUserDefaults.standardUserDefaults boolForKey:@"DisableCorrections"];
            smart=[[SmartRanker alloc] initWithContents:[bundle.bundlePath stringByAppendingPathComponent:@"Contents"]];
            smart.enabled=![NSUserDefaults.standardUserDefaults boolForKey:@"DisableSmartRanking"];
            predictions=[NSUserDefaults.standardUserDefaults boolForKey:@"PredictNext"];
            if ([NSFileManager.defaultManager fileExistsAtPath:vocabularyFile().path])
                [engine loadVocabulary:vocabularyFile() error:nil];
            learning = [LearnedWords localStore];
            learning.paused = [NSUserDefaults.standardUserDefaults boolForKey:@"PauseLearning"];
        }
        [NSApplication sharedApplication];
        // The legacy IMK backend also derives a connection name from the bundle ID.
        NSString *identifier=check ? [bundle.bundleIdentifier stringByAppendingString:@".check"] : bundle.bundleIdentifier;
        __attribute__((objc_precise_lifetime)) IMKServer *server =
            [[IMKServer alloc] initWithName:name bundleIdentifier:identifier];
        if (!server) return 2;
        if (check) {
            [NSApp finishLaunching];
            measure("server");
            if (!NSScreen.mainScreen) return 77;
            @autoreleasepool {
                Session *s = [[Session alloc] initWithEngine:engine];
                for (NSString *input in @[@"nihaoshijie", @"zhongguo", @"woshizhongguoren", @"pinyinshurufa"]) {
                    [s clear];
                    for (NSUInteger i = 0; i < input.length; ++i)
                        [s key:0 characters:[input substringWithRange:NSMakeRange(i,1)] flags:0];
                }
                if (![s.items.firstObject.text isEqual:@"拼音输入法"]) return 3;
                panel = [Panel new];
                [panel show:s near:NSMakeRect(100,200,1,20) onClick:nil];
                [panel display];
                BOOL visible=NO;
                for (int attempt=0; attempt<20 && !visible; ++attempt) {
                    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.025]];
                    [NSApp updateWindows];
                    NSArray<NSDictionary *> *info=CFBridgingRelease(CGWindowListCopyWindowInfo(
                        kCGWindowListOptionOnScreenOnly,kCGNullWindowID));
                    for (NSDictionary *window in info) {
                        if ([window[(__bridge NSString *)kCGWindowNumber] integerValue]==panel.windowNumber) {
                            visible=YES;
                            break;
                        }
                    }
                }
                [panel orderOut:nil];
                if (!visible) { fputs("Candidate window hidden\n",stderr); return 4; }
                puts("Candidate window visible");
            }
            measure("after panel");
            return 0;
        }
        shortcuts=[QuickText new];
        shortcuts.historyEnabled=[NSUserDefaults.standardUserDefaults boolForKey:@"ClipboardHistory"];
        modes=[[InputModes alloc] initWithDefaults:NSUserDefaults.standardUserDefaults];
        [modes enter:NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier];
        ObserveInputApps(modes);
        [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationWillTerminateNotification
            object:NSApp queue:nil usingBlock:^(__unused NSNotification *note) {
                [smart shutdown];
            }];
        [NSApp run];
        [smart shutdown];
    }
    return 0;
}
#endif
