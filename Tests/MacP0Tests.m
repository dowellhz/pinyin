#import "Controller.h"
#import <Carbon/Carbon.h>

// Bridge IMK's selectionRange: spelling to an actual, offscreen AppKit editor.
@interface TestEditor : NSTextView
@property(nonatomic, strong) NSUndoManager *history;
@property(nonatomic) NSUInteger caretQueries;
@end
@implementation TestEditor
- (NSUndoManager *)undoManager { return self.history; }
- (void)setMarkedText:(id)text selectionRange:(NSRange)selection replacementRange:(NSRange)range {
    [super setMarkedText:text selectedRange:selection replacementRange:range];
}
- (NSDictionary *)attributesForCharacterIndex:(NSInteger)index lineHeightRectangle:(NSRect *)rect {
    (void)index;
    ++_caretQueries;
    *rect = NSMakeRect(100, 100, 1, 18);
    return @{};
}
@end

// Exercise the real mode tip without displaying a candidate panel for every edit.
@interface TipController : QingInputController
@property(nonatomic) BOOL showingTip;
@end
@implementation TipController
- (BOOL)isHeadlessTest { return !self.showingTip; }
@end

@interface QingInputController (MenuTests)
- (NSMenu *)wordMenu:(NSInteger)index;
@end

static BOOL ordinaryField(void) { return NO; }

static void press(QingInputController *ctl, TestEditor *view, NSString *keys) {
    for (NSUInteger i = 0; i < keys.length; ++i) {
        NSString *ch = [keys substringWithRange:NSMakeRange(i, 1)];
        unsigned short code = [ch isEqual:@"\e"] ? kVK_Escape : [ch isEqual:@"\x7f"] ? kVK_Delete : 0;
        NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0
            timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:0 context:nil characters:ch
            charactersIgnoringModifiers:ch isARepeat:NO keyCode:code];
        assert([ctl handleEvent:event client:view]);
    }
}

static void checkSelection(Engine *engine, NSString *source, NSRange range, BOOL rich) {
    TestEditor *view = [[TestEditor alloc] initWithFrame:NSMakeRect(0, 0, 600, 200)];
    view.richText = rich;
    view.string = source;
    view.selectedRange = range;
    view.history = [NSUndoManager new];
    view.allowsUndo = YES;
    QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine ranker:nil
        learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id<IMKTextInput>)view];
    [ctl activateServer:view];
    if (!range.length) {
        press(ctl, view, @"ni\x7f\x7f");
        assert(!view.hasMarkedText && [view.string isEqual:source]);
        press(ctl, view, @"dandu\e");
        assert(!view.hasMarkedText && [view.string isEqual:source]);
    }
    [view breakUndoCoalescing];
    [view.history removeAllActions];
    press(ctl, view, @"nihao");
    assert(view.hasMarkedText && view.markedRange.location == range.location);
    press(ctl, view, @" ");
    NSString *expected = [source stringByReplacingCharactersInRange:range withString:@"你好"];
    assert([view.string isEqual:expected] && !view.hasMarkedText);
    assert(NSEqualRanges(view.selectedRange, NSMakeRange(range.location + 2, 0)));
    [view breakUndoCoalescing];
    assert(view.history.canUndo);
    [view.history undo];
    assert([view.string isEqual:source] && !view.hasMarkedText);
    [view.history redo];
    assert([view.string isEqual:expected] && !view.hasMarkedText);
    view.selectedRange = NSMakeRange(expected.length, 0);
    press(ctl, view, @"nhsj1");
    assert([view.string isEqual:[expected stringByAppendingString:@"你好世界"]] && !view.hasMarkedText);
    [ctl deactivateServer:view];
}

static BOOL key(QingInputController *ctl, TestEditor *view, unsigned short code, NSString *ch, NSUInteger flags) {
    NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:flags
        timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:0 context:nil characters:ch
        charactersIgnoringModifiers:ch isARepeat:NO keyCode:code];
    return [ctl handleEvent:event client:view];
}

