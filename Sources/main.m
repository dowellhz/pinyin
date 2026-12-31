#import <InputMethodKit/InputMethodKit.h>
#import "Controller.h"
#import "InputProbe.h"
#if !QP_MAC_STORE
#import "Install.h"
#endif
#import <mach/mach.h>

#ifndef QINGPIN_NO_MAIN
static void measure(const char *phase) {
    struct task_vm_info info;
    mach_msg_type_number_t size = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &size) == KERN_SUCCESS) {
        printf("%s phys_footprint %.2f MiB, resident %.2f MiB\n", phase,
               info.phys_footprint / 1048576., info.resident_size / 1048576.);
    }
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSBundle *bundle = NSBundle.mainBundle;
        BOOL check = argc == 2 && !strcmp(argv[1], "--check");
#if !QP_MAC_STORE
        if (!check && !QingPinInInputMethods(bundle.bundleURL)) {
            return RunQingPinInstaller(bundle.bundleURL);
        }
#endif
        NSString *path = [bundle pathForResource:@"words" ofType:@"bin"];
        if (!path) return 1;
        Engine *engine = [[Engine alloc] initWithPath:path];
        if (!engine) return 1;

        NSString *name = [bundle objectForInfoDictionaryKey:@"InputMethodConnectionName"];
        if (check) {
            if (!name.length ||
                NSClassFromString([bundle objectForInfoDictionaryKey:@"InputMethodServerControllerClass"]) !=
                    QingInputController.class) {
                return 2;
            }
            Session *session = [[Session alloc] initWithEngine:engine];
            for (NSString *key in @[@"n", @"h", @"s", @"j", @" "]) {
                [session key:0 characters:key flags:0];
            }
            if (![session.commit isEqual:@"你好世界"] || session.raw.length) return 3;
            puts("Bundle, controller, dictionary and composition OK");
            measure("headless");
            uint32_t displays = 0;
            if (CGGetActiveDisplayList(0, NULL, &displays) != kCGErrorSuccess || !displays) {
                puts("SKIP InputMethodKit server and panel: no active display");
                return 0;
            }
#if !QP_MAC_STORE
            name = [name stringByAppendingString:@"_Check"];
#endif
        }

        SmartRanker *smart = nil;
        LearnedWords *learning = nil;
        InputModes *modes = nil;
        QuickText *shortcuts = nil;
        if (!check) {
            NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
            engine.disableEnglish = [defaults boolForKey:@"DisableEnglish"];
            engine.disableCorrections = [defaults boolForKey:@"DisableCorrections"];
            smart = [[SmartRanker alloc] initWithContents:[bundle.bundlePath stringByAppendingPathComponent:@"Contents"]];
            smart.enabled = ![defaults boolForKey:@"DisableSmartRanking"];
            BOOL predictions = [defaults boolForKey:@"PredictNext"];
            NSURL *vocabURL = QPVocabularyFileURL();
            if ([NSFileManager.defaultManager fileExistsAtPath:vocabURL.path]) {
                [engine loadVocabulary:vocabURL error:nil];
            }
            learning = [LearnedWords localStore];
            learning.paused = [defaults boolForKey:@"PauseLearning"];
            shortcuts = [QuickText new];
            shortcuts.historyEnabled = [defaults boolForKey:@"ClipboardHistory"];
            modes = [[InputModes alloc] initWithDefaults:defaults];
            [modes enter:NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier];
            [QingInputController configureSharedEngine:engine
                                                ranker:smart
                                              learning:learning
                                                 modes:modes
                                             shortcuts:shortcuts
                                           predictions:predictions];
        }

        [NSApplication sharedApplication];
        // The legacy IMK backend also derives a connection name from the bundle ID.
        NSString *identifier = bundle.bundleIdentifier;
#if !QP_MAC_STORE
        if (check) identifier = [identifier stringByAppendingString:@".check"];
#endif
#ifdef QP_INPUT_PROBE
        QPStartInputProbe();
#endif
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
                    for (NSUInteger i = 0; i < input.length; ++i) {
                        [s key:0 characters:[input substringWithRange:NSMakeRange(i, 1)] flags:0];
                    }
                }
                if (![s.items.firstObject.text isEqual:@"拼音输入法"]) return 3;
                Panel *checkPanel = [Panel new];
                [checkPanel show:s near:NSMakeRect(100, 200, 1, 20) onClick:nil];
                [checkPanel display];
                BOOL visible = NO;
                for (int attempt = 0; attempt < 20 && !visible; ++attempt) {
                    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.025]];
                    [NSApp updateWindows];
                    NSArray<NSDictionary *> *info = CFBridgingRelease(CGWindowListCopyWindowInfo(
                        kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
                    for (NSDictionary *window in info) {
                        if ([window[(__bridge NSString *)kCGWindowNumber] integerValue] == checkPanel.windowNumber) {
                            visible = YES;
                            break;
                        }
                    }
                }
                [checkPanel orderOut:nil];
                if (!visible) { fputs("Candidate window hidden\n", stderr); return 4; }
                puts("Candidate window visible");
            }
            measure("after panel");
            return 0;
        }

        ObserveInputApps(modes);
#if !QP_MAC_STORE
        if (argc == 2 && !strcmp(argv[1], "--settings")) {
            // An explicit launch can precede the first IMK client. Use the shared preferences.
            dispatch_async(dispatch_get_main_queue(), modes.openSettings);
        }
#endif
        [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationWillTerminateNotification
                                                        object:NSApp
                                                         queue:nil
                                                    usingBlock:^(__unused NSNotification *note) {
            [smart shutdown];
        }];
        [NSApp run];
        [smart shutdown];
    }
    return 0;
}
#endif
