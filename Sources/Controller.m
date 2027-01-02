#import "Controller.h"
#import "Settings.h"
#import <Carbon/Carbon.h>
#import "InputProbe.h"

enum { QPAddWord = -11, QPAddPhrase = -12 };

static Engine *gEngine;
static Panel *gPanel;
static SmartRanker *gSmart;
static LearnedWords *gLearning;
static InputModes *gModes;
static QuickText *gShortcuts;
static BOOL gPredictions;
enum { QPFirstPunctuationTag = QPLanguageEnglish + 1 };
static __weak QingInputController *gOwner;

NSURL *QPVocabularyFileURL(void) {
    NSURL *dir = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                      inDomains:NSUserDomainMask].firstObject;
    return [dir URLByAppendingPathComponent:@"QingPin/vocabulary.tsv"];
}

static void showModeTip(NSRect caret, BOOL hasCaret, NSString *title) {
    static NSPanel *tip;
    static NSUInteger stamp;
    if (!hasCaret || NSHeight(caret) <= 0) caret.origin = NSEvent.mouseLocation;
    if (!tip) {
        tip = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 44, 34)
                                         styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                           backing:NSBackingStoreBuffered
                                             defer:NO];
        tip.level = CGWindowLevelForKey(kCGPopUpMenuWindowLevelKey);
        tip.backgroundColor = NSColor.clearColor;
        tip.opaque = NO;
        tip.ignoresMouseEvents = YES;
        tip.hidesOnDeactivate = NO;
        tip.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
        NSTextField *label = [NSTextField labelWithString:@""];
        label.frame = NSMakeRect(0, 6, 44, 23);
        label.font = [NSFont systemFontOfSize:17 weight:NSFontWeightMedium];
        label.alignment = NSTextAlignmentCenter;
        label.textColor = [NSColor colorWithSRGBRed:0.12 green:0.37 blue:0.25 alpha:1];
        tip.contentView.wantsLayer = YES;
        tip.contentView.layer.cornerRadius = 9;
        tip.contentView.layer.backgroundColor = [NSColor colorWithSRGBRed:0.90 green:0.97 blue:0.93 alpha:1].CGColor;
        [tip.contentView addSubview:label];
    }
    NSTextField *label = (NSTextField *)tip.contentView.subviews.firstObject;
    label.stringValue = title;
    CGFloat width = MAX(44,ceil(label.intrinsicContentSize.width)+22);
    label.frame = NSMakeRect(0,6,width,23);
    NSRect frame = NSMakeRect(NSMinX(caret), NSMinY(caret) - 39, width, 34);
    for (NSScreen *screen in NSScreen.screens) {
        if (NSPointInRect(caret.origin, screen.frame)) frame = [tip constrainFrameRect:frame toScreen:screen];
    }
    [tip setFrame:frame display:YES];
    [tip orderFrontRegardless];
    NSUInteger current = ++stamp;
    int64_t duration = title.length > 4 ? 2000 : 540;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, duration * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (current == stamp) [tip orderOut:nil];
    });
}

static BOOL canStartCompositionEvent(NSEvent *event, BOOL useEnglish) {
    if (useEnglish || !event || event.type != NSEventTypeKeyDown) return NO;
    if (event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                               NSEventModifierFlagControl | NSEventModifierFlagCapsLock)) return NO;
    NSString *chars = event.characters;
    if (chars.length != 1) return NO;
    unichar c = [chars characterAtIndex:0];
    return c == ';' || (c >= 'a' && c <= 'z');
}

static BOOL isCandidateCommitKey(NSUInteger key, unichar ch, NSUInteger count) {
    return ch == ' ' || (ch >= '1' && ch <= '0' + count) ||
           key == kVK_Return || key == kVK_ANSI_KeypadEnter;
}

static BOOL isCommitTriggerKey(NSUInteger key, NSString *chars, unichar ch, BOOL includeTab) {
    return isCandidateCommitKey(key, ch, PageSize) ||
           (includeTab && key == kVK_Tab) ||
           (ch && [@",.? !:;()[]<>\\\"'" rangeOfString:chars].location != NSNotFound);
}

typedef NS_ENUM(NSUInteger, QPDeferredOwnershipState) {
    QPDeferredOwnershipVerified = 0,
    QPDeferredOwnershipCleared,
    QPDeferredOwnershipPausePostBlur,
    QPDeferredOwnershipPauseContinuous,
    QPDeferredOwnershipRetryKey,
    QPDeferredOwnershipBlocked
};

typedef NS_ENUM(NSUInteger, QPForeignEndSignal) {
    QPForeignEndSignalNone = 0,
    QPForeignEndSignalCommit,
    QPForeignEndSignalDeactivated,
    QPForeignEndSignalManualRecover
};

enum { NilFocusDisplacedCap = 8 };

@implementation QingInputController {
    Session *_session;
    ShiftTap *_shift;
    NSUInteger _candidateGeneration;
    const void *_boundClientPtr;
    __weak id<IMKTextInput> _weakBoundClient;
    __weak id<IMKTextInput> _activeServerClient;
    const void *_foreignMarkClientPtr;
    QPInlineHistory *_restartHistory;
    BOOL _closed;
    NSTimeInterval _lastServerEventTime;
    QPTargetSnapshot _foreignGuardedTarget;
    QPForeignEndSignal _foreignEndSignal;
    QPTargetSnapshot _foreignEndTarget;
    const void *_nilFocusDisplaced[NilFocusDisplacedCap];
    NSUInteger _nilFocusDisplacedCount;
    BOOL _boundClientHadFocus;
    BOOL _deferredUnderNilFocus;
    NSRect _caret;
    BOOL _hasCachedCaret;
    uint32_t _markMouseDownCount;
    BOOL _handlingEvent;
    BOOL _hasIMKServer;
    BOOL _tracksServerClient;
    BOOL _panelRefreshScheduled;
    void (^_pendingPanelClick)(NSInteger index);
#ifdef QINGPIN_TESTING
    InputModes *_testModes;
    __weak id<IMKTextInput> _testClient;
    BOOL _headlessTest;
    BOOL _manualFocusOverride;
    BOOL _candidatesVisible;
    void (^_candidateClickHandler)(NSInteger index);
#endif
}

+ (void)configureSharedEngine:(Engine *)engine
                       ranker:(SmartRanker *)ranker
                     learning:(LearnedWords *)learning
                        modes:(InputModes *)modes
                    shortcuts:(QuickText *)shortcuts
                  predictions:(BOOL)predictions {
    gEngine = engine;
    gSmart = ranker;
    gLearning = learning;
    gModes = modes;
    modes.openSettings = ^{ [[QingInputController new] showPreferences:nil]; };
    gShortcuts = shortcuts;
    if (modes.typingOptions & QPDirectPhrases) [shortcuts preparePhrases];
    gPredictions = predictions;
}

- (InputModes *)activeModes {
#ifdef QINGPIN_TESTING
    if (_testModes) return _testModes;
#endif
    return gModes;
}