static void tapShift(TipController *ctl, TestEditor *view) {
    NSUInteger before = view.caretQueries;
    ctl.showingTip = YES;
    for (int down = 1; down >= 0; --down) {
        NSEvent *event = [NSEvent keyEventWithType:NSEventTypeFlagsChanged location:NSZeroPoint
            modifierFlags:down ? NSEventModifierFlagShift : 0 timestamp:NSProcessInfo.processInfo.systemUptime
            windowNumber:0 context:nil characters:@"" charactersIgnoringModifiers:@"" isARepeat:NO keyCode:kVK_Shift];
        [ctl handleEvent:event client:view];
    }
    ctl.showingTip = NO;
    assert(view.caretQueries == before);
}

static void checkSwitching(Engine *engine) {
    TestEditor *a = [[TestEditor alloc] initWithFrame:NSMakeRect(0,0,480,180)];
    TestEditor *b = [[TestEditor alloc] initWithFrame:a.frame];
    InputModes *modes = [[InputModes alloc] initWithDefaults:nil];
    modes.remember = YES;
    TipController *ctl = [[TipController alloc] initForTestingWithEngine:engine ranker:nil
        learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:modes client:(id<IMKTextInput>)a];
    [modes enter:@"example.first"];
    [ctl activateServer:a];
    tapShift(ctl,a);
    assert(modes.useEnglish && !key(ctl,a,kVK_ANSI_N,@"n",0));
    tapShift(ctl,a);
    assert(!modes.useEnglish);
    NSTimeInterval start = NSProcessInfo.processInfo.systemUptime;
    press(ctl,a,@"n");
    double elapsed = (NSProcessInfo.processInfo.systemUptime - start) * 1000;
    assert(a.hasMarkedText && [a.string isEqual:@"n"] && a.caretQueries > 0);
    press(ctl,a,@"ihao ");
    tapShift(ctl,a);
    [ctl deactivateServer:a];
    [modes enter:@"example.second"];
    [ctl activateServer:b];
    assert(!modes.useEnglish);
    press(ctl,b,@"n\e");
    assert(!b.hasMarkedText && !b.string.length);
    press(ctl,b,@"nihao shijie ");
    [ctl deactivateServer:b];
    [modes enter:@"example.first"];
    [ctl activateServer:a];
    assert(modes.useEnglish && !key(ctl,a,kVK_ANSI_N,@"n",0));
    tapShift(ctl,a);
    press(ctl,a,@"shijie ");
    assert([a.string isEqual:@"你好世界"] && [b.string isEqual:@"你好世界"]);
    assert(!a.hasMarkedText && !b.hasMarkedText);
    [ctl deactivateServer:a];
    printf("PASS Shift tip without caret IPC, first key %.2f ms, app switches and consecutive commits\n",elapsed);
}

