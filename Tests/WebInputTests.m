#import "Controller.h"
#import <WebKit/WebKit.h>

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
            charactersIgnoringModifiers:ch isARepeat:NO keyCode:0];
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
            [ctl deactivateServer:editor];
        }
        puts("WebKit input and contenteditable: composition, space, digit, click and stale click OK");
    }
    return 0;
}