- (id<IMKTextInput>)currentClient {
    if (_tracksServerClient) return _activeServerClient;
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

- (void)clearForeignEndAuthorization {
    _foreignEndSignal = QPForeignEndSignalNone;
    _foreignEndTarget = QPTargetSnapshotNone();
}

- (void)clearForeignMarkTracking {
    _restartHistory = nil;
    _foreignMarkClientPtr = NULL;
    _foreignGuardedTarget = QPTargetSnapshotNone();
    [self clearForeignEndAuthorization];
}

- (void)updateForeignMarkGuardForClientPtr:(const void *)ptr target:(QPTargetSnapshot)target {
    _restartHistory = nil;
    _foreignMarkClientPtr = ptr;
    _foreignGuardedTarget = target;
    _foreignGuardedTarget.switchedDuringRead = NO;
    [self clearForeignEndAuthorization];
}

- (void)recordForeignMarkForClient:(id<IMKTextInput>)client {
    if (!client) return;
    QPTargetSnapshot target = [_session queryTargetSnapshotInClient:client];
    [self updateForeignMarkGuardForClientPtr:(__bridge const void *)client target:target];
}

// Records a host session-end callback (`commitComposition:` or `deactivateServer:`) against the active
// foreign-mark guard WITHOUT bypassing next-key host-mark verification. Missing target identifiers
// (`QPTargetIDNone`) never authorize automatic cross-turn unlocking because two unlabelled fields under
// the same proxy cannot be proven identical.
- (BOOL)noteForeignMarkEndSignal:(QPForeignEndSignal)signal forClient:(id<IMKTextInput>)target {
    if (!target || _foreignMarkClientPtr != (__bridge const void *)target || _session.hasActiveComposition) {
        return NO;
    }
    id<IMKTextInput> current = [self currentClient];
    if (current && current != target) {
        [self clearForeignEndAuthorization];
        return YES;
    }
    QPTargetSnapshot cbTarget = [_session queryTargetSnapshotInClient:target];
    if (QPTargetSnapshotConfirmsSame(_foreignGuardedTarget, cbTarget)) {
        [self clearForeignEndAuthorization];
        _foreignEndSignal = signal;
        _foreignEndTarget = cbTarget;
    } else {
        // Missing, throwing, or changed target ID: update guarded target snapshot and require positive host verification.
        [self updateForeignMarkGuardForClientPtr:_foreignMarkClientPtr target:cbTarget];
    }
    return YES;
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

- (void)detachClientBindingsPreservingForeignGuard:(BOOL)preserveForeignGuard {
#ifdef QINGPIN_TESTING
    if (_headlessTest) {
        _manualFocusOverride = NO;
        _testClient = nil;
    }
#endif
    [_shift cancel];
    _restartHistory = nil;
    _activeServerClient = nil;
    _boundClientPtr = NULL;
    _weakBoundClient = nil;
    if (!preserveForeignGuard) {
        [self clearForeignMarkTracking];
    }
    _boundClientHadFocus = NO;
    _deferredUnderNilFocus = NO;
    [self clearNilFocusDisplaced];
}

- (void)discardAndPurgeSessionState:(BOOL)clearUnresolved {
    [_session clearActiveTargetOwnership];
    if (clearUnresolved) [_session clearUnresolvedMark];
    [_session discardPendingChoices];
    [_session clear];
    [_session resetClientState];
    [_session purgeIdleState];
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
        if (!controller || controller != gOwner) return;
        Session *s = controller->_session;
        if (!s.clientActive || !s.raw.length) return;
        id<IMKTextInput> current = [controller effectiveBoundClient];
        // Under real XPC IMKServer (`_hasIMKServer`), the per-event proxy interposer passed to `handleEvent:client:`
        // can drain from its XPC autoreleasepool upon return, zeroing `__weak _activeServerClient` even while the
        // bound inline session remains active and focused. `lateRanking` issues zero host IPC (`queryCaret:NO`),
        // so permit in-memory candidate refresh when `_hasIMKServer` still owns confirmed focus & cached caret.
        BOOL liveIMKBound = controller->_hasIMKServer && !current &&
                            controller->_boundClientHadFocus && !controller->_deferredUnderNilFocus &&
                            controller->_hasCachedCaret && [s isBoundToClientPtr:controller->_boundClientPtr];
        if (!liveIMKBound && (!current || ![s isBoundToClient:current])) {
            if ([controller currentClient]) [controller hidePalettes];
            return;
        }
        BOOL visible = gPanel.isVisible;
#ifdef QINGPIN_TESTING
        if (controller->_headlessTest) visible = controller->_candidatesVisible;
#endif
        if (!visible || controller.activeModes.useEnglish ||
            QPIsSecureInputActive() || (!controller.isHeadlessTest && NSEvent.pressedMouseButtons)) return;
        // Never issue out-of-band host IPC in lateRanking when focus has never been confirmed:
        // drop the late reorder while keeping the user's current preedit and candidates editable.
        if (!liveIMKBound && ![controller currentClient]) return;
        apply();
        // Reuse the cached inline caret so lateRanking never queries IMKTextInput out-of-band.
        [controller showCandidates:current queryCaret:NO];
    };
    _session.quickText = gShortcuts;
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
- (void)setSimulatesServerClientTracking:(BOOL)enabled {
    _tracksServerClient = enabled;
    _activeServerClient = enabled ? _testClient : nil;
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
        _tracksServerClient = _hasIMKServer;
        id resolvedClient = (_hasIMKServer && self.client) ? self.client : client;
        if (_tracksServerClient) _activeServerClient = resolvedClient;
        [self configureSessionWithEngine:gEngine ranker:gSmart learning:gLearning client:resolvedClient];
        [self refreshInputApplication];
    }
    return self;
}

#pragma mark - Server Lifecycle & Menu

- (void)activateServer:(id)sender {
    _closed = NO;
    _restartHistory = nil;
    if (_tracksServerClient) _activeServerClient = sender;
    if (_hasIMKServer) [super activateServer:sender];
#ifdef QINGPIN_TESTING
    if (_headlessTest) {
        _manualFocusOverride = NO;
        _testClient = sender;
    }
#endif
    _hasCachedCaret = NO;
    const void *senderPtr = (__bridge const void *)sender;
    _boundClientPtr = senderPtr;
    _weakBoundClient = sender;
    [self clearNilFocusDisplaced];
    _boundClientHadFocus = (sender != nil && [self currentClient] == sender);
    _deferredUnderNilFocus = NO;
    if (gOwner == self) [self hidePalettes];
    [_session clearActiveTargetOwnership];
    [_session activateForClient:sender];
    [_session calibrateTargetIDForClient:sender];
    [_shift cancel];
    if (_foreignMarkClientPtr != senderPtr) {
        [self clearForeignMarkTracking];
    } else if (_foreignEndSignal == QPForeignEndSignalManualRecover) {
        BOOL keepTargetBoundRecover = NO;
        if (_foreignEndTarget.status == QPTargetIDValue && _foreignEndTarget.identifier.length > 0) {
            QPTargetSnapshot actTarget = [_session queryTargetSnapshotInClient:sender];
            keepTargetBoundRecover = QPTargetSnapshotConfirmsSame(_foreignEndTarget, actTarget);
        }
        if (!keepTargetBoundRecover) {
            [self clearForeignEndAuthorization];
        }
    }
    [self refreshInputApplication];
}

- (void)refreshInputApplication {
    if (self.isHeadlessTest) return;
    _session.application = NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier;
    _session.predictionsEnabled = gPredictions;
    [gModes enter:_session.application];
    if (!gModes.useEnglish) [gSmart warmUp];
}

- (void)addOption:(NSString *)title menu:(NSMenu *)menu action:(SEL)action checked:(BOOL)value {
    NSMenuItem *item = [menu addItemWithTitle:title action:action keyEquivalent:@""];
    item.target = self;
    item.state = value ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)changeLanguageForClient:(id<IMKTextInput>)tipClient {
    NSRect savedCaret = _caret;
    BOOL hadCaret = _hasCachedCaret && tipClient && tipClient == _weakBoundClient &&
                    _boundClientHadFocus && !_deferredUnderNilFocus;
    id<IMKTextInput> target = tipClient ?: [self currentClient];
    if (_session.hasActiveComposition) {
        BOOL verifyMark = _deferredUnderNilFocus || ![self currentClient] || !_boundClientHadFocus;
        _deferredUnderNilFocus = NO;
        [_session finishIn:target secure:QPIsSecureInputActive() verifyMark:verifyMark];
    }
    [_session resetContext];
    [_session breakPhrase];
    [self hidePalettes];
    InputModes *activeModes = self.activeModes;
    activeModes.useEnglish = !activeModes.useEnglish;
    if (!self.isHeadlessTest) {
        // An optional tip must never wait for a synchronous host geometry query.
        showModeTip(savedCaret, hadCaret, activeModes.useEnglish ? @"英" : @"中");
    }
}

- (void)changeLanguage:(id)sender {
    (void)sender;
    // Menu item clicks run outside handleEvent:; position near mouse without out-of-band client IPC.
    [self changeLanguageForClient:nil];
}

- (void)toggleShift:(id)sender {
    (void)sender;
    self.activeModes.tapEnabled = !self.activeModes.tapEnabled;
    [_shift cancel];
}

- (void)toggleEnglish:(id)sender {
    (void)sender;
    gEngine.disableEnglish = !gEngine.disableEnglish;
    [self.activeModes.settings setBool:gEngine.disableEnglish forKey:@"DisableEnglish"];
}

- (void)toggleApps:(id)sender {
    (void)sender;
    if (_session.hasActiveComposition) { NSBeep(); return; }
    self.activeModes.remember = !self.activeModes.remember;
    [self resetLanguageContext];
}
- (void)resetLanguageContext {
    [_shift cancel];
    [_session resetContext];
    [_session breakPhrase];
    [self hidePalettes];
}
- (void)toggleStatus:(id)sender { (void)sender; self.activeModes.showStatus = !self.activeModes.showStatus; }
- (void)togglePunctuation:(id)sender {
    (void)sender;
    self.activeModes.englishPunctuation = !self.activeModes.englishPunctuation;
}
- (void)applyAppRule:(id)sender {
    NSMenuItem *item = [sender isKindOfClass:NSDictionary.class] ? sender[(NSString *)kIMKCommandMenuItemName] : sender;
    InputModes *modes = self.activeModes;
    // A menu can outlive its originating application during a focus change.
    if (![item isKindOfClass:NSMenuItem.class] || ![modes.application isEqual:item.representedObject]) return;
    if (item.tag >= QPFirstPunctuationTag) {
        modes.appPunctuation = item.tag - QPFirstPunctuationTag;
    } else {
        if (_session.hasActiveComposition) { NSBeep(); return; }
        modes.appLanguage = item.tag;
        [self resetLanguageContext];
    }
}
- (NSMenu *)appRulesMenu:(InputModes *)modes {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"当前应用"];
    NSArray *languages = @[@"跟随全局语言设置", @"记住上次的中英文", @"进入时用中文", @"进入时用英文"];
    NSArray *marks = @[@"跟随全局标点设置", @"中文标点 ，。！？", @"英文标点 ,.!?"];
    for (NSArray *group in @[languages, marks]) {
        BOOL punctuation = group == marks;
        if (punctuation) [menu addItem:NSMenuItem.separatorItem];
        NSInteger selected = punctuation ? (NSInteger)modes.appPunctuation : (NSInteger)modes.appLanguage;
        for (NSInteger i = 0; i < (NSInteger)group.count; ++i) {
            [self addOption:group[i] menu:menu action:@selector(applyAppRule:) checked:selected == i];
            NSMenuItem *item = menu.itemArray.lastObject;
            item.tag = i + (punctuation ? QPFirstPunctuationTag : 0);
            item.representedObject = modes.application;
        }
    }
    return menu;
}
- (void)resetApps:(id)sender { (void)sender; [self.activeModes forget]; }
- (void)editPhrases:(id)sender { (void)sender; if (![gShortcuts edit]) NSBeep(); }

