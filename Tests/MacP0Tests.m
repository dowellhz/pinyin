#import "Controller.h"
#import <Carbon/Carbon.h>

// Bridge IMK's selectionRange: spelling to an actual, offscreen AppKit editor.
@interface TestEditor : NSTextView
@property(nonatomic, strong) NSUndoManager *history;
@end
@implementation TestEditor
- (NSUndoManager *)undoManager { return self.history; }
- (void)setMarkedText:(id)text selectionRange:(NSRange)selection replacementRange:(NSRange)range {
    [super setMarkedText:text selectedRange:selection replacementRange:range];
}
- (NSDictionary *)attributesForCharacterIndex:(NSInteger)index lineHeightRectangle:(NSRect *)rect {
    (void)index;
    *rect = NSMakeRect(100, 100, 1, 18);
    return @{};
}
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