static void checkDomains(Engine *engine) {
    TestEditor *view = [[TestEditor alloc] initWithFrame:NSMakeRect(0,0,480,180)];
    InputModes *modes = [[InputModes alloc] initWithDefaults:nil];
    [modes enter:@"example.editor"];
    QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine ranker:nil
        learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:modes client:(id<IMKTextInput>)view];
    [ctl activateServer:view];
    for (NSString *address in @[@"shijie.com",@"nh.com",@"nihao.com.cn",@"api.example.org:8080/a?x=2",
                               @"dev.example.org",@"zhang.s+2@example.org",
                               @"docs.example.net",@"example.com",@"report.pdf",@"xian.cn",@"shuju.csv",
                               @"nihao.org/path",@"test@example.org"]) {
        press(ctl,view,address);
        assert(view.hasMarkedText && [view.string isEqual:address]);
        press(ctl,view,@" ");
        assert(!view.hasMarkedText && [view.string isEqual:address]);
        view.string = @"";
    }
    assert(![ctl.session.learning managedWordsMatching:@""].count);
    press(ctl,view,@"nh.com");
    assert(key(ctl,view,kVK_Return,@"\r",0));
    assert(!view.hasMarkedText && [view.string isEqual:@"nh.com"]);
    view.string = @"";
    press(ctl,view,@"shijie.");
    assert(view.hasMarkedText && [view.string isEqual:@"世界。"] && !ctl.session.items.count);
    press(ctl,view,@"com");
    assert([view.string isEqual:@"shijie.com"]);
    press(ctl,view,@"\x7f\x7f\x7f\x7f");
    assert([ctl.session.raw isEqual:@"shijie"] && ctl.session.items.count);
    press(ctl,view,@".co\e");
    assert(!view.hasMarkedText && !view.string.length);
    assert(![ctl.session.learning managedWordsMatching:@""].count);
    press(ctl,view,@"shijie.nihao ");
    assert([view.string isEqual:@"世界。你好"] && !view.hasMarkedText);
    press(ctl,view,@"nihao.shijie ");
    assert([view.string hasSuffix:@"你好。世界"] && !view.hasMarkedText);
    press(ctl,view,@"nihao. ");
    assert([view.string hasSuffix:@"你好。"] && !view.hasMarkedText);
    press(ctl,view,@"nihao.n%");
    assert([view.string hasSuffix:@"你好。n%"] && !view.hasMarkedText);
    press(ctl,view,@"nihao.aihao ");
    assert([view.string hasSuffix:@"你好。爱好"] && !view.hasMarkedText);
    press(ctl,view,@"nihao,");
    assert([view.string hasSuffix:@"你好，"] && !view.hasMarkedText);
    press(ctl,view,@"zhang\x60" @".san+2@example.org ");
    assert([view.string hasSuffix:@"zhang.san+2@example.org"]);
    press(ctl,view,@"xian.\x60" @"unknown ");
    assert([view.string hasSuffix:@"xian.unknown"]);
    modes.typingOptions &= ~QPSmartASCII;
    press(ctl,view,@"nihao.");
    assert([view.string hasSuffix:@"你好。"] && !view.hasMarkedText);
    [ctl deactivateServer:view];
    puts("PASS domain and filename detection, Chinese continuation, overrides, backspace and cancellation");
}