- (void)togglePredictions:(id)sender {
    (void)sender;
    gPredictions = !gPredictions;
    [self.activeModes.settings setBool:gPredictions forKey:@"PredictNext"];
    _session.predictionsEnabled = gPredictions;
    if (_session.predicting) [self hidePalettes];
}

- (void)editVocabulary:(id)sender {
    (void)sender;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *file = QPVocabularyFileURL();
    if (![fm fileExistsAtPath:file.path]) {
        NSString *example = @"# 每行写词语、制表符和逐字拼音。去掉示例开头的 # 即可启用。保存后在字在菜单中点重新加载。\n#字在助手\tzi zai zhu shou\n";
        if (![fm createDirectoryAtURL:file.URLByDeletingLastPathComponent withIntermediateDirectories:YES
                           attributes:@{NSFilePosixPermissions: @0700} error:nil] ||
            ![[example dataUsingEncoding:NSUTF8StringEncoding] writeToURL:file
                                                                  options:NSDataWritingWithoutOverwriting error:nil]) {
            NSBeep();
            return;
        }
    }
    NSURL *editor = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.apple.TextEdit"];
    if (!editor) { NSBeep(); return; }
    [NSWorkspace.sharedWorkspace openURLs:@[file] withApplicationAtURL:editor
                            configuration:NSWorkspaceOpenConfiguration.configuration completionHandler:nil];
}

- (void)reloadVocabulary:(id)sender {
    (void)sender;
    NSError *error = nil;
    if (![gEngine loadVocabulary:QPVocabularyFileURL() error:&error]) {
        NSBeep();
        NSAlert *alert = [NSAlert new];
        alert.messageText = @"未更新扩展词库";
        alert.informativeText = error.localizedDescription ?: @"请先编辑扩展词库。";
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
    gShortcuts.historyEnabled = !gShortcuts.historyEnabled;
    [self.activeModes.settings setBool:gShortcuts.historyEnabled forKey:@"ClipboardHistory"];
    if ([_session.raw isEqual:@";jt"]) {
        [_session clear];
        [_session deliverTo:[self currentClient]];
        [self hidePalettes];
    }
}

- (void)clearHistory:(id)sender {
    (void)sender;
    [gShortcuts clearHistory];
    if ([_session.raw isEqual:@";jt"]) {
        [_session clear];
        [_session deliverTo:[self currentClient]];
        [self hidePalettes];
    }
}

- (void)recoverBlockedInput:(id)sender {
    id<IMKTextInput> current = [self currentClient];
    if (!_foreignMarkClientPtr && _session.markedClientRangeSupported &&
        !QPIsSecureInputActive() && [_session needsClickGuardInClient:current]) {
        [self abandonForPossibleFocusChange:current];
    }
    if (_foreignMarkClientPtr != NULL) {
        id<IMKTextInput> commandClient = nil;
        if ([sender isKindOfClass:NSDictionary.class]) {
            id rawClient = [(NSDictionary *)sender objectForKey:(NSString *)kIMKCommandClientName];
            if ([rawClient conformsToProtocol:@protocol(IMKTextInput)] ||
                [rawClient respondsToSelector:@selector(markedRange)]) {
                commandClient = (id<IMKTextInput>)rawClient;
            }
        }
        id<IMKTextInput> focused = commandClient ?: [self currentClient];
        if (!focused && !self.isHeadlessTest) {
            focused = _weakBoundClient;
        }
        if (focused && (__bridge const void *)focused == _foreignMarkClientPtr) {
            QPHostMarkProbeResult probe = [_session probeHostMarkInClient:focused restartingWith:_restartHistory];
            if (probe.state == QPHostMarkProbeAborted || QPIsSecureInputActive()) {
                if (QPIsSecureInputActive()) [self clearForeignMarkTracking];
                else [self clearForeignEndAuthorization];
            } else if (probe.targetChangedDuringProbe || probe.state == QPHostMarkProbePresent) {
                // Mid-probe target switch or live host mark right now: never arm deferred overwrite.
                [self updateForeignMarkGuardForClientPtr:_foreignMarkClientPtr target:probe.target];
            } else if (probe.state == QPHostMarkProbeRestartable) {
                // Keep the proof, not permission to overwrite. Recheck on the next letter.
                [self clearForeignEndAuthorization];
            } else if (probe.target.status == QPTargetIDValue && probe.target.identifier.length > 0) {
                // Positive non-empty target identifier: bind recovery strictly to this exact target ID,
                // while keeping `_foreignMarkClientPtr` active so the next keystroke still probes live marks.
                [self clearForeignEndAuthorization];
                _foreignEndSignal = QPForeignEndSignalManualRecover;
                _foreignEndTarget = probe.target;
            } else if (probe.state == QPHostMarkProbeConfirmedEmpty) {
                // Confirmed empty right now (`-hasMarkedText == NO`), without target ID: keep `_foreignMarkClientPtr`
                // active so the next keystroke still re-checks `-hasMarkedText` if focus silently switches to C.
                [self clearForeignEndAuthorization];
                _foreignEndSignal = QPForeignEndSignalManualRecover;
            } else {
                // Anonymous input without `-hasMarkedText`: selection/length or empty ranges cannot distinguish two
                // fields of equal length and caret position, so never leave blind deferred overwrite permission.
                [self clearForeignEndAuthorization];
            }
        } else {
            [self clearForeignEndAuthorization];
        }
    }
    [self clearNilFocusDisplaced];
    _deferredUnderNilFocus = NO;
    [self discardAndPurgeSessionState:YES];
    [_shift cancel];
    [self hidePalettes];
}

- (void)useDefaultPaging:(id)sender { (void)sender; self.activeModes.pagingKeys = QPPageDefault; }
- (void)useOriginalPaging:(id)sender { (void)sender; self.activeModes.pagingKeys = QPPageOriginal; }
- (void)toggleCommaPaging:(id)sender { (void)sender; self.activeModes.pagingKeys ^= QPPageCommaPeriod; }
- (void)toggleBracketPaging:(id)sender { (void)sender; self.activeModes.pagingKeys ^= QPPageBrackets; }
- (void)toggleArrowPaging:(id)sender { (void)sender; self.activeModes.pagingKeys ^= QPPageArrows; }
- (void)toggleTabPaging:(id)sender { (void)sender; self.activeModes.pagingKeys ^= QPPageTab; }

- (NSMenu *)pagingMenu {
    QPPagingKeys keys = self.activeModes.pagingKeys;
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"候选翻页"];
    [self addOption:@"快捷翻页（默认）" menu:menu action:@selector(useDefaultPaging:) checked:keys == QPPageDefault];
    [self addOption:@"字在原操作" menu:menu action:@selector(useOriginalPaging:) checked:keys == QPPageOriginal];
    [menu addItem:NSMenuItem.separatorItem];
    [self addOption:@"逗号 / 句号翻页" menu:menu action:@selector(toggleCommaPaging:) checked:(keys & QPPageCommaPeriod) != 0];
    [self addOption:@"中括号 [ / ] 翻页" menu:menu action:@selector(toggleBracketPaging:) checked:(keys & QPPageBrackets) != 0];
    [self addOption:@"↑ / ↓ 直接切换候选行" menu:menu action:@selector(toggleArrowPaging:) checked:(keys & QPPageArrows) != 0];
    [self addOption:@"⇧Tab / Tab 翻页（替代改字和逐字选词）" menu:menu action:@selector(toggleTabPaging:) checked:(keys & QPPageTab) != 0];
    return menu;
}

- (void)showPreferences:(id)sender {
    [self.preferences presentFrom:self];
    (void)sender;
}

- (QPSettings *)preferences {
    static QPSettings *settings;
    if (!settings) settings = [[QPSettings alloc] initWithModes:self.activeModes engine:gEngine
        learning:gLearning shortcuts:gShortcuts vocabulary:QPVocabularyFileURL()];
    return settings;
}

