#import <InputMethodKit/InputMethodKit.h>
#import "Panel.h"
#import "InputModes.h"
#import "Install.h"
#import "AssistantBar.h"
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

static NSRect caretFor(id<IMKTextInput> client) {
    NSRect caret=NSZeroRect;
    @try { [client attributesForCharacterIndex:0 lineHeightRectangle:&caret]; }
    @catch (NSException *exception) { caret=NSZeroRect; }
    return caret;
}

static void modeTip(id<IMKTextInput> client) {
    static NSPanel *tip;
    static NSUInteger stamp;
    NSRect caret=caretFor(client);
    if (NSHeight(caret)<=0) caret.origin=NSEvent.mouseLocation;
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
    [(NSTextField *)tip.contentView.subviews.firstObject setStringValue:modes.useEnglish ? @"英" : @"中"];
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

static __weak QingInputController *owner;

@implementation QingInputController {
    Session *_session;
    ShiftTap *_shift;
    AssistantBar *_assistant;
}
- (id)initWithServer:(IMKServer *)server delegate:(id)delegate client:(id)client {
    if ((self = [super initWithServer:server delegate:delegate client:client]))
        _session = [[Session alloc] initWithEngine:engine];
    _session.learning = learning;
    _session.ranker = smart;
    __weak QingInputController *weakSelf=self;
    _session.refreshCandidates=^(dispatch_block_t apply) {
        QingInputController *controller=weakSelf;
        if (!controller || controller!=owner || controller->_assistant || !panel.isVisible ||
            modes.useEnglish || IsSecureEventInputEnabled() || NSEvent.pressedMouseButtons) return;
        apply();
        [controller showCandidates:controller.client];
    };
    _session.quickText = shortcuts;
    _shift=[ShiftTap new];
    return self;
}
- (void)activateServer:(id)sender {
    [super activateServer:sender];
    [_session resetContext];
    [_session breakPhrase];
    [_shift cancel];
    _session.application=NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier;
    _session.predictionsEnabled=predictions;
    [modes enter:_session.application];
    if (!modes.useEnglish) [smart warmUp];
}
- (void)addOption:(NSString *)title menu:(NSMenu *)menu action:(SEL)action checked:(BOOL)value {
    NSMenuItem *item=[menu addItemWithTitle:title action:action keyEquivalent:@""];
    item.target=self;
    item.state=value ? NSControlStateValueOn : NSControlStateValueOff;
}
- (void)changeLanguage:(id)sender {
    if (_session.raw.length) [_session finishIn:self.client];
    [_session resetContext];
    [_session breakPhrase];
    [self hidePalettes];
    modes.useEnglish=!modes.useEnglish;
    modeTip(self.client);
}
- (void)toggleShift:(id)sender { modes.tapEnabled=!modes.tapEnabled; [_shift cancel]; }
- (void)toggleEnglish:(id)sender {
    engine.disableEnglish=!engine.disableEnglish;
    [NSUserDefaults.standardUserDefaults setBool:engine.disableEnglish forKey:@"DisableEnglish"];
}
- (void)toggleApps:(id)sender { modes.remember=!modes.remember; }
- (void)resetApps:(id)sender { [modes forget]; }
- (void)editPhrases:(id)sender { if (![shortcuts edit]) NSBeep(); }
- (void)togglePredictions:(id)sender {
    predictions=!predictions;
    [NSUserDefaults.standardUserDefaults setBool:predictions forKey:@"PredictNext"];
    _session.predictionsEnabled=predictions;
    if (_session.predicting) [self hidePalettes];
}
- (void)editVocabulary:(id)sender {
    NSFileManager *fm=NSFileManager.defaultManager;
    NSURL *file=vocabularyFile();
    if (![fm fileExistsAtPath:file.path]) {
        NSString *example=@"# 每行写词语、制表符和逐字拼音。去掉示例开头的 # 即可启用。保存后在轻拼菜单中点重新加载。\n#轻拼助手\tqing pin zhu shou\n";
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
    NSError *error=nil;
    if (![engine loadVocabulary:vocabularyFile() error:&error]) {
        NSAlert *alert=[NSAlert new];
        alert.messageText=@"未更新扩展词库";
        alert.informativeText=error.localizedDescription ?: @"请先编辑扩展词库。";
        [alert runModal];
    }
}
- (void)toggleHistory:(id)sender {
    shortcuts.historyEnabled=!shortcuts.historyEnabled;
    [NSUserDefaults.standardUserDefaults setBool:shortcuts.historyEnabled forKey:@"ClipboardHistory"];
    if ([_session.raw isEqual:@";jt"]) { [_session clear]; [_session deliverTo:self.client]; [self hidePalettes]; }
}
- (void)clearHistory:(id)sender {
    [shortcuts clearHistory];
    if ([_session.raw isEqual:@";jt"]) { [_session clear]; [_session deliverTo:self.client]; [self hidePalettes]; }
}
- (NSMenu *)menu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"轻拼"];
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
    if (_session.predicting) [self hidePalettes];
    smart.enabled=!smart.enabled;
    [_session resetContext];
    [NSUserDefaults.standardUserDefaults setBool:!smart.enabled forKey:@"DisableSmartRanking"];
}
- (void)toggleCorrections:(id)sender {
    engine.disableCorrections = !engine.disableCorrections;
    [NSUserDefaults.standardUserDefaults setBool:engine.disableCorrections forKey:@"DisableCorrections"];
}
- (void)toggleLearning:(id)sender {
    if (!learning) { NSBeep(); return; }
    if (_session.predicting) [self hidePalettes];
    learning.paused = !learning.paused;
    [NSUserDefaults.standardUserDefaults setBool:learning.paused forKey:@"PauseLearning"];
    [_session resetContext];
    [_session breakPhrase];
}
- (void)resetLearning:(id)sender {
    if (_session.predicting) [self hidePalettes];
    if (![learning erase]) NSBeep();
    [_session resetContext];
    [_session breakPhrase];
}
- (NSUInteger)recognizedEvents:(id)sender { return NSEventMaskKeyDown | NSEventMaskFlagsChanged; }
- (void)hidePalettes {
    [_session cancelRanking];
    [_session dismissPrediction];
    [_assistant cancel];
    _assistant = nil;
    if (owner == self) {
        [panel orderOut:nil];
        owner = nil;
    }
    [super hidePalettes];
}
- (void)openDraft:(NSURL *)url inApp:(NSString *)identifier {
    NSWorkspace *workspace = NSWorkspace.sharedWorkspace;
    NSURL *app = [workspace URLForApplicationWithBundleIdentifier:identifier];
    if (!app) {
        NSBeep();
        return;
    }
    // Hand off explicitly to the matching application, never to a browser.
    [workspace openURLs:@[url] withApplicationAtURL:app configuration:[NSWorkspaceOpenConfiguration configuration]
      completionHandler:^(NSRunningApplication *target, NSError *error) {
        if (error) dispatch_async(dispatch_get_main_queue(), ^{ NSBeep(); });
    }];
}

