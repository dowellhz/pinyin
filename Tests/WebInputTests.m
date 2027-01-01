#import "Controller.h"
#import <WebKit/WebKit.h>
#import <Carbon/Carbon.h>

static void spin(void) {
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
}

static id evaluate(WKWebView *web, NSString *script) {
    __block BOOL done = NO;
    __block id value = nil;
    [web evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
        assert(!error);
        value = result;
        done = YES;
    }];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    while (!done && deadline.timeIntervalSinceNow > 0) spin();
    assert(done);
    return value;
}

// Use the actual web content process for selection, marked ranges and text mutations.
@interface WebEditor : NSObject
@property(nonatomic, strong) id<NSTextInputClient> client;
@end
@implementation WebEditor
- (NSRange)selectedRange { return self.client.selectedRange; }
- (NSRange)markedRange { return self.client.markedRange; }
- (BOOL)hasMarkedText { return self.client.hasMarkedText; }
- (void)setMarkedText:(id)text selectionRange:(NSRange)selection replacementRange:(NSRange)range {
    [self.client setMarkedText:text selectedRange:selection replacementRange:range];
}
- (void)insertText:(id)text replacementRange:(NSRange)range {
    [self.client insertText:text replacementRange:range];
}
@end

static BOOL ordinaryField(void) { return NO; }