- (void)newVocabularyWord:(id)sender {
    (void)sender;
    if (!QPIsSecureInputActive()) [self.preferences addText:@"" abbreviation:@"" asPhrase:NO from:self];
}

- (NSMenu *)menu {
    InputModes *activeModes = self.activeModes;
    activeModes.secureInput = QPIsSecureInputActive();
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"字在输入法"];
    BOOL hasBlockedGuard = (_foreignMarkClientPtr != NULL && _foreignEndSignal != QPForeignEndSignalManualRecover);
    if (hasBlockedGuard || _deferredUnderNilFocus || _session.unresolvedMarkText.length > 0) {
        [menu addItemWithTitle:@"恢复当前窗口输入" action:@selector(recoverBlockedInput:) keyEquivalent:@""].target = self;
        [menu addItem:NSMenuItem.separatorItem];
    }
    [menu addItemWithTitle:@"字在设置…" action:@selector(showPreferences:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"新增词条…" action:@selector(newVocabularyWord:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:activeModes.statusText action:nil keyEquivalent:@""];
    [menu addItemWithTitle:activeModes.useEnglish ? @"切到中文" : @"切到英文"
                    action:@selector(changeLanguage:)
             keyEquivalent:@""].target = self;
    [self addOption:@"轻点 Shift 切换中英文" menu:menu action:@selector(toggleShift:) checked:activeModes.tapEnabled];
    [self addOption:@"在菜单栏显示输入状态" menu:menu action:@selector(toggleStatus:) checked:activeModes.showStatus];
    [self addOption:@"中文输入时默认用英文标点" menu:menu action:@selector(togglePunctuation:) checked:activeModes.englishPunctuation];
    if (activeModes.application.length) {
        NSRunningApplication *app = self.isHeadlessTest ? nil : NSWorkspace.sharedWorkspace.frontmostApplication;
        NSString *name = [app.bundleIdentifier isEqual:activeModes.application] ? app.localizedName : nil;
        NSString *title = [@"当前应用 · " stringByAppendingString:name ?: activeModes.application];
        [menu addItemWithTitle:title action:nil keyEquivalent:@""].submenu = [self appRulesMenu:activeModes];
    }
    [menu addItemWithTitle:@"候选翻页" action:nil keyEquivalent:@""].submenu = [self pagingMenu];
    [self addOption:@"中文模式下推荐英文单词" menu:menu action:@selector(toggleEnglish:) checked:!gEngine.disableEnglish];
    [self addOption:@"按应用记住中英文" menu:menu action:@selector(toggleApps:) checked:activeModes.remember];
    if (activeModes.hasRememberedLanguages) {
        [menu addItemWithTitle:@"忘记已记住的中英文" action:@selector(resetApps:) keyEquivalent:@""].target = self;
    }
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"编辑常用短语…" action:@selector(editPhrases:) keyEquivalent:@""].target = self;
    [self addOption:@"剪贴板历史（内存中最近 12 条）" menu:menu action:@selector(toggleHistory:) checked:gShortcuts.historyEnabled];
    if (gShortcuts.historyEnabled) {
        [menu addItemWithTitle:@"清空剪贴板历史" action:@selector(clearHistory:) keyEquivalent:@""].target = self;
    }
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"编辑扩展词库…" action:@selector(editVocabulary:) keyEquivalent:@""].target = self;
    NSString *reload = [NSString stringWithFormat:@"重新加载扩展词库（%lu 条）", (unsigned long)gEngine.vocabularyCount];
    [menu addItemWithTitle:reload action:@selector(reloadVocabulary:) keyEquivalent:@""].target = self;
    [menu addItem:NSMenuItem.separatorItem];
    [self addOption:@"下一词联想（Tab 接受）" menu:menu action:@selector(togglePredictions:) checked:gPredictions];
    if (gSmart) [self addOption:@"智能选词" menu:menu action:@selector(toggleSmart:) checked:gSmart.enabled];
    [self addOption:@"拼音纠错" menu:menu action:@selector(toggleCorrections:) checked:!gEngine.disableCorrections];
    NSMenuItem *toggle = [menu addItemWithTitle:gLearning.paused ? @"恢复本机学习" : @"暂停本机学习"
                                         action:@selector(toggleLearning:)
                                  keyEquivalent:@""];
    toggle.target = self;
    NSMenuItem *reset = [menu addItemWithTitle:@"清空个人词库" action:nil keyEquivalent:@""];
    NSMenu *confirmation = [[NSMenu alloc] initWithTitle:@"清空个人词库"];
    [confirmation addItemWithTitle:@"确认清空所有学习记录" action:@selector(resetLearning:) keyEquivalent:@""].target = self;
    reset.submenu = confirmation;
    return menu;
}

- (void)applyRestoredSettings {
    NSUserDefaults *settings = self.activeModes.settings;
    gSmart.enabled = ![settings boolForKey:@"DisableSmartRanking"];
    gEngine.disableEnglish = [settings boolForKey:@"DisableEnglish"];
    gEngine.disableCorrections = [settings boolForKey:@"DisableCorrections"];
    gPredictions = [settings boolForKey:@"PredictNext"];
    _session.predictionsEnabled = gPredictions;
    [self resetLanguageContext];
}
- (void)toggleSmart:(id)sender {
    (void)sender;
    if (_session.predicting) [self hidePalettes];
    gSmart.enabled = !gSmart.enabled;
    [_session resetContext];
    [self.activeModes.settings setBool:!gSmart.enabled forKey:@"DisableSmartRanking"];
}

- (void)toggleCorrections:(id)sender {
    (void)sender;
    gEngine.disableCorrections = !gEngine.disableCorrections;
    [self.activeModes.settings setBool:gEngine.disableCorrections forKey:@"DisableCorrections"];
}

- (void)toggleLearning:(id)sender {
    (void)sender;
    if (!gLearning) { NSBeep(); return; }
    if (_session.predicting) [self hidePalettes];
    gLearning.paused = !gLearning.paused;
    [self.activeModes.settings setBool:gLearning.paused forKey:@"PauseLearning"];
    [_session discardPendingChoices];
    [_session resetContext];
    [_session breakPhrase];
}

- (void)resetLearning:(id)sender {
    (void)sender;
    if (_session.predicting) [self hidePalettes];
    if (![gLearning erase]) NSBeep();
    [_session discardPendingChoices];
    [_session resetContext];
    [_session breakPhrase];
}

- (NSUInteger)recognizedEvents:(id)sender {
    (void)sender;
    return NSEventMaskKeyDown | NSEventMaskFlagsChanged;
}

#pragma mark - Candidate Panel & Mark Ownership Reconciliation

- (void)hidePalettes {
    [_session cancelRanking];
    [_session dismissPrediction];
    _hasCachedCaret = NO;
    _panelRefreshScheduled = NO;
    _pendingPanelClick = nil;
#ifdef QINGPIN_TESTING
    _candidatesVisible = NO;
    _candidateClickHandler = nil;
#endif
    if (gOwner == self) {
        if (!self.isHeadlessTest) [gPanel orderOut:nil];
        gOwner = nil;
    }
    if (_hasIMKServer) [super hidePalettes];
}

- (BOOL)rejectInvalidOwnership:(QPMarkReconcileResult)rec
                        client:(id<IMKTextInput>)client
                    generation:(NSUInteger)expectedGen {
    if (rec.state == QPMarkReconcileAborted ||
        !_session.clientActive || _session.clientGeneration != expectedGen ||
        ![_session isBoundToClient:client]) {
        _deferredUnderNilFocus = NO;
        if (!_session.clientActive || [_session matchesBoundClient:client]) {
            [_session clearActiveTargetOwnership];
            [_session clear];
            [_session resetClientState];
        }
        [self hidePalettes];
        return YES;
    }
    if (rec.foreignHostMark) {
        QP_COUNT(foreignMark);
        _deferredUnderNilFocus = NO;
        [self recordForeignMarkForClient:client];
        [self clearNilFocusDisplaced];
        [self hidePalettes];
        return YES;
    }
    return NO;
}

