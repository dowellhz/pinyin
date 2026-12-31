#import <WebKit/WebKit.h>
#import <Carbon/Carbon.h>

// Pump AppKit events too. A run loop alone can skip IMK activation.
static void waitFor(double seconds) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (deadline.timeIntervalSinceNow > 0) {
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:[NSDate dateWithTimeIntervalSinceNow:0.01] inMode:NSDefaultRunLoopMode dequeue:YES];
        if (e) [NSApp sendEvent:e];
    }
}

static BOOL evaluate(WKWebView *web, NSString *js) {
    __block BOOL done = NO, ok = NO;
    [web evaluateJavaScript:js completionHandler:^(id result, NSError *error) {
        ok = !error && [result boolValue];
        done = YES;
    }];
    for (int i = 0; !done && i < 300; ++i) waitFor(0.01);
    return ok;
}

static BOOL selected(void) {
    TISInputSourceRef source = TISCopyCurrentKeyboardInputSource();
    if (!source) return NO;
    NSString *name = (__bridge NSString *)TISGetInputSourceProperty(source, kTISPropertyInputSourceID);
    BOOL ok = [name isEqual:@"local.inputmethod.QingPin.pinyin"];
    CFRelease(source);
    return ok;
}

// Only deliver to this application's own WebKit view. Never post global events.
static BOOL enter(NSWindow *window, WKWebView *web, NSString *field, double delay) {
    if (!evaluate(web, [NSString stringWithFormat:
            @"window.ed=document.getElementById('%@');ed.focus();window.starts=window.ends=0;"
             "document.activeElement===ed", field])) { puts("Field focus failed"); return NO; }
    waitFor(0.15);
    if (![window.firstResponder isKindOfClass:NSView.class] ||
        ![(NSView *)window.firstResponder isDescendantOf:web]) return NO;
    NSResponder *responder = window.firstResponder;
    NSTextInputContext *context = [(NSView *)responder inputContext];
    if (!context) return NO;
    [context activate];
    waitFor(0.7);
    CGKeyCode sequence[] = {kVK_ANSI_A,kVK_ANSI_N,kVK_Space,kVK_ANSI_N,kVK_ANSI_I,kVK_ANSI_H,kVK_ANSI_A,kVK_ANSI_O,kVK_Space};
    for (NSUInteger i = 0; i < sizeof(sequence)/sizeof(sequence[0]); ++i) {
        if (!NSApp.active || !window.keyWindow || !selected() || IsSecureEventInputEnabled()) {
            puts("Test window inactive, input source changed or secure input active");
            return NO;
        }
        NSResponder *view = window.firstResponder;
        if (![view isKindOfClass:NSView.class] || ![(NSView *)view isDescendantOf:web]) return NO;
        CGEventRef key = CGEventCreateKeyboardEvent(NULL, sequence[i], true);
        if (!key) return NO;
        CGEventSetFlags(key, 0);
        NSEvent *event = [NSEvent eventWithCGEvent:key];
        CFRelease(key);
        if (!event || view != responder) { puts("Responder changed"); return NO; }
        if (i == 0) printf("Input context object stable %d\n", [(NSView *)view inputContext] == context);
        [context handleEvent:event];
        waitFor(delay);
    }
    waitFor(0.4);
    printf("started %d Latin %d\n",evaluate(web,@"starts>0"), evaluate(web,@"/[a-z]/i.test(ed.value ?? ed.textContent)"));
    BOOL composed = evaluate(web, @"starts===2 && ends===2");
    BOOL chinese = evaluate(web, @"/^[\\u3400-\\u9fff]{2,}$/.test(ed.value ?? ed.textContent)");
    printf("%s: two compositions %d, committed Chinese %d\n",field.UTF8String, composed, chinese);

    return composed && chinese;
}

int main(void) {
    @autoreleasepool {
        setbuf(stdout, NULL);
        [NSApplication sharedApplication];
        if (!selected() || IsSecureEventInputEnabled()) { puts("Check IME selection"); return 2; }
        NSRunningApplication *previous = NSWorkspace.sharedWorkspace.frontmostApplication;
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp finishLaunching];
        NSRect rect = NSMakeRect(0,0,420,160);
        NSWindow *window = [[NSWindow alloc] initWithContentRect:rect styleMask:NSWindowStyleMaskTitled
                                                       backing:NSBackingStoreBuffered defer:NO];
        window.title = @"字在 · 本地网页输入测试";
        WKWebViewConfiguration *config = [WKWebViewConfiguration new];
        config.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
        WKWebView *web = [[WKWebView alloc] initWithFrame:rect configuration:config];
        window.contentView = web;
        [web loadHTMLString:@"<meta charset=utf-8><p id=quote>请选择本行文字</p><div contenteditable id=rich></div>"
             "<input id=ask style='position:fixed;bottom:10px'><script>"
             "document.addEventListener('compositionstart',()=>window.starts++);"
             "document.addEventListener('compositionend',()=>window.ends++);</script>" baseURL:nil];
        for (int i = 0; web.loading && i < 500; ++i) waitFor(0.02);
        [window center];
        [window makeKeyAndOrderFront:nil];
        [window makeFirstResponder:web];
        [NSApp activateIgnoringOtherApps:YES];
        for (int i = 0; i < 30 && !NSApp.active; ++i) {
            waitFor(0.1);
        }
        [window makeKeyAndOrderFront:nil];
        waitFor(0.3);
        [window makeFirstResponder:web];
        @try {
            BOOL rich = enter(window,web,@"rich",0.09);
            BOOL quote = evaluate(web, @"getSelection().selectAllChildren(document.getElementById('quote'));"
                                        "getSelection().toString().length>0");
            BOOL ask = quote && enter(window,web,@"ask",0.02);
            if (rich && ask) puts("Desktop WebKit PASS");
            return rich && ask ? 0 : 1;
        } @finally {
            [window orderOut:nil];
            if (NSApp.active) [previous activateWithOptions:0];
        }
    }
}