static void checkEditing(Engine *engine) {
    TestEditor *view = [[TestEditor alloc] initWithFrame:NSMakeRect(0,0,480,180)];
    InputModes *modes = [[InputModes alloc] initWithDefaults:nil];
    modes.typingOptions = QPEditPinyin | QPSmartASCII | QPVertical | QPCornerQuotes | QPAutoSpace;
    [modes enter:@"example.editor"];
    QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine ranker:nil
        learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:modes client:(id<IMKTextInput>)view];
    [ctl activateServer:view];
    press(ctl,view,@"nixao");
    assert(key(ctl,view,kVK_LeftArrow,@"\uf702",0));
    assert(key(ctl,view,kVK_LeftArrow,@"\uf702",0));
    assert(view.selectedRange.location == 3);
    press(ctl,view,@"\x7fh");
    assert([ctl.session.raw isEqual:@"nihao"] && view.selectedRange.location == 3);
    press(ctl,view,@" ");
    assert([view.string isEqual:@"你好"]);
    press(ctl,view,@"mac");
    assert(key(ctl,view,kVK_Return,@"\r",0));
    press(ctl,view,@"shijie ");
    assert([view.string isEqual:@"你好 mac 世界"]);
    press(ctl,view,@"\"nihao ");
    assert([view.string hasSuffix:@"「你好」"]);
    press(ctl,view,@"chakanip ");
    assert([view.string hasSuffix:@"查看 IP"]);
    press(ctl,view,@"name@example.com ");
    assert([view.string hasSuffix:@"name@example.com"] && !view.hasMarkedText);
    press(ctl,view,@"https://example.com/v1.2?a=3 ");
    assert([view.string hasSuffix:@"https://example.com/v1.2?a=3"]);
    press(ctl,view,@"www.example.org\e");
    assert(!view.hasMarkedText && [view.string hasSuffix:@"?a=3"]);
    press(ctl,view,@"\x60" @"a.b+2@example.com ");
    assert([view.string hasSuffix:@"a.b+2@example.com"]);
    press(ctl,view,@"mail");
    assert(key(ctl,view,kVK_ANSI_Period,@".",0));
    assert(view.hasMarkedText && [view.string hasSuffix:@"mail."] && !ctl.session.items.count);
    press(ctl,view,@"example.com ");
    assert([view.string hasSuffix:@"mail.example.com"] && !view.hasMarkedText);
    press(ctl,view,@"mail.example.org\e");
    assert([view.string hasSuffix:@"mail.example.com"] && !view.hasMarkedText);
    for (NSString *trigger in @[@"nihao@",@"www.",@"mail.",@"http:",@"https:",@"ftp:"]) {
        press(ctl,view,trigger);
        press(ctl,view,@"x\x7f");
        assert(!ctl.session.items.count && [ctl.session.raw isEqual:trigger]);
        press(ctl,view,@"\x7f");
        assert(ctl.session.items.count && [ctl.session.raw isEqual:[trigger substringToIndex:trigger.length-1]]);
        press(ctl,view,@"\e");
    }
    modes.pagingKeys |= QPPageCommaPeriod;
    for (NSString *input in @[@"shi",@"mail"]) {
        if ([input isEqual:@"mail"]) modes.typingOptions &= ~QPSmartASCII;
        press(ctl,view,input);
        assert(key(ctl,view,kVK_ANSI_Period,@".",0));
        assert([ctl.session.raw isEqual:input] && ctl.session.pageStart == ctl.session.candidateCount);
        press(ctl,view,@"\e");
    }
    modes.typingOptions |= QPSmartASCII;
    modes.pagingKeys = QPPageDefault;
    press(ctl,view,@"\x60" @"nihao@\x7f ");
    assert([view.string hasSuffix:@"nihao"] && !view.hasMarkedText);
    press(ctl,view,@"nihao");
    assert(key(ctl,view,kVK_ANSI_2,@"@",NSEventModifierFlagShift));
    press(ctl,view,@"\x7f ");
    assert([view.string hasSuffix:@"你好"] && !view.hasMarkedText);
    NSUInteger start = view.selectedRange.location;
    press(ctl,view,@"nihao");
    assert(key(ctl,view,kVK_LeftArrow,@"\uf702",0));
    assert(key(ctl,view,kVK_ANSI_A,@"A",NSEventModifierFlagShift));
    assert([ctl.session.raw isEqual:@"nihaAo"] && view.selectedRange.location == start + 5);
    press(ctl,view,@"\x7f ");
    assert([view.string hasSuffix:@"你好你好"] && !view.hasMarkedText);
    assert(!key(ctl,view,kVK_ANSI_3,@"3",0));
    assert(!key(ctl,view,kVK_ANSI_Period,@".",0));
    NSEventModifierFlags chord = NSEventModifierFlagControl | NSEventModifierFlagShift;
    modes.spelling = QPNatural;
    assert(key(ctl,view,kVK_ANSI_P,@"P",chord) && modes.spelling == QPFullPinyin);
    assert(key(ctl,view,kVK_ANSI_P,@"P",chord) && modes.spelling == QPNatural);
    modes.spelling = QPFullPinyin;
    press(ctl,view,@"shi");
    assert(!key(ctl,view,kVK_ANSI_P,@"P",chord) && modes.spelling == QPFullPinyin);
    assert(ctl.session.vertical && !ctl.session.expanded);
    NSMenu *menu = [ctl wordMenu:0];
    assert([menu itemWithTitle:@"添加到扩展词库…"] && [menu itemWithTitle:@"存为快捷短语…"]);
    assert(key(ctl,view,kVK_DownArrow,@"\uf701",0));
    assert(ctl.session.pageStart == ctl.session.candidateCount && !ctl.session.expanded);
    NSString *expected = ctl.session.items[ctl.session.pageStart].text;
    press(ctl,view,@"1");
    assert([view.string hasSuffix:expected]);
    [ctl deactivateServer:view];
    puts("PASS AppKit editing, spacing, quotes, literal email/URL, spelling shortcuts and vertical paging");
}