- (QPDeferredOwnershipState)verifyDeferredOwnershipForClient:(id<IMKTextInput>)client
                                                  generation:(NSUInteger)expectedGen
                                                     focused:(BOOL)focusedNow
                                                 wasPostBlur:(BOOL)wasPostBlur
                                         allowContinuousEdit:(BOOL)allowContinuousEdit
                                              orphanHostMark:(BOOL *)outOrphanMark {
    QPMarkReconcileResult rec = [_session reconcileDeferredMarkInClient:client];
    if (outOrphanMark) *outOrphanMark = rec.orphanHostMark;
    if ([self rejectInvalidOwnership:rec client:client generation:expectedGen]) return QPDeferredOwnershipBlocked;
    if (rec.state == QPMarkReconcileUnknown) {
        if (focusedNow) _boundClientHadFocus = YES;
        if (rec.unverifiedHostMark) {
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

- (QPDeferredOwnershipState)verifyActiveTargetOwnershipForClient:(id<IMKTextInput>)client
                                                      generation:(NSUInteger)expectedGen
                                                         focused:(BOOL)focusedNow {
    BOOL uninterrupted = focusedNow && _boundClientHadFocus && !_deferredUnderNilFocus &&
                         _tracksServerClient && _markMouseDownCount == [self mouseDownCount];
    QPMarkReconcileResult rec = [_session verifyActiveTargetInClient:client uninterrupted:uninterrupted];
    if ([self rejectInvalidOwnership:rec client:client generation:expectedGen]) return QPDeferredOwnershipBlocked;
    // A click during synchronous mark/selection queries can move focus to a
    // different editor that reports exactly the same marked span.
    if (uninterrupted && [self discardAfterOutsideClickInClient:client panelClick:NO])
        return QPDeferredOwnershipBlocked;
    // No usable RPC response: keep the current panel while the same client
    // owns the composition. Contradictory evidence still blocks delivery.
    if (uninterrupted && rec.state == QPMarkReconcileRetryActive && !rec.unverifiedHostMark &&
        _session.hasActiveComposition && [_session needsClickGuardInClient:client] &&
        !QPIsSecureInputActive()) {
        return QPDeferredOwnershipRetryKey;
    }
    if (rec.state == QPMarkReconcileRetryActive || rec.state == QPMarkReconcileUnknown) {
        QP_COUNT(retryOrUnknown);
        if (rec.state == QPMarkReconcileUnknown && (focusedNow || _boundClientHadFocus)) {
            _deferredUnderNilFocus = YES;
        }
        [self hidePalettes];
        return QPDeferredOwnershipBlocked;
    }
    if (!_session.hasActiveComposition) {
        [self clearNilFocusDisplaced];
        [self hidePalettes];
        return QPDeferredOwnershipCleared;
    }
    return QPDeferredOwnershipVerified;
}

- (BOOL)verifyInteractiveOwnershipForClient:(id<IMKTextInput>)client
                                 generation:(NSUInteger)expectedGen
                                    focused:(BOOL)focusedNow
                                wasPostBlur:(BOOL)wasPostBlur {
    BOOL orphanMark = NO;
    QPDeferredOwnershipState state = [self verifyDeferredOwnershipForClient:client
                                                                 generation:expectedGen
                                                                    focused:focusedNow
                                                                wasPostBlur:wasPostBlur
                                                        allowContinuousEdit:NO
                                                             orphanHostMark:&orphanMark];
    if (state == QPDeferredOwnershipCleared && orphanMark) {
        [_session retractOrphanMarkInClient:client];
    }
    return state == QPDeferredOwnershipVerified;
}

- (void)manageWord:(NSMenuItem *)sender {
    if (gOwner != self || QPIsSecureInputActive()) return;
    id<IMKTextInput> current = [self effectiveBoundClient];
    if (!current || ![_session isBoundToClient:current]) { [self hidePalettes]; return; }
    BOOL focusedNow = ([self currentClient] == current);
    if (_deferredUnderNilFocus || !focusedNow || !_boundClientHadFocus) {
        if (![self verifyInteractiveOwnershipForClient:current
                                            generation:_session.clientGeneration
                                               focused:focusedNow
                                           wasPostBlur:_deferredUnderNilFocus]) {
            return;
        }
    } else if (_session.hasActiveComposition &&
               [self verifyActiveTargetOwnershipForClient:current
                                               generation:_session.clientGeneration
                                                  focused:focusedNow] != QPDeferredOwnershipVerified) {
        return;
    }
    NSUInteger index = [_session.items indexOfObjectIdenticalTo:sender.representedObject];
    if (index != NSNotFound && (sender.tag == QPAddWord || sender.tag == QPAddPhrase) && [_session canSaveCandidate:index]) {
        Candidate *item = _session.items[index];
        NSString *code = [_session.raw substringToIndex:MIN(item.consumed,_session.raw.length)];
        [self.preferences addText:item.text abbreviation:code asPhrase:sender.tag == QPAddPhrase from:self];
        return;
    }
    if (index == NSNotFound || ![_session manage:index action:sender.tag]) { NSBeep(); return; }
    [self showCandidates:current queryCaret:NO];
}

- (NSMenu *)wordMenu:(NSInteger)index {
    [_session cancelRanking];
    id<IMKTextInput> current = [self effectiveBoundClient];
    if (gOwner != self || QPIsSecureInputActive() || !current || ![_session isBoundToClient:current]) return nil;
    BOOL focusedNow = ([self currentClient] == current);
    if (_deferredUnderNilFocus || !focusedNow || !_boundClientHadFocus) {
        if (![self verifyInteractiveOwnershipForClient:current
                                            generation:_session.clientGeneration
                                               focused:focusedNow
                                           wasPostBlur:_deferredUnderNilFocus]) {
            return nil;
        }
    } else if (_session.hasActiveComposition &&
               [self verifyActiveTargetOwnershipForClient:current
                                               generation:_session.clientGeneration
                                                  focused:focusedNow] != QPDeferredOwnershipVerified) {
        return nil;
    }
    if (![_session canSaveCandidate:index]) return nil;
    NSMenu *menu = [NSMenu new];
    NSArray *titles = @[@"置顶", @"降低排序", @"恢复默认排序", @"删除这条学习记录"];
    WordPreference actions[] = {WordPin, WordLower, WordDefault, WordForget};
    BOOL manage = [_session canManage:index];
    for (NSUInteger i = 0; manage && i < titles.count; i++) {
        NSMenuItem *entry = [menu addItemWithTitle:titles[i] action:@selector(manageWord:) keyEquivalent:@""];
        entry.target = self;
        entry.tag = actions[i];
        entry.representedObject = _session.items[index];
    }
    if (manage) [menu addItem:NSMenuItem.separatorItem];
    for (NSInteger i = 0; i < 2; ++i) {
        NSMenuItem *entry = [menu addItemWithTitle:i ? @"存为快捷短语…" : @"添加到扩展词库…"
                                            action:@selector(manageWord:) keyEquivalent:@""];
        entry.target = self;
        entry.tag = i ? QPAddPhrase : QPAddWord;
        entry.representedObject = _session.items[index];
    }
    return menu;
}

- (void)purgeForSecureInput:(id<IMKTextInput>)client {
    [self clearForeignMarkTracking];
    [_shift cancel];
    [_session clearIfSecure:YES inClient:client];
    [self hidePalettes];
}

- (uint32_t)mouseDownCount {
#ifdef QINGPIN_TESTING
    if (_headlessTest) return self.simulatedMouseDownCount;
#endif
    return CGEventSourceCounterForEventType(kCGEventSourceStateCombinedSessionState, kCGEventLeftMouseDown);
}

// Panel clicks consume their own mouse event. Any other click ends the old
// composition before the controller considers starting a new one.
- (BOOL)discardAfterOutsideClickInClient:(id<IMKTextInput>)client panelClick:(BOOL)panelClick {
    if (![_session needsClickGuardInClient:client]) return NO;
    uint32_t current = [self mouseDownCount];
    uint32_t delta = current - _markMouseDownCount;
    if (!delta) return NO;
    if (panelClick && delta == 1) {
        _markMouseDownCount = current;
        return NO;
    }
    [self abandonForPossibleFocusChange:client];
    return YES;
}

- (void)abandonForPossibleFocusChange:(id<IMKTextInput>)client {
    QPInlineHistory *history = [_session detachInlineHistoryForClient:client];
    [self discardAndPurgeSessionState:NO];
    [self updateForeignMarkGuardForClientPtr:(__bridge const void *)client target:QPTargetSnapshotNone()];
    _restartHistory = history;
    if (history) {
        __weak QingInputController *owner = self;
        __weak QPInlineHistory *pending = history;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            QingInputController *controller = owner;
            if (controller && controller->_restartHistory == pending) controller->_restartHistory = nil;
        });
    }
    _markMouseDownCount = [self mouseDownCount];
    _deferredUnderNilFocus = NO;
    [_shift cancel];
    [self hidePalettes];
}

- (BOOL)cacheCaretInClient:(id<IMKTextInput>)client {
    if (_hasCachedCaret) return YES;
    NSUInteger generation = _session.clientGeneration;
    NSRect queried = NSZeroRect;
    if (![_session queryCaretRect:&queried inClient:client] ||
        ![_session isBoundToClient:client] || _session.clientGeneration != generation || !_session.items.count) {
        if (!_session.clientActive || [_session matchesBoundClient:client]) {
            [_session clear];
            [_session resetClientState];
        }
        [self hidePalettes];
        return NO;
    }
    if (QPIsSecureInputActive()) {
        [self purgeForSecureInput:client];
        return NO;
    }
    // Cache an empty rect too. The panel can fall back to the mouse.
    _caret = queried;
    _hasCachedCaret = YES;
    return YES;
}

- (BOOL)deliverSelectionTo:(id<IMKTextInput>)client generation:(NSUInteger)generation
               passThrough:(BOOL *)passThrough {
    if (!_session.clientMarked && _session.preedit.length) {
        _markMouseDownCount = [self mouseDownCount];
        if ([_session shouldLocateBeforeMarkInClient:client]) {
            if (![self cacheCaretInClient:client]) return NO;
            if (_markMouseDownCount != [self mouseDownCount]) {
                [self abandonForPossibleFocusChange:client];
                return NO;
            }
        }
    }
    QPDeliveryFailure failure;
    BOOL delivered = [_session deliverTo:client failure:&failure];
    BOOL current = _session.clientGeneration == generation && [_session isBoundToClient:client];
    if (delivered && current) return YES;
    if (!current) QP_COUNT(generationChanged);
    else if (failure == QPDeliveryTargetChanged) QP_COUNT(deliveryChanged);
    else if (failure == QPDeliveryForeignMark) QP_COUNT(deliveryForeign);
    else if (failure == QPDeliveryWriteUncertain) QP_COUNT(deliveryUncertain);
    else QP_COUNT(deliveryInterrupted);
    if (passThrough) *passThrough = failure == QPDeliveryTargetChanged || failure == QPDeliveryForeignMark;
    if (!current) return NO;
    if (failure == QPDeliveryForeignMark) {
        [self recordForeignMarkForClient:client];
        [self clearNilFocusDisplaced];
    }
    if (failure == QPDeliveryWriteUncertain && !self.isHeadlessTest && !QPIsSecureInputActive())
        showModeTip(_caret, _hasCachedCaret, @"请检查输入框，确认文字是否写入");
    [_session clear];
    [_session resetClientState];
    [self hidePalettes];
    return NO;
}

- (void)showCandidates:(id<IMKTextInput>)client queryCaret:(BOOL)allowQuery {
    if (QPIsSecureInputActive()) {
        [self purgeForSecureInput:client];
        return;
    }
    BOOL validBound = client ? [_session matchesBoundClient:client]
                             : (_hasCachedCaret && [_session isBoundToClientPtr:_boundClientPtr]);
    if (!_session.clientActive || !validBound ||
        !_session.items.count || (!client && !_hasCachedCaret)) {
        [self hidePalettes];
        return;
    }
    if (allowQuery && client && ![self cacheCaretInClient:client]) return;
    NSRect caret = _hasCachedCaret ? _caret : NSZeroRect;
    if (gOwner != self) [gOwner hidePalettes];
    gOwner = self;
    // An IMK controller can present another set of candidates before an old click returns.
    const NSUInteger displayed = ++_candidateGeneration;
    __weak QingInputController *weakSelf = self;
    void (^onClick)(NSInteger) = ^(NSInteger index) {
        QingInputController *controller = weakSelf;
        if (!controller || gOwner != controller || displayed != controller->_candidateGeneration) return;
        Session *s = controller->_session;
        if (!s.clientActive) { [controller hidePalettes]; return; }
        id<IMKTextInput> clickClient = [controller effectiveBoundClient];
        if (QPIsSecureInputActive()) {
            controller->_deferredUnderNilFocus = NO;
            [controller clearNilFocusDisplaced];
            [controller purgeForSecureInput:[controller currentClient]];
            return;
        }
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
        if ([controller discardAfterOutsideClickInClient:clickClient panelClick:YES]) return;
        const NSUInteger clickGen = s.clientGeneration;
        const BOOL wasPostBlur = controller->_deferredUnderNilFocus;
        BOOL focusedNow = ([controller currentClient] == clickClient);
        BOOL needClickReconcile = wasPostBlur || !focusedNow || !controller->_boundClientHadFocus;
        if (needClickReconcile && s.hasActiveComposition) {
            if (![controller verifyInteractiveOwnershipForClient:clickClient
                                                      generation:clickGen
                                                         focused:focusedNow
                                                     wasPostBlur:wasPostBlur]) {
                return;
            }
        } else {
            if (s.hasActiveComposition &&
                [controller verifyActiveTargetOwnershipForClient:clickClient
                                                      generation:clickGen
                                                         focused:focusedNow] != QPDeferredOwnershipVerified) {
                return;
            }
            if (focusedNow) {
                controller->_boundClientHadFocus = YES;
                controller->_deferredUnderNilFocus = NO;
            }
        }
        if (s.predicting) {
            [s prepareContextIn:clickClient];
            if (!s.clientActive || s.clientGeneration != clickGen ||
                ![s matchesBoundClient:clickClient] || !s.predicting) {
                [controller hidePalettes];
                return;
            }
        }
        if (gOwner != controller || displayed != controller->_candidateGeneration) return;
        BOOL finished = NO;
        if (index == PreviousPage || index == NextPage) {
            [s turnPage:index == PreviousPage ? -1 : 1];
        } else if (![s choose:s.pageStart + index]) {
            return;
        } else {
            if (![controller deliverSelectionTo:clickClient generation:clickGen passThrough:NULL]) return;
            finished = !s.clientMarked;
        }
        if (finished) controller->_hasCachedCaret = NO;
        [controller showCandidates:clickClient queryCaret:finished];
    };
#ifdef QINGPIN_TESTING
    if (_headlessTest) {
        _candidatesVisible = YES;
        _candidateClickHandler = [onClick copy];
    } else
#endif
    {
        if (!gPanel) gPanel = [Panel new];
        if (gPanel.isVisible && !_session.predicting && _handlingEvent) {
            _pendingPanelClick = [onClick copy];
            if (!_panelRefreshScheduled) {
                _panelRefreshScheduled = YES;
                CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
                    QingInputController *controller = weakSelf;
                    if (!controller || !controller->_panelRefreshScheduled) return;
                    controller->_panelRefreshScheduled = NO;
                    void (^clickBlock)(NSInteger) = controller->_pendingPanelClick;
                    controller->_pendingPanelClick = nil;
                    if (gOwner != controller || !controller->_session.clientActive ||
                        !controller->_session.items.count || QPIsSecureInputActive()) {
                        return;
                    }
                    NSRect deferredCaret = controller->_hasCachedCaret ? controller->_caret : NSZeroRect;
                    [gPanel show:controller->_session near:deferredCaret onClick:clickBlock];
                    QP_COUNT(panel);
                    if (!controller->_session.predicting) {
                        CandidateStrip *strip = (CandidateStrip *)gPanel.contentView;
                        strip.candidateMenu = ^NSMenu *(NSInteger index) {
                            QingInputController *c = weakSelf;
                            return c ? [c wordMenu:c->_session.pageStart + index] : nil;
                        };
                    }
                });
                CFRunLoopWakeUp(CFRunLoopGetMain());
            }
            return;
        }
        _panelRefreshScheduled = NO;
        _pendingPanelClick = nil;
        [gPanel show:_session near:caret onClick:onClick];
        QP_COUNT(panel);
    }
    if (_session.predicting) {
        Candidate *hint = _session.items.firstObject;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            QingInputController *controller = weakSelf;
            if (controller && gOwner == controller && controller->_session.items.firstObject == hint) {
                [controller hidePalettes];
            }
        });
    } else if (!self.isHeadlessTest) {
        CandidateStrip *strip = (CandidateStrip *)gPanel.contentView;
        strip.candidateMenu = ^NSMenu *(NSInteger index) {
            QingInputController *controller = weakSelf;
            return controller ? [controller wordMenu:controller->_session.pageStart + index] : nil;
        };
    }
}