static void type(QingInputController *ctl, WebEditor *editor, NSString *keys) {
    for (NSUInteger i = 0; i < keys.length; ++i) {
        NSString *ch = [keys substringWithRange:NSMakeRange(i, 1)];
        NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0
            timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:0 context:nil characters:ch
            charactersIgnoringModifiers:ch isARepeat:NO keyCode:[ch isEqual:@"\uf702"] ? kVK_LeftArrow :
                [ch isEqual:@"\x7f"] ? kVK_Delete : 0];
        assert([ctl handleEvent:event client:editor]);
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        [NSApplication sharedApplication];
        WKWebViewConfiguration *config = [WKWebViewConfiguration new];
        config.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
        NSRect frame = NSMakeRect(0, 0, 420, 200);
        WKWebView *web = [[WKWebView alloc] initWithFrame:frame configuration:config];
        NSWindow *window = [[NSWindow alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless
            backing:NSBackingStoreBuffered defer:NO];
        window.contentView = web;
        [web loadHTMLString:@"<meta charset=utf-8><input id=plain><div contenteditable id=rich style='width:100px'></div>" baseURL:nil];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15];
        while (web.loading && deadline.timeIntervalSinceNow > 0) spin();
        assert(!web.loading);
        assert([window makeFirstResponder:web]);
        WebEditor *editor = [WebEditor new];
        editor.client = (id<NSTextInputClient>)window.firstResponder;
        QPTestSecureInputHook = ordinaryField;
        Engine *engine = [[Engine alloc] initWithPath:@(argv[1])];
        assert(engine);
        InputModes *modes = [[InputModes alloc] initWithDefaults:nil];
        modes.pairPunctuation = YES;
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine ranker:nil
            learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:modes client:(id<IMKTextInput>)editor];
        evaluate(web, @"window.starts=0;window.ends=0;"
            "document.addEventListener('compositionstart',()=>starts++);"
            "document.addEventListener('compositionend',()=>ends++);true");
        void (^previousClick)(NSInteger) = nil;
        for (NSString *field in @[@"rich", @"plain"]) {
            NSString *script = [field isEqual:@"rich"] ? @"rich.textContent" : @"plain.value";
            assert([evaluate(web, [field stringByAppendingString:@".focus();document.activeElement.id"]) isEqual:field]);
            [ctl activateServer:editor];
            spin();
            evaluate(web, @"starts=ends=0");
            type(ctl, editor, @"dandu");
            // WebKit can return NSNotFound throughout a live DOM composition.
            assert([evaluate(web, script) isEqual:@"dandu"]);
            assert([evaluate(web, @"starts===1 && ends===0") boolValue]);
            if (previousClick) {
                previousClick(0);
                assert([ctl.session.raw isEqual:@"dandu"] && [evaluate(web, script) isEqual:@"dandu"]);
            }
            type(ctl, editor, @" ");
            assert([evaluate(web, script) isEqual:@"单独"] && !editor.hasMarkedText);
            type(ctl, editor, @"nihao1");
            assert([evaluate(web, script) isEqual:@"单独你好"] && !editor.hasMarkedText);
            type(ctl, editor, @"shijie");
            previousClick = ctl.candidateClickHandler;
            assert(previousClick);
            previousClick(0);
            assert([evaluate(web, script) isEqual:@"单独你好世界"] && !editor.hasMarkedText);
            assert([evaluate(web, @"starts===3 && ends===3") boolValue]);
            type(ctl, editor, @"(");
            assert([evaluate(web, script) isEqual:@"单独你好世界（）"]);
            type(ctl, editor, @"nihao ");
            assert([evaluate(web, script) isEqual:@"单独你好世界（你好）"]);
            assert([evaluate(web, @"starts===4 && ends===4") boolValue]);
            modes.typingOptions |= QPEditPinyin | QPVertical;
            type(ctl,editor,@"nixao\uf702\uf702\x7fh");
            assert([evaluate(web,script) hasSuffix:@"nihao"]);
            type(ctl,editor,@" name@example.com dandu1");
            assert([evaluate(web,script) hasSuffix:@"你好name@example.com单独"] && !editor.hasMarkedText);
            assert([evaluate(web, @"starts===7 && ends===7") boolValue]);
            type(ctl,editor,@"nihao@\x7f ");
            assert([evaluate(web,script) hasSuffix:@"单独你好"] && !editor.hasMarkedText);
            assert([evaluate(web, @"starts===8 && ends===8") boolValue]);
            type(ctl,editor,@"an");
            NSString *candidate = ctl.session.items.firstObject.text;
            assert(candidate.length && ![candidate isEqual:@"an"]);
            type(ctl,editor,@" nihao ");
            assert([evaluate(web,script) hasSuffix:[candidate stringByAppendingString:@"你好"]]);
            assert(!editor.hasMarkedText && !ctl.session.raw.length);
            assert([evaluate(web, @"starts===10 && ends===10") boolValue]);
            type(ctl,editor,@"ang\x7f ");
            assert([evaluate(web,script) hasSuffix:candidate] && !editor.hasMarkedText);
            type(ctl,editor,@"shurufa");
            NSUInteger prefix = [[ctl.session.items valueForKey:@"text"] indexOfObject:@"输入"];
            assert(prefix < (NSUInteger)ctl.session.candidateCount && ctl.candidateClickHandler);
            ctl.candidateClickHandler((NSInteger)prefix);
            assert([evaluate(web,script) hasSuffix:@"输入fa"]);
            NSString *tail = ctl.session.items.firstObject.text;
            type(ctl,editor,@"1nihao ");
            NSString *suffix = [NSString stringWithFormat:@"输入%@你好",tail];
            assert([evaluate(web,script) hasSuffix:suffix] && !editor.hasMarkedText);
            assert([evaluate(web, @"starts===13 && ends===13") boolValue]);
            type(ctl,editor,@"mail.");
            assert([evaluate(web,script) hasSuffix:@"mail."] && !ctl.candidatesVisible);
            type(ctl,editor,@"example.com nihao ");
            assert([evaluate(web,script) hasSuffix:@"mail.example.com你好"] && !editor.hasMarkedText);
            assert([evaluate(web, @"starts===15 && ends===15") boolValue]);
            type(ctl,editor,@"shijie.");
            assert([evaluate(web,script) hasSuffix:@"世界。"] && !ctl.candidatesVisible);
            assert([evaluate(web, @"starts===16 && ends===15") boolValue]);
            type(ctl,editor,@"com ");
            assert([evaluate(web,script) hasSuffix:@"shijie.com"] && !editor.hasMarkedText);
            type(ctl,editor,@"shijie.nihao ");
            assert([evaluate(web,script) hasSuffix:@"shijie.com世界。你好"] && !editor.hasMarkedText);
            assert([evaluate(web, @"starts===17 && ends===17") boolValue]);
            [ctl deactivateServer:editor];
        }
        [ctl setSimulatesServerClientTracking:YES];
        // A page can retain the selected excerpt even when focusing the floating
        // field replaces the browser's live selection with an insertion point.
        evaluate(web, @"const excerpt=document.createElement('p');excerpt.textContent='保留这段原文';"
            "document.body.append(excerpt);plain.style.cssText='position:fixed;top:60px';"
            "getSelection().selectAllChildren(excerpt);const quote=getSelection().getRangeAt(0).cloneRange();"
            "plain.value='';plain.focus();true");
        assert([evaluate(web, @"document.activeElement===plain && quote.toString()===excerpt.textContent") boolValue]);
        [ctl activateServer:editor];
        type(ctl,editor,@"an");
        assert(ctl.candidatesVisible && [evaluate(web, @"plain.value") isEqual:@"an"]);
        type(ctl,editor,@" nihao ");
        assert([evaluate(web, @"plain.value") isEqual:@"安你好"]);
        assert([evaluate(web, @"quote.toString()") isEqual:@"保留这段原文"]);
        [ctl deactivateServer:editor];
        evaluate(web, @"getSelection().removeAllRanges();excerpt.remove();plain.removeAttribute('style');true");

        // The web process can finish composition before IMK delivers its
        // session-end callback. Never insert the old raw spelling in the new field.
        for (int scenario = 0; scenario < 4; ++scenario) {
            evaluate(web, @"plain.value='B:';rich.textContent='';rich.focus();true");
            [ctl activateServer:editor];
            type(ctl,editor,@"dandu");
            assert([evaluate(web,@"rich.textContent") isEqual:@"dandu"]);
            void (^oldClick)(NSInteger) = ctl.candidateClickHandler;
            assert(oldClick);
            if (scenario >= 2) {
                type(ctl,editor,@".c");
                assert(!ctl.candidatesVisible && [ctl.session.raw isEqual:@"dandu.c"]);
            }
            evaluate(web,@"plain.focus();plain.setSelectionRange(2,2);true");
            spin();
            if (scenario % 2) {
                [ctl deactivateServer:editor];
                [ctl activateServer:editor];
            } else {
                [ctl commitComposition:editor];
            }
            oldClick(0);
            assert([evaluate(web,@"plain.value") isEqual:@"B:"]);
            type(ctl,editor,@"nihao ");
            assert([evaluate(web,@"plain.value") isEqual:@"B:你好"]);
            [ctl deactivateServer:editor];
        }
        // The bridge receives no focus callback and exposes no marked range.
        // Simulate the system click counter independently of web content.
        for (int action = 0; action < 5; ++action) {
            evaluate(web, @"plain.value='B:';rich.textContent='';rich.focus();true");
            [ctl activateServer:editor];
            ctl.simulatedMouseDownCount = UINT32_MAX;
            type(ctl,editor,@"dandu");
            void (^click)(NSInteger) = ctl.candidateClickHandler;
            assert(click);
            if (action == 0) {
                ++ctl.simulatedMouseDownCount;
                click(0);
                assert([evaluate(web,@"rich.textContent") isEqual:@"单独"]);
            } else {
                ++ctl.simulatedMouseDownCount;
                evaluate(web,@"plain.focus();plain.setSelectionRange(2,2);true");
                spin();
                if (action == 1) {
                    type(ctl,editor,@"n");
                    assert([evaluate(web,@"plain.value") isEqual:@"B:n"]);
                } else if (action == 2) {
                    ++ctl.simulatedMouseDownCount;
                    click(0);
                } else {
                    BOOL space = action == 3;
                    NSString *key = space ? @" " : @"\x1b";
                    NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
                        modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:0 context:nil
                        characters:key charactersIgnoringModifiers:key isARepeat:NO keyCode:space ? kVK_Space : kVK_Escape];
                    assert(![ctl handleEvent:event client:editor]);
                }
                if (action != 1) assert([evaluate(web,@"plain.value") isEqual:@"B:"]);
                click(0);
                type(ctl,editor,action == 1 ? @"ihao " : @"nihao ");
                assert([evaluate(web,@"plain.value") isEqual:@"B:你好"]);
            }
            [ctl deactivateServer:editor];
        }
        puts("WebKit input and contenteditable: composition, space, digit, click and stale click OK");
    }
    return 0;
}