- (void)performAction:(NSInteger)index client:(id<IMKTextInput>)client {
    AssistantBar *bar = _assistant;
    if (!bar || bar.closed) { [self hidePalettes]; return; }
    if (index == PreviousPage || index == NextPage) {
        [bar page:index == PreviousPage ? -1 : 1];
    } else {
        [bar activate:bar.pageStart + index client:client clipboard:^NSString *{
            return [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
        } open:^(NSString *identifier, NSURL *url) {
            [self hidePalettes];
            [self openDraft:url inApp:identifier];
        }];
    }
    if (_assistant == bar) [self showCandidates:client];
}
- (void)manageWord:(NSMenuItem *)sender {
    if (owner!=self || _assistant || IsSecureEventInputEnabled()) return;
    NSUInteger index=[_session.items indexOfObjectIdenticalTo:sender.representedObject];
    if (index==NSNotFound || ![_session manage:index action:sender.tag]) { NSBeep(); return; }
    [self showCandidates:self.client];
}

- (NSMenu *)wordMenu:(NSInteger)index {
    [_session cancelRanking];
    if (_assistant || owner!=self || IsSecureEventInputEnabled() || ![_session canManage:index]) return nil;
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

- (void)showCandidates:(id<IMKTextInput>)client {
    id<CandidateSource> source = _assistant ? (id<CandidateSource>)_assistant : _session;
    if (!source.items.count || !client) {
        [self hidePalettes];
        return;
    }
    NSRect caret = caretFor(client);
    if (!panel) panel = [Panel new];
    if (owner != self) [owner hidePalettes];
    owner = self;
    __weak QingInputController *weakSelf = self;
    [panel show:source near:caret onClick:^(NSInteger index) {
        QingInputController *controller = weakSelf;
        if (!controller || owner != controller) return;
        if (controller->_assistant) {
            [controller performAction:index client:controller.client];
            return;
        }
        Session *s = controller->_session;
        if (IsSecureEventInputEnabled()) { [controller hidePalettes]; return; }
        if (s.predicting) {
            [s prepareContextIn:controller.client];
            if (!s.predicting) { [controller hidePalettes]; return; }
        }
        if (index == PreviousPage || index == NextPage) {
            [s turnPage:index == PreviousPage ? -1 : 1];
        } else if (![s choose:s.pageStart + index]) {
            return;
        } else {
            [s deliverTo:controller.client];
        }
        [controller showCandidates:controller.client];
    }];
    if (_session.predicting && !_assistant) {
        Candidate *hint=_session.items.firstObject;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,3*NSEC_PER_SEC),dispatch_get_main_queue(),^{
            QingInputController *controller=weakSelf;
            if (controller && owner==controller && controller->_session.items.firstObject==hint)
                [controller hidePalettes];
        });
    } else if (!_assistant) {
        CandidateStrip *strip=(CandidateStrip *)panel.contentView;
        strip.candidateMenu=^NSMenu *(NSInteger index) {
            QingInputController *controller=weakSelf;
            return controller ? [controller wordMenu:controller->_session.pageStart+index] : nil;
        };
    }
}