#pragma mark - Key Event Routing & Session End

// A returning editor can miss both lifecycle events. Apply the same idle
// and empty-mark checks as for a new editor, but reject out-of-order keys.
- (BOOL)acceptServerEvent:(NSEvent *)event client:(id)sender {
    if (![_session matchesBoundClient:sender]) {
        if (([_session isRetiredClient:sender] && event.timestamp <= _lastServerEventTime) ||
            !canStartCompositionEvent(event, self.activeModes.useEnglish) || event.isARepeat ||
            ![_session canStartInUnboundClient:sender]) return NO;
        [self updateForeignMarkGuardForClientPtr:(__bridge const void *)sender target:QPTargetSnapshotNone()];
    } else if (!_session.clientActive && event.type != NSEventTypeKeyDown) {
        return NO;
    }
    _lastServerEventTime = MAX(_lastServerEventTime, event.timestamp);
    _activeServerClient = sender;
    return YES;
}

// All entries after a focus change share this gate. A verified remnant
// permits only a fresh composition, never resuming a previous candidate.
- (BOOL)admitGuardedEvent:(NSEvent *)event client:(id)sender generation:(NSUInteger)generation
                  focused:(BOOL)focused verifiedTarget:(QPTargetSnapshot *)verifiedTarget {
    if (event.type == NSEventTypeFlagsChanged) {
        InputModes *fModes = self.activeModes;
        if (fModes.tapEnabled && [_shift flags:event.modifierFlags key:event.keyCode at:event.timestamp]) {
            [self changeLanguageForClient:sender];
        }
        return NO;
    }
    if (!focused) {
        if (_foreignEndSignal == QPForeignEndSignalManualRecover) {
            [self clearForeignEndAuthorization];
        }
        [self hidePalettes];
        return NO;
    }
    // Navigation and clicks between events may leave the original preedit
    // intact. A click during the probe invalidates that probe's result.
    QPInlineHistory *restart = _restartHistory;
    uint32_t beforeProbe = [self mouseDownCount];
    QPHostMarkProbeResult probe = [_session probeHostMarkInClient:sender restartingWith:restart];
    if (probe.state == QPHostMarkProbeAborted || QPIsSecureInputActive() ||
        !_session.clientActive || _session.clientGeneration != generation ||
        ![_session isBoundToClient:sender]) {
        if (QPIsSecureInputActive()) {
            [self clearForeignMarkTracking];
            [_shift cancel];
        }
        [self hidePalettes];
        return NO;
    }
    if (probe.targetChangedDuringProbe) QP_COUNT(guardTargetChanged);
    if (probe.state == QPHostMarkProbePresent) QP_COUNT(guardPresent);
    if (probe.state == QPHostMarkProbeUnverified) QP_COUNT(guardUnknown);
    BOOL ended = probe.state == QPHostMarkProbeUnverified &&
                 _foreignEndSignal != QPForeignEndSignalNone &&
                 QPTargetSnapshotConfirmsSame(_foreignEndTarget, probe.target);
    BOOL restartable = probe.state == QPHostMarkProbeRestartable;
    BOOL deferRestart = restart && (probe.state == QPHostMarkProbeUnverified ||
        (restartable && (restart != _restartHistory || event.isARepeat ||
                         !canStartCompositionEvent(event, self.activeModes.useEnglish))));
    if (!probe.targetChangedDuringProbe && (beforeProbe != [self mouseDownCount] || deferRestart)) {
        [self clearForeignEndAuthorization];
        [self hidePalettes];
        return NO;
    }
    if (probe.targetChangedDuringProbe ||
        (probe.state != QPHostMarkProbeConfirmedEmpty && !restartable && !ended)) {
        [self updateForeignMarkGuardForClientPtr:(__bridge const void *)sender target:probe.target];
        [self hidePalettes];
        // Retries are not proof of ownership. Keep probing on the next key.
        return NO;
    }
    *verifiedTarget = probe.target;
    [self clearForeignMarkTracking];
    return YES;
}