static void checkPunctuation(Engine *engine) {
    TestEditor *view = [[TestEditor alloc] initWithFrame:NSMakeRect(0,0,480,180)];
    InputModes *modes = [[InputModes alloc] initWithDefaults:nil];
    modes.pairPunctuation = YES;
    [modes enter:@"example.test"];
    QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine ranker:nil
        learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:modes client:(id<IMKTextInput>)view];
    [ctl activateServer:view];
    NSEvent *toggle = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:NSEventModifierFlagControl
        timestamp:1 windowNumber:0 context:nil characters:@"." charactersIgnoringModifiers:@"." isARepeat:NO keyCode:kVK_ANSI_Period];
    press(ctl,view,@"(");
    assert([view.string isEqual:@"（）"] && view.hasMarkedText && view.selectedRange.location == 1);
    assert(![ctl handleEvent:toggle client:view] && !modes.usesEnglishPunctuation);
    press(ctl,view,@"nihao ");
    assert([view.string isEqual:@"（你好）"] && !view.hasMarkedText);
    press(ctl,view,@"\"\e[\x7f");
    assert([view.string isEqual:@"（你好）"] && !view.hasMarkedText);
    press(ctl,view,@"\"xi'an1");
    assert([view.string isEqual:@"（你好）“西安”"] && !view.hasMarkedText);
    press(ctl,view,@"<shijie");
    assert(ctl.candidateClickHandler);
    ctl.candidateClickHandler(0);
    assert([view.string hasSuffix:@"《世界》"] && !view.hasMarkedText);
    assert([ctl handleEvent:toggle client:view] && modes.englishPunctuation);
    press(ctl,view,@"nihao!");
    assert([view.string hasSuffix:@"你好!"]);
    modes.appPunctuation = QPPunctuationEnglish;
    assert([ctl handleEvent:toggle client:view] && modes.englishPunctuation && !modes.usesEnglishPunctuation);
    modes.punctuationShortcut = NO;
    assert(![ctl handleEvent:toggle client:view]);

    modes.spelling = QPFlypy;
    press(ctl,view,@"n");
    modes.spelling = QPNatural;
    press(ctl,view,@"ihc nihk ");
    assert([view.string hasSuffix:@"你好你好"] && !view.hasMarkedText);
    modes.spelling = QPFullPinyin;
    modes.quickPick = YES;
    for (NSString *key in @[@";",@"/"]) {
        press(ctl,view,@"shi");
        NSString *word = ctl.session.items[[key isEqual:@";"] ? 1 : 2].text;
        press(ctl,view,key);
        assert([view.string hasSuffix:word] && !view.hasMarkedText);
    }
    puts("PASS controller spelling change between compositions and quick picks");
    [ctl deactivateServer:view];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        [NSApplication sharedApplication];
        QPTestSecureInputHook = ordinaryField;
        Engine *engine = [[Engine alloc] initWithPath:@(argv[1])];
        assert(engine);
        checkSwitching(engine);
        checkDomains(engine);
        checkEditing(engine);
        checkPunctuation(engine);
        NSString *source = @"甲abc中e\u0301𠀀👨‍👩‍👧‍👦\n乙";
        for (int rich = 0; rich < 2; ++rich) {
            for (NSString *target in @[@"abc", @"中", @"e\u0301", @"𠀀", @"👨‍👩‍👧‍👦", @"\n"]) {
                NSRange r = [source rangeOfString:target];
                assert(r.location != NSNotFound);
                checkSelection(engine, source, r, rich);
                checkSelection(engine, source, NSMakeRange(r.location, 0), rich);
            }
            checkSelection(engine, source, NSMakeRange(0, 0), rich);
            checkSelection(engine, source, NSMakeRange(source.length, 0), rich);
        }
        puts("AppKit plain/rich text: 28 selection, commit, undo, redo and next-input cases OK");
    }
    return 0;
}