- (BOOL)handleEvent:(NSEvent *)event client:(id)sender {
    if (!sender) return NO;
    if (IsSecureEventInputEnabled()) {
        [_shift cancel];
        [_session resetContext];
        [_session breakPhrase];
        if (owner==self || _assistant || _session.raw.length) { [_session clear]; [self hidePalettes]; }
        return NO;
    }
    if (event.type==NSEventTypeFlagsChanged) {
        if (modes.tapEnabled && [_shift flags:event.modifierFlags key:event.keyCode at:event.timestamp] &&
            !_assistant && !_session.raw.length) [self changeLanguage:nil];
        return NO;
    }
    [_shift cancel];
    if (event.type != NSEventTypeKeyDown) return NO;
    NSUInteger key = event.keyCode;
    NSEventModifierFlags flags = event.modifierFlags;
    NSEventModifierFlags modifiers = flags & (NSEventModifierFlagCommand |
        NSEventModifierFlagControl | NSEventModifierFlagOption);
    if (modes.useEnglish && _session.raw.length) [self commitComposition:sender];
    if (!_session.raw.length && key == kVK_ANSI_Semicolon && modifiers == NSEventModifierFlagControl) {
        [_session resetContext];
        [_session breakPhrase];
        if (_assistant) [self hidePalettes];
        else {
            _assistant = [[AssistantBar alloc] initWithClipboard:(flags & NSEventModifierFlagShift) != 0];
            __weak QingInputController *weakSelf=self;
            _assistant.refresh=^{
                QingInputController *controller=weakSelf;
                if (!controller || controller!=owner) return;
                if (IsSecureEventInputEnabled()) [controller hidePalettes];
                else [controller showCandidates:controller.client];
            };
            [self showCandidates:sender];
        }
        return YES;
    }
    if (_assistant) {
        if (_assistant.closed && (key==kVK_Return || key==kVK_ANSI_KeypadEnter)) {
            [self hidePalettes]; return YES;
        }
        if (key == kVK_Escape) { [self hidePalettes]; return YES; }
        if (!modifiers && !_assistant.closed) {
            if ([_assistant navigate:key characters:event.characters]) {
                [self showCandidates:sender];
                return YES;
            }
            unichar c = event.characters.length == 1 ? [event.characters characterAtIndex:0] : 0;
            if (c >= '1' && c <= '0'+PageSize) {
                [self performAction:c-'1' client:sender];
                return YES;
            }
            if (key == kVK_Return || key == kVK_ANSI_KeypadEnter) {
                [self performAction:_assistant.selection-_assistant.pageStart client:sender];
                return YES;
            }
        }
        [self hidePalettes];
    }
    // Outside the explicit AI shortcut, English mode leaves all keys to the client.
    if (modes.useEnglish) return NO;
    BOOL hadPrediction=_session.predicting;
    _session.predictionsEnabled=predictions;
    [_session prepareContextIn:sender];
    if (![_session key:key characters:event.characters flags:flags]) {
        if (hadPrediction) [self hidePalettes];
        [_session resetContext];
        return NO;
    }
    [_session deliverTo:sender];
    [self showCandidates:sender];
    return YES;
}
- (void)commitComposition:(id)sender {
    [self hidePalettes];
    [_session finishIn:sender ?: self.client];
}
- (void)deactivateServer:(id)sender {
    [_shift cancel];
    [self commitComposition:sender];
    [super deactivateServer:sender];
}
- (void)inputControllerWillClose {
    [self hidePalettes];
    [super inputControllerWillClose];
}
@end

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