- (BOOL)handleUnavailableMark:(NSEvent *)event client:(id)client {
    if (event.type != NSEventTypeKeyDown ||
        (event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl |
                                NSEventModifierFlagOption | NSEventModifierFlagCapsLock))) return NO;
    if (event.keyCode == kVK_Escape) {
        // Let the host cancel its own mark. Never clear an unreadable range.
        [self abandonForPossibleFocusChange:client];
        return NO;
    }
    if (!_session.items.count || self.activeModes.useEnglish) return NO;
    NSString *chars = event.characters;
    unichar ch = chars.length == 1 ? [chars characterAtIndex:0] : 0;
    if (!isCandidateCommitKey(event.keyCode, ch, _session.candidateCount)) return NO;
    QP_COUNT(commitDeferred);
    return YES;
}

- (BOOL)handleEvent:(NSEvent *)event client:(id)sender {
    QP_COUNT(received);
    if (!sender || _closed || _handlingEvent || _session.deliveringClient) {
        QP_COUNT(reentryOrClosed);
        return NO;
    }
    if (_tracksServerClient && ![self acceptServerEvent:event client:sender]) {
        QP_COUNT(serverRejected);
        return NO;
    }
    id<IMKTextInput> focused = [self currentClient];
    const void *senderPtr = (__bridge const void *)sender;
    if (focused && (__bridge const void *)focused != senderPtr) {
        QP_COUNT(focusMismatch);
        // Host focus has already moved away from `sender`: drop stale events from `sender`.
        return NO;
    }

    // Even a key handed back to the host by a focus or ownership guard ends a tap.
    if (event.type != NSEventTypeFlagsChanged || (!focused && _boundClientHadFocus)) [_shift cancel];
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
            QP_COUNT(focusNil);
            if (_foreignEndSignal == QPForeignEndSignalManualRecover) {
                [self clearForeignEndAuthorization];
            }
            if (QPIsSecureInputActive()) {
                [self clearForeignMarkTracking];
                [_shift cancel];
                [self discardAndPurgeSessionState:YES];
                _deferredUnderNilFocus = NO;
                [self clearNilFocusDisplaced];
            } else {
                _deferredUnderNilFocus = YES;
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
        [_session clearActiveTargetOwnership];
        [_session activateForClient:sender];
        if (_tracksServerClient) [self refreshInputApplication];
#ifdef QINGPIN_TESTING
        if (_headlessTest && !_manualFocusOverride) _testClient = sender;
#endif
        _hasCachedCaret = NO;
        [_shift cancel];
        [self hidePalettes];
    }

    const NSUInteger eventGen = _session.clientGeneration;
    QPTargetSnapshot verifiedTarget = QPTargetSnapshotNone();
    @try {
        BOOL secure = QPIsSecureInputActive();
        self.activeModes.secureInput = secure;
        if (secure) {
            [self purgeForSecureInput:sender];
            return NO;
        }
        if ([self discardAfterOutsideClickInClient:sender panelClick:NO]) {
            QP_COUNT(outsideClick);
            if (!canStartCompositionEvent(event, self.activeModes.useEnglish)) return NO;
            needDeferredReconcile = NO;
        }
        if (_foreignMarkClientPtr == senderPtr && !_session.hasActiveComposition &&
            ![self admitGuardedEvent:event client:sender generation:eventGen
                             focused:focused != nil verifiedTarget:&verifiedTarget]) {
            QP_COUNT(guardRejected);
            return NO;
        }

        if (!_session.hasActiveComposition) {
            [_session clearActiveTargetOwnership];
        }
        BOOL orphanHostMark = NO;
        if (!_session.hasActiveComposition && [_session hasUnresolvedMarkForClient:sender]) {
            QPMarkReconcileResult uRec = [_session reconcileUnresolvedMarkInClient:sender];
            QP_COUNT(unresolved);
            if (uRec.state == QPMarkReconcileAborted ||
                !_session.clientActive || _session.clientGeneration != eventGen ||
                ![_session isBoundToClient:sender]) {
                [self hidePalettes];
                return NO;
            }
            if (uRec.foreignHostMark) {
                [self recordForeignMarkForClient:sender];
                [self hidePalettes];
                return NO;
            }
            if (uRec.state == QPMarkReconcileUnknown && uRec.unverifiedHostMark) {
                return NO;
            }
            if (uRec.state == QPMarkReconcileIntact ||
                (uRec.state == QPMarkReconcileGone && uRec.orphanHostMark) ||
                (uRec.state == QPMarkReconcileUnknown && !uRec.unverifiedHostMark)) {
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

        QPDeferredOwnershipState ownership = QPDeferredOwnershipVerified;
        if (needDeferredReconcile) {
            ownership = [self verifyDeferredOwnershipForClient:sender
                                                    generation:eventGen
                                                       focused:(focused != nil)
                                                   wasPostBlur:wasPostBlurReconcile
                                           allowContinuousEdit:YES
                                                orphanHostMark:&orphanHostMark];
        } else if (_session.hasActiveComposition) {
            ownership = [self verifyActiveTargetOwnershipForClient:sender
                                                        generation:eventGen
                                                           focused:(focused != nil)];
            if (ownership == QPDeferredOwnershipCleared &&
                !canStartCompositionEvent(event, self.activeModes.useEnglish)) return NO;
        }
        if (ownership == QPDeferredOwnershipRetryKey) return [self handleUnavailableMark:event client:sender];
        if (ownership == QPDeferredOwnershipBlocked) {
            QP_COUNT(ownershipBlocked);
            return NO;
        }
        BOOL markUnconfirmed = ownership == QPDeferredOwnershipPausePostBlur;
        BOOL unconfirmedContinuousTyping = ownership == QPDeferredOwnershipPauseContinuous;
        InputModes *activeModes = self.activeModes;
        if (event.type == NSEventTypeFlagsChanged) {
            if (!markUnconfirmed && !unconfirmedContinuousTyping && activeModes.tapEnabled &&
                [_shift flags:event.modifierFlags key:event.keyCode at:event.timestamp] &&
                !_session.hasActiveComposition) {
                [self changeLanguageForClient:sender];
            }
            return NO;
        }
        if (event.type != NSEventTypeKeyDown) return NO;

        NSUInteger key = event.keyCode;
        NSEventModifierFlags flags = event.modifierFlags;
        BOOL hasCmdOptCtrl = (flags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                                       NSEventModifierFlagControl)) != 0;
        BOOL hasDisallowedMods = hasCmdOptCtrl || (flags & NSEventModifierFlagCapsLock) != 0;

        if (activeModes.useEnglish) {
            QP_COUNT(englishMode);
            if (orphanHostMark && !hasCmdOptCtrl) [_session retractOrphanMarkInClient:sender];
            else if (!markUnconfirmed && !unconfirmedContinuousTyping &&
                     _session.hasActiveComposition) {
                [self commitComposition:sender];
            }
            return NO;
        }

        if (!_session.hasActiveComposition && !orphanHostMark && !markUnconfirmed &&
            !unconfirmedContinuousTyping && focused && (flags & NSEventModifierFlagDeviceIndependentFlagsMask)
                == (NSEventModifierFlagControl | NSEventModifierFlagShift)) {
            NSString *letter = event.charactersIgnoringModifiers.lowercaseString;
            NSUInteger action = letter.length == 1 ? [activeModes.shortcuts indexOfObject:letter] : NSNotFound;
            if (action != NSNotFound) {
                if (event.isARepeat) return YES;
                if (action == QPToggleSpelling) [activeModes toggleSpelling];
                else activeModes.typingOptions ^= action == QPToggleOrientation ? QPVertical : QPDirectPhrases;
                if (action == QPTogglePhrases && (activeModes.typingOptions & QPDirectPhrases))
                    [gShortcuts preparePhrases];
                if (!self.isHeadlessTest) {
                    NSString *title = action == QPToggleSpelling ? @[@"全拼",@"小鹤双拼",@"自然码双拼",@"微软双拼"][activeModes.spelling]
                        : action == QPToggleOrientation ? (activeModes.typingOptions & QPVertical ? @"竖排" : @"横排")
                        : (activeModes.typingOptions & QPDirectPhrases ? @"直接短语开" : @"直接短语关");
                    showModeTip(_caret, _hasCachedCaret, title);
                }
                [self resetLanguageContext];
                return YES;
            }
        }
        if (activeModes.punctuationShortcut && !_session.hasActiveComposition && !orphanHostMark &&
            !markUnconfirmed && !unconfirmedContinuousTyping && focused &&
            (flags & NSEventModifierFlagDeviceIndependentFlagsMask) == NSEventModifierFlagControl &&
            key == kVK_ANSI_Period && [event.charactersIgnoringModifiers isEqual:@"."]) {
            if (event.isARepeat) return YES;
            if (activeModes.appPunctuation == QPPunctuationInherit)
                activeModes.englishPunctuation = !activeModes.englishPunctuation;
            else activeModes.appPunctuation = activeModes.usesEnglishPunctuation ? QPPunctuationChinese : QPPunctuationEnglish;
            [self resetLanguageContext];
            return YES;
        }

        if (markUnconfirmed || unconfirmedContinuousTyping) {
            QP_COUNT(paused);
            if (hasDisallowedMods) return NO;
            NSString *chars = event.characters;
            unichar ch = (chars.length == 1) ? [chars characterAtIndex:0] : 0;
            if (_session.quickPick && ch == '/' && _session.raw.length) return YES;
            if (markUnconfirmed) {
                if (key == kVK_Escape || key == kVK_Delete) {
                    [_session discardPendingChoices];
                    _session.inlinePrefix = nil;
                    [_session clear];
                    _deferredUnderNilFocus = NO;
                    [_session deliverTo:sender];
                    _hasCachedCaret = NO;
                    [self clearNilFocusDisplaced];
                    [self hidePalettes];
                    return YES;
                }
                if (ch >= 'a' && ch <= 'z') {
                    [self discardAndPurgeSessionState:NO];
                    _deferredUnderNilFocus = NO;
                    markUnconfirmed = NO;
                    _hasCachedCaret = NO;
                } else {
                    if (isCommitTriggerKey(key, chars, ch, YES)) {
                        if (_session.items.count) [self showCandidates:sender queryCaret:NO];
                        return YES;
                    }
                    return NO;
                }
            } else {
                if (key == kVK_Delete && _session.inlinePrefix.length > 0 && _session.raw.length <= 1) {
                    [_session discardPendingChoices];
                    _session.inlinePrefix = nil;
                    [_session clear];
                    [_session deliverTo:sender];
                    _hasCachedCaret = NO;
                    [self hidePalettes];
                    return YES;
                }
                if (isCommitTriggerKey(key, chars, ch, _session.predicting)) {
                    if (_session.items.count) [self showCandidates:sender queryCaret:NO];
                    return YES;
                }
            }
        }

        _session.commitPaused = (markUnconfirmed || unconfirmedContinuousTyping);
        BOOL hadPrediction = _session.predicting;
        BOOL willQueryContextCursor = [_session needsCursorCheckIn:sender];
        if (!self.isHeadlessTest) _session.predictionsEnabled = gPredictions;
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
        if (willQueryContextCursor && verifiedTarget.status == QPTargetIDValue) {
            QPTargetSnapshot afterContextTarget = [_session queryTargetSnapshotInClient:sender];
            if (!QPTargetSnapshotConfirmsSame(verifiedTarget, afterContextTarget)) {
                [self updateForeignMarkGuardForClientPtr:senderPtr target:afterContextTarget];
                [_session resetContext];
                [self hidePalettes];
                return NO;
            }
        }
        // Keep the current row stable until the next composition.
        if (!_session.hasActiveComposition && !_session.predicting) {
            _session.candidateCount = activeModes.candidateCount;
            _session.candidateFontSize = activeModes.candidateFontSize;
            _session.pairPunctuation = activeModes.pairPunctuation;
        }
        if (!_session.hasActiveComposition) {
            _session.typingOptions = activeModes.typingOptions;
            _session.spelling = activeModes.spelling;
            _session.fuzzySounds = activeModes.fuzzySounds;
            _session.quickPick = activeModes.quickPick;
        }
        _session.pagingKeys = activeModes.pagingKeys;
        _session.englishPunctuation = activeModes.usesEnglishPunctuation;
        QP_COUNT(engine);
        if (![_session key:key characters:event.characters flags:flags]) {
            QP_COUNT(enginePassedThrough);
            if (orphanHostMark && !hasCmdOptCtrl) [_session retractOrphanMarkInClient:sender];
            if (hadPrediction) [self hidePalettes];
            [_session resetContext];
            return NO;
        }
        BOOL passThrough = NO;
        if (![self deliverSelectionTo:sender generation:eventGen passThrough:&passThrough]) return !passThrough;
        if (!_session.clientMarked) _hasCachedCaret = NO;
        if (!_session.hasActiveComposition) [self clearNilFocusDisplaced];
        [self showCandidates:sender queryCaret:YES];
        return YES;
    } @finally {
        _session.commitPaused = NO;
        _handlingEvent = NO;
    }
}

- (void)commitComposition:(id)sender {
    QP_COUNT(hostCommit);
    if (_session.deliveringClient) return;
    if (sender && _session.clientActive && ![_session matchesBoundClient:sender]) return;
    if (sender && !_session.clientActive && [_session isRetiredClient:sender]) return;
    id<IMKTextInput> target = sender ?: [self currentClient];
    if (target && ![_session matchesBoundClient:target]) return;
    if (target && [self noteForeignMarkEndSignal:QPForeignEndSignalCommit forClient:target]) {
        [self hidePalettes];
        return;
    }
    BOOL verifyMark = _deferredUnderNilFocus || ![self currentClient] || !_boundClientHadFocus;
    _deferredUnderNilFocus = NO;
    [self clearNilFocusDisplaced];
    [self hidePalettes];
    [_session finishIn:target secure:QPIsSecureInputActive() verifyMark:verifyMark];
}

- (void)deactivateServer:(id)sender {
    QP_COUNT(deactivate);
    if (sender && _session.clientActive && ![_session matchesBoundClient:sender]) return;
    if (sender && !_session.clientActive) return;
    id<IMKTextInput> target = sender ?: [self currentClient];
    BOOL ownsTarget = target && [_session matchesBoundClient:target];
    BOOL verifyMark = _deferredUnderNilFocus || ![self currentClient] || !_boundClientHadFocus;
    if (!_session.deliveringClient && !_handlingEvent && target && !_session.hasActiveComposition) {
        [self noteForeignMarkEndSignal:QPForeignEndSignalDeactivated forClient:target];
    }
    [self detachClientBindingsPreservingForeignGuard:YES];
    [_session invalidateClientSession];
    [self hidePalettes];
    if (!_session.deliveringClient && !_handlingEvent) {
        if (ownsTarget) {
            [_session finishIn:target secure:QPIsSecureInputActive() verifyMark:verifyMark];
        } else {
            [self discardAndPurgeSessionState:NO];
        }
    }
    if (_hasIMKServer) [super deactivateServer:sender];
}

- (void)inputControllerWillClose {
    _closed = YES;
    [self detachClientBindingsPreservingForeignGuard:NO];
    [_session clearUnresolvedMark];
    [_session invalidateClientSession];
    if (!_session.deliveringClient && !_handlingEvent) {
        [self discardAndPurgeSessionState:NO];
    }
    [self hidePalettes];
    if (_hasIMKServer) [super inputControllerWillClose];
}

@end
