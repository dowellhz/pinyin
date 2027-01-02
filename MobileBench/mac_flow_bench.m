// mac_flow_bench.m: Live cross-IME macOS human-cadence fluency & error-recovery benchmark.
// Drives installed macOS IMEs (QingPin, Sogou, Baidu, WeType, Apple Pinyin) through a private
// NSTextView's NSTextInputContext at realistic human inter-key intervals, measuring synchronous
// host-IPC keystroke latency (P50/P95/P99/Max & 120Hz/60Hz frame hitches), blind-typo zero-backspace
// auto-rescue, mid-clause Backspace recovery, and one-shot Spacebar commit accuracy.
#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static double monoMs(void) {
    return NSProcessInfo.processInfo.systemUptime * 1000.0;
}

typedef struct {
    uint64_t state;
} MacFlowRNG;

static inline uint64_t rngNext(MacFlowRNG *r) {
    uint64_t x = r->state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    r->state = x;
    return x * 2685821657736338717ULL;
}

static inline double rngUnit(MacFlowRNG *r) {
    return (double)(rngNext(r) >> 11) * (1.0 / 9007199254740992.0);
}

static inline int rngRange(MacFlowRNG *r, int lo, int hiInclusive) {
    if (hiInclusive <= lo) return lo;
    return lo + (int)(rngNext(r) % (uint32_t)(hiInclusive - lo + 1));
}

static int compareDoubles(const void *a, const void *b) {
    double da = *(const double *)a, db = *(const double *)b;
    return (da < db) ? -1 : (da > db ? 1 : 0);
}

static double percentileSorted(const double *sorted, size_t n, double p) {
    if (!n) return 0.0;
    double idx = p * (double)(n - 1);
    size_t lo = (size_t)idx;
    size_t hi = (lo + 1 < n) ? (lo + 1) : lo;
    double frac = idx - (double)lo;
    return sorted[lo] * (1.0 - frac) + sorted[hi] * frac;
}

static BOOL isPureHan(NSString *s) {
    if (!s.length) return NO;
    for (NSUInteger i = 0; i < s.length; ++i) {
        unichar c = [s characterAtIndex:i];
        if (c < 0x4e00 || c > 0x9fff) return NO;
    }
    return YES;
}

static int keyCodeForLowerLetter(char c) {
    static const int kMap[26] = {
        /* a */ 0,  /* b */ 11, /* c */ 8,  /* d */ 2,  /* e */ 14,
        /* f */ 3,  /* g */ 5,  /* h */ 4,  /* i */ 34, /* j */ 38,
        /* k */ 40, /* l */ 37, /* m */ 46, /* n */ 45, /* o */ 31,
        /* p */ 35, /* q */ 12, /* r */ 15, /* s */ 1,  /* t */ 17,
        /* u */ 32, /* v */ 9,  /* w */ 13, /* x */ 7,  /* y */ 16,
        /* z */ 6
    };
    if (c < 'a' || c > 'z') return -1;
    return kMap[c - 'a'];
}

static int handForKey(char c) {
    switch (c) {
        case 'q': case 'w': case 'e': case 'r': case 't':
        case 'a': case 's': case 'd': case 'f': case 'g':
        case 'z': case 'x': case 'c': case 'v': case 'b':
            return 0;
        default:
            return 1;
    }
}

static char pickQwertyNeighbor(char c, MacFlowRNG *rng) {
    static const char *kNeighbors[26] = {
        "ssswwwqzx", "vvvnnngh", "xxxvvvdf", "sssfffercx", "wwwrrrsd",
        "dddgggrtcv", "fffhhhtyvb", "gggjjjyubn", "uuuooojk", "hhhkkkuinm",
        "jjjllliom", "kkkpo", "nnnkkj", "bbbmmmhj", "iiippplk",
        "oool", "wwwas", "eeetttdf", "aaadddwezx", "rrryyyfg",
        "yyyiiihj", "cccbbbfg", "qqqeeeas", "zzzcccsd", "tttuuugh", "xxxas"
    };
    if (c < 'a' || c > 'z') return c;
    const char *pool = kNeighbors[c - 'a'];
    return pool[rngRange(rng, 0, (int)strlen(pool) - 1)];
}

static BOOL applyPhoneticOrAbbrev(NSMutableString *s, NSUInteger pos, MacFlowRNG *rng) {
    NSUInteger n = s.length;
    if (pos + 2 <= n) {
        NSString *two = [s substringWithRange:NSMakeRange(pos, 2)];
        if ([two isEqualToString:@"zh"] || [two isEqualToString:@"ch"] || [two isEqualToString:@"sh"]) {
            [s deleteCharactersInRange:NSMakeRange(pos + 1, 1)];
            return YES;
        }
    }
    if (pos + 3 <= n) {
        NSString *three = [s substringWithRange:NSMakeRange(pos, 3)];
        if ([three isEqualToString:@"ing"] || [three isEqualToString:@"eng"] || [three isEqualToString:@"ang"]) {
            [s deleteCharactersInRange:NSMakeRange(pos + 2, 1)];
            return YES;
        }
    }
    unichar c = [s characterAtIndex:pos];
    if ((c == 'z' || c == 'c' || c == 's') && (pos + 1 >= n || [s characterAtIndex:pos + 1] != 'h')) {
        [s insertString:@"h" atIndex:pos + 1];
        return YES;
    }
    if (c == 'n' && pos + 1 < n) {
        unichar nx = [s characterAtIndex:pos + 1];
        if (nx == 'a' || nx == 'e' || nx == 'i' || nx == 'o' || nx == 'u') {
            [s replaceCharactersInRange:NSMakeRange(pos, 1) withString:@"l"];
            return YES;
        }
    }
    if (n >= 6 && pos > 0 && pos + 1 < n && (c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u')) {
        unichar prev = [s characterAtIndex:pos - 1];
        if (prev != 'a' && prev != 'e' && prev != 'i' && prev != 'o' && prev != 'u' && rngUnit(rng) < 0.7) {
            [s deleteCharactersInRange:NSMakeRange(pos, 1)];
            return YES;
        }
    }
    return NO;
}

typedef enum {
    CaseClean = 0,
    CaseBlindTypo = 1,
    CaseMidBackspace = 2
} CaseMode;

@interface LiveFlowCase : NSObject
@property(nonatomic, copy) NSString *caseId;
@property(nonatomic, copy) NSString *cleanKeys;
@property(nonatomic, copy) NSString *typedKeys;
@property(nonatomic, copy) NSString *target;
@property(nonatomic) CaseMode mode;
@property(nonatomic) int errPos;
@property(nonatomic) int stopAt;
@property(nonatomic, copy) NSString *typoTag;
@end

@implementation LiveFlowCase
@end

static NSArray<LiveFlowCase *> *buildBalancedCases(NSArray<NSString *> *tsvPaths, int perModeCount, uint64_t seed) {
    NSMutableArray<NSDictionary *> *shortPool = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *longPool = [NSMutableArray array];
    for (NSString *path in tsvPaths) {
        NSString *txt = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        if (!txt) continue;
        for (NSString *line in [txt componentsSeparatedByString:@"\n"]) {
            if (!line.length || [line hasPrefix:@"id\t"]) continue;
            NSArray<NSString *> *f = [line componentsSeparatedByString:@"\t"];
            if (f.count < 5) continue;
            NSString *context = f[2];
            if (context.length > 0) continue; // Keep context-free base pool so all IMEs start fairly
            NSString *clean = (f.count >= 7 && f[6].length > 0) ? f[6] : f[3];
            NSString *target = f[4];
            if (clean.length < 6 || clean.length > 36 || !isPureHan(target)) continue;
            BOOL okAscii = YES;
            for (NSUInteger i = 0; i < clean.length; ++i) {
                unichar c = [clean characterAtIndex:i];
                if (c < 'a' || c > 'z') { okAscii = NO; break; }
            }
            if (!okAscii) continue;
            NSDictionary *item = @{@"id": f[0], @"clean": clean, @"target": target};
            if (target.length >= 7) [longPool addObject:item];
            else if (target.length >= 3) [shortPool addObject:item];
        }
    }
    if (!shortPool.count || !longPool.count) return @[];

    MacFlowRNG rng = { .state = seed ? seed : 20270102ULL };
    int total = perModeCount * 3;
    NSMutableArray<LiveFlowCase *> *cases = [NSMutableArray arrayWithCapacity:(NSUInteger)total];
    int sIdx = 0, lIdx = 0;
    for (int i = 0; i < total; ++i) {
        BOOL pickLong = (i % 2 == 1);
        NSDictionary *row = pickLong ? longPool[(NSUInteger)(lIdx++ * 7) % longPool.count]
                                     : shortPool[(NSUInteger)(sIdx++ * 11) % shortPool.count];
        LiveFlowCase *c = [LiveFlowCase new];
        c.caseId = row[@"id"];
        c.cleanKeys = row[@"clean"];
        c.target = row[@"target"];
        CaseMode mode = (CaseMode)(i % 3);
        c.mode = mode;

        if (mode == CaseClean) {
            c.typedKeys = c.cleanKeys;
            c.errPos = -1;
            c.stopAt = -1;
            c.typoTag = @"clean";
            [cases addObject:c];
            continue;
        }

        NSMutableString *mut = [c.cleanKeys mutableCopy];
        int n = (int)mut.length;
        int pos = rngRange(&rng, 1, MAX(1, n - 2));
        double u = rngUnit(&rng);
        NSString *tag = @"sub";
        if (mode == CaseMidBackspace) {
            // Physical slip noticed mid-word (substitution / insertion / transposition)
            if (u < 0.60) {
                char orig = (char)[mut characterAtIndex:(NSUInteger)pos];
                char rep = pickQwertyNeighbor(orig, &rng);
                [mut replaceCharactersInRange:NSMakeRange((NSUInteger)pos, 1)
                                   withString:[NSString stringWithFormat:@"%c", rep]];
                tag = @"sub";
            } else if (u < 0.82) {
                char orig = (char)[mut characterAtIndex:(NSUInteger)pos];
                char extra = pickQwertyNeighbor(orig, &rng);
                [mut insertString:[NSString stringWithFormat:@"%c", extra] atIndex:(NSUInteger)pos + 1];
                pos = pos + 1;
                tag = @"ins";
            } else if (pos + 1 < n && [mut characterAtIndex:(NSUInteger)pos] != [mut characterAtIndex:(NSUInteger)pos + 1]) {
                unichar c0 = [mut characterAtIndex:(NSUInteger)pos];
                unichar c1 = [mut characterAtIndex:(NSUInteger)pos + 1];
                [mut replaceCharactersInRange:NSMakeRange((NSUInteger)pos, 2)
                                   withString:[NSString stringWithFormat:@"%C%C", c1, c0]];
                tag = @"trans";
            } else {
                char orig = (char)[mut characterAtIndex:(NSUInteger)pos];
                char rep = pickQwertyNeighbor(orig, &rng);
                [mut replaceCharactersInRange:NSMakeRange((NSUInteger)pos, 1)
                                   withString:[NSString stringWithFormat:@"%c", rep]];
                tag = @"sub";
            }
            c.typedKeys = mut;
            c.errPos = pos;
            c.stopAt = MIN((int)mut.length, pos + 1 + rngRange(&rng, 0, 2));
            c.typoTag = tag;
        } else {
            // Blind typo typed all the way to Spacebar without Backspace
            if (u < 0.42) {
                char orig = (char)[mut characterAtIndex:(NSUInteger)pos];
                char rep = pickQwertyNeighbor(orig, &rng);
                [mut replaceCharactersInRange:NSMakeRange((NSUInteger)pos, 1)
                                   withString:[NSString stringWithFormat:@"%c", rep]];
                tag = @"sub";
            } else if (u < 0.60 && n >= 6) {
                [mut deleteCharactersInRange:NSMakeRange((NSUInteger)pos, 1)];
                tag = @"omit";
            } else if (u < 0.77 && applyPhoneticOrAbbrev(mut, (NSUInteger)pos, &rng)) {
                tag = @"phonetic";
            } else if (u < 0.90) {
                char orig = (char)[mut characterAtIndex:(NSUInteger)pos];
                char extra = pickQwertyNeighbor(orig, &rng);
                [mut insertString:[NSString stringWithFormat:@"%c", extra] atIndex:(NSUInteger)pos + 1];
                tag = @"ins";
            } else if (pos + 1 < n && [mut characterAtIndex:(NSUInteger)pos] != [mut characterAtIndex:(NSUInteger)pos + 1]) {
                unichar c0 = [mut characterAtIndex:(NSUInteger)pos];
                unichar c1 = [mut characterAtIndex:(NSUInteger)pos + 1];
                [mut replaceCharactersInRange:NSMakeRange((NSUInteger)pos, 2)
                                   withString:[NSString stringWithFormat:@"%C%C", c1, c0]];
                tag = @"trans";
            } else {
                char orig = (char)[mut characterAtIndex:(NSUInteger)pos];
                char rep = pickQwertyNeighbor(orig, &rng);
                [mut replaceCharactersInRange:NSMakeRange((NSUInteger)pos, 1)
                                   withString:[NSString stringWithFormat:@"%c", rep]];
                tag = @"sub";
            }
            c.typedKeys = mut;
            c.errPos = pos;
            c.stopAt = -1;
            c.typoTag = tag;
        }
        [cases addObject:c];
    }
    return cases;
}

static void pumpAppEvents(double seconds) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (end.timeIntervalSinceNow > 0.0003) {
        NSEvent *ev = [NSApp nextEventMatchingMask:NSEventMaskAny
                                         untilDate:end
                                            inMode:NSDefaultRunLoopMode
                                           dequeue:YES];
        if (ev) [NSApp sendEvent:ev];
    }
}

static NSString *sourceIDOf(TISInputSourceRef src) {
    if (!src) return @"";
    CFStringRef s = TISGetInputSourceProperty(src, kTISPropertyInputSourceID);
    return s ? [(__bridge NSString *)s copy] : @"";
}

static NSString *bundleIDOf(TISInputSourceRef src) {
    if (!src) return @"";
    CFStringRef s = TISGetInputSourceProperty(src, kTISPropertyBundleID);
    return s ? [(__bridge NSString *)s copy] : @"";
}

static TISInputSourceRef findEnabledSource(NSString *alias, NSString **outLabel, NSString **outResolvedID) {
    NSString *homeIM = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Input Methods/QingPin.app"];
    NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *specs = @{
        @"qingpin": @{
            @"name": @"字在",
            @"bundle": @"local.inputmethod.QingPin",
            @"mode": @"local.inputmethod.QingPin.pinyin",
            @"path": homeIM
        },
        @"sogou": @{
            @"name": @"搜狗输入法",
            @"bundle": @"com.sogou.inputmethod.sogou",
            @"mode": @"com.sogou.inputmethod.sogou.pinyin",
            @"path": @"/Library/Input Methods/SogouInput.app"
        },
        @"baidu": @{
            @"name": @"百度输入法",
            @"bundle": @"com.baidu.inputmethod.BaiduIM",
            @"mode": @"com.baidu.inputmethod.pinyin",
            @"path": @"/Library/Input Methods/BaiduIM.app"
        },
        @"wetype": @{
            @"name": @"微信输入法",
            @"bundle": @"com.tencent.inputmethod.wetype",
            @"mode": @"com.tencent.inputmethod.wetype.pinyin",
            @"path": @"/Library/Input Methods/WeType.app"
        },
        @"apple": @{
            @"name": @"macOS 系统拼音",
            @"bundle": @"com.apple.inputmethod.SCIM",
            @"mode": @"com.apple.inputmethod.SCIM.ITABC",
            @"path": @""
        }
    };
    NSDictionary<NSString *, NSString *> *spec = specs[alias];
    if (!spec) return NULL;

    NSString *baseName = spec[@"name"];
    NSString *bundleID = spec[@"bundle"];
    NSString *wantMode = spec[@"mode"];
    NSString *appPath = spec[@"path"];

    if (appPath.length > 0) {
        if (![NSFileManager.defaultManager fileExistsAtPath:appPath]) {
            if (outLabel) *outLabel = baseName;
            return NULL;
        }
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:
                               [appPath stringByAppendingPathComponent:@"Contents/Info.plist"]];
        NSString *ver = plist[@"CFBundleShortVersionString"];
        if (ver.length > 0) baseName = [NSString stringWithFormat:@"%@ %@", baseName, ver];
        TISRegisterInputSource((__bridge CFURLRef)[NSURL fileURLWithPath:appPath isDirectory:YES]);
    }
    if (outLabel) *outLabel = baseName;

    // Ensure parent bundle and pinyin mode are enabled in TIS if installed on disk.
    for (int pass = 0; pass < 4; ++pass) {
        NSArray *enabledList = CFBridgingRelease(TISCreateInputSourceList(NULL, false));
        for (id item in enabledList) {
            TISInputSourceRef src = (__bridge TISInputSourceRef)item;
            CFBooleanRef sel = TISGetInputSourceProperty(src, kTISPropertyInputSourceIsSelectCapable);
            if (!sel || !CFBooleanGetValue(sel)) continue;
            NSString *sid = sourceIDOf(src);
            NSString *bid = bundleIDOf(src);
            if ([sid isEqualToString:wantMode] ||
                ([bid isEqualToString:bundleID] && ![sid.lowercaseString containsString:@"wubi"] &&
                 ([sid.lowercaseString containsString:@"pinyin"] || [sid isEqualToString:bundleID]))) {
                if (outResolvedID) *outResolvedID = sid;
                return (TISInputSourceRef)CFRetain(src);
            }
        }
        NSArray *allList = CFBridgingRelease(TISCreateInputSourceList(NULL, true));
        for (id item in allList) {
            TISInputSourceRef src = (__bridge TISInputSourceRef)item;
            NSString *sid = sourceIDOf(src);
            NSString *bid = bundleIDOf(src);
            if ([bid isEqualToString:bundleID] && ![sid.lowercaseString containsString:@"wubi"]) {
                CFBooleanRef en = TISGetInputSourceProperty(src, kTISPropertyInputSourceIsEnabled);
                if (!en || !CFBooleanGetValue(en)) {
                    TISEnableInputSource(src);
                }
            }
        }
        pumpAppEvents(0.20);
    }
    return NULL;
}

static BOOL sendVirtualKey(NSTextInputContext *ctx, uint16_t keyCode, double *outElapsedMs) {
    CGEventRef cg = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)keyCode, true);
    if (!cg) return NO;
    CGEventSetFlags(cg, 0);
    NSEvent *ev = [NSEvent eventWithCGEvent:cg];
    CFRelease(cg);
    if (!ev) return NO;
    double t0 = monoMs();
    BOOL handled = [ctx handleEvent:ev];
    *outElapsedMs = monoMs() - t0;
    return handled;
}

static void tapShiftToggle(NSTextInputContext *ctx) {
    for (int step = 0; step < 2; ++step) {
        bool down = (step == 0);
        CGEventRef cg = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)56, down);
        if (!cg) return;
        CGEventSetType(cg, kCGEventFlagsChanged);
        CGEventSetFlags(cg, down ? kCGEventFlagMaskShift : 0);
        NSEvent *ev = [NSEvent eventWithCGEvent:cg];
        CFRelease(cg);
        if (ev) [ctx handleEvent:ev];
        pumpAppEvents(0.08);
    }
}

static void clearViewComposition(NSTextView *view, NSTextInputContext *ctx) {
    double dummy = 0.0;
    if (view.hasMarkedText) {
        (void)sendVirtualKey(ctx, 53, &dummy); // Escape
        pumpAppEvents(0.035);
    }
    for (int tries = 0; tries < 24 && view.hasMarkedText; ++tries) {
        (void)sendVirtualKey(ctx, 51, &dummy); // Backspace
        pumpAppEvents(0.015);
    }
    if (view.hasMarkedText) {
        [ctx discardMarkedText];
        pumpAppEvents(0.02);
    }
    view.string = @"";
    [view setSelectedRange:NSMakeRange(0, 0)];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSArray<NSString *> *requested = @[@"qingpin", @"sogou", @"baidu", @"wetype", @"apple"];
        int perModeCount = 20; // 20 * 3 = 60 clauses per IME
        NSString *jsonOut = @"build/flow-bench/mac_live_comparison.json";
        BOOL verbose = NO;
        for (int i = 1; i < argc; ++i) {
            if (strcmp(argv[i], "--imes") == 0 && i + 1 < argc) {
                requested = [@(argv[++i]) componentsSeparatedByString:@","];
            } else if (strcmp(argv[i], "--per-mode") == 0 && i + 1 < argc) {
                perModeCount = atoi(argv[++i]);
            } else if (strcmp(argv[i], "--json") == 0 && i + 1 < argc) {
                jsonOut = @(argv[++i]);
            } else if (strcmp(argv[i], "--verbose") == 0) {
                verbose = YES;
            }
        }

        NSArray<LiveFlowCase *> *cases = buildBalancedCases(
            @[@"MobileBench/suite/dev.tsv", @"MobileBench/suite/holdout.tsv"], perModeCount, 20270102ULL);
        if (!cases.count) {
            fprintf(stderr, "Failed to build benchmark cases from MobileBench/suite/*.tsv\n");
            return 2;
        }

        [NSApplication sharedApplication];
        NSScreen *screen = NSScreen.mainScreen;
        TISInputSourceRef originalSource = TISCopyCurrentKeyboardInputSource();
        if (!screen || !originalSource) {
            fprintf(stderr, "Requires an active macOS GUI login session.\n");
            if (originalSource) CFRelease(originalSource);
            return 3;
        }
        if (IsSecureEventInputEnabled()) {
            fprintf(stderr, "Warning: macOS Secure Event Input is currently enabled by another app.\n");
        }
        NSRunningApplication *previousApp = NSWorkspace.sharedWorkspace.frontmostApplication;
        id<NSObject> activity = [NSProcessInfo.processInfo
            beginActivityWithOptions:(NSActivityUserInitiatedAllowingIdleSystemSleep | NSActivityLatencyCritical)
                              reason:@"MacFlowBench live cross-IME human-cadence benchmark"];
        (void)activity;

        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        NSRect box = NSMakeRect(NSMidX(screen.visibleFrame) - 160.0, NSMidY(screen.visibleFrame) - 31.0, 320.0, 62.0);
        NSWindow *window = [[NSWindow alloc] initWithContentRect:box
                                                       styleMask:NSWindowStyleMaskTitled
                                                         backing:NSBackingStoreBuffered
                                                           defer:NO];
        window.title = @"FlowBench · 输入法评测";
        window.releasedWhenClosed = NO;
        NSTextView *view = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 320.0, 62.0)];
        view.font = [NSFont systemFontOfSize:16.0];
        view.automaticSpellingCorrectionEnabled = NO;
        view.automaticTextReplacementEnabled = NO;
        view.automaticQuoteSubstitutionEnabled = NO;
        view.automaticDashSubstitutionEnabled = NO;
        window.contentView = view;
        [window makeKeyAndOrderFront:nil];
        [window makeFirstResponder:view];
        [NSApp activateIgnoringOtherApps:YES];

        for (int w = 0; w < 25; ++w) {
            pumpAppEvents(0.08);
            if (NSApp.active && window.keyWindow) break;
        }
        NSTextInputContext *ctx = view.inputContext;
        if (!ctx || !NSApp.active || !window.keyWindow) {
            fprintf(stderr, "Could not acquire private test window focus (active=%d key=%d).\n",
                    (int)NSApp.active, (int)window.keyWindow);
            [window orderOut:nil];
            CFRelease(originalSource);
            return 4;
        }

        NSMutableArray<NSDictionary *> *imeReports = [NSMutableArray array];
        NSMutableArray<NSString *> *missingIMEs = [NSMutableArray array];

        @try {
            for (NSString *alias in requested) {
                NSString *label = nil, *resolvedID = nil;
                TISInputSourceRef targetSrc = findEnabledSource(alias, &label, &resolvedID);
                if (!targetSrc) {
                    printf("[跳过] %-14s : 本机未安装或未启用该输入源\n", (label ?: alias).UTF8String);
                    [missingIMEs addObject:(label ?: alias)];
                    continue;
                }

                [window makeKeyAndOrderFront:nil];
                [window makeFirstResponder:view];
                [NSApp activateIgnoringOtherApps:YES];
                pumpAppEvents(0.20);
                if (TISSelectInputSource(targetSrc) != noErr) {
                    printf("[失败] %-14s : TISSelectInputSource 切换失败\n", label.UTF8String);
                    CFRelease(targetSrc);
                    continue;
                }
                pumpAppEvents(1.00);
                ctx = view.inputContext;
                clearViewComposition(view, ctx);

                // Warm-up check ("nihao" + Esc) with retry for first-launch IMKServer + Shift submode recovery.
                BOOL enteredMarked = NO;
                for (int attempt = 0; attempt < 5 && !enteredMarked; ++attempt) {
                    if (![NSApp isActive] || !window.isKeyWindow) {
                        [window makeKeyAndOrderFront:nil];
                        [window makeFirstResponder:view];
                        [NSApp activateIgnoringOtherApps:YES];
                        pumpAppEvents(0.15);
                        TISSelectInputSource(targetSrc);
                        pumpAppEvents(0.35);
                    }
                    if (attempt == 3) tapShiftToggle(ctx);
                    if (attempt > 0) pumpAppEvents(0.50);
                    double warmDummy = 0.0;
                    const char *warmKeys = "nihao";
                    for (int k = 0; warmKeys[k]; ++k) {
                        (void)sendVirtualKey(ctx, (uint16_t)keyCodeForLowerLetter(warmKeys[k]), &warmDummy);
                        pumpAppEvents(0.08);
                    }
                    enteredMarked = view.hasMarkedText;
                    clearViewComposition(view, ctx);
                }
                if (!enteredMarked) {
                    printf("[跳过] %-14s (%s): 未进入中文组字状态\n", label.UTF8String, resolvedID.UTF8String);
                    CFRelease(targetSrc);
                    continue;
                }

                MacFlowRNG rng = { .state = 20270102ULL };
                size_t cap = 32768, allN = 0, letN = 0, bkN = 0, spN = 0;
                double *allMs = (double *)malloc(cap * sizeof(double));
                double *letMs = (double *)malloc(cap * sizeof(double));
                double *bkMs = (double *)malloc(cap * sizeof(double));
                double *spMs = (double *)malloc(cap * sizeof(double));
                size_t over6 = 0, over8_3 = 0, over16_7 = 0;

                int cleanTotal = 0, cleanHits = 0;
                int blindTotal = 0, blindHits = 0;
                int midBkTotal = 0, midBkHits = 0;
                int residualPreeditCount = 0;
                int unhandledKeyCount = 0;
                double wallT0 = monoMs();

                autoRecordSample: (void)0;
                for (LiveFlowCase *tc in cases) {
                    if (!NSApp.active || !window.isKeyWindow) {
                        [window makeKeyAndOrderFront:nil];
                        [window makeFirstResponder:view];
                        [NSApp activateIgnoringOtherApps:YES];
                        pumpAppEvents(0.12);
                    }
                    clearViewComposition(view, ctx);
                    char prev = 0;
                    double dt = 0.0;

                    if (tc.mode == CaseMidBackspace) {
                        ++midBkTotal;
                        for (int k = 0; k < tc.stopAt; ++k) {
                            char ch = (char)[tc.typedKeys characterAtIndex:(NSUInteger)k];
                            double iki = (!prev || handForKey(prev) == handForKey(ch))
                                ? (0.125 + rngUnit(&rng) * 0.045) : (0.068 + rngUnit(&rng) * 0.040);
                            pumpAppEvents(iki);
                            prev = ch;
                            BOOL ok = sendVirtualKey(ctx, (uint16_t)keyCodeForLowerLetter(ch), &dt);
                            if (!ok) ++unhandledKeyCount;
                            if (allN < cap) { allMs[allN++] = dt; letMs[letN++] = dt; }
                            if (dt > 6.0) ++over6;
                            if (dt > 8.333) ++over8_3;
                            if (dt > 16.667) ++over16_7;
                        }
                        // Human notices slip, pauses 190 ms, backspaces to errPos, retypes clean suffix.
                        pumpAppEvents(0.190);
                        int delCnt = tc.stopAt - tc.errPos;
                        for (int b = 0; b < delCnt; ++b) {
                            if (b > 0) pumpAppEvents(0.090);
                            BOOL ok = sendVirtualKey(ctx, 51, &dt);
                            if (!ok) ++unhandledKeyCount;
                            if (allN < cap) { allMs[allN++] = dt; bkMs[bkN++] = dt; }
                            if (dt > 6.0) ++over6;
                            if (dt > 8.333) ++over8_3;
                            if (dt > 16.667) ++over16_7;
                        }
                        prev = (tc.errPos > 0) ? (char)[tc.cleanKeys characterAtIndex:(NSUInteger)(tc.errPos - 1)] : 0;
                        for (int k = tc.errPos; k < (int)tc.cleanKeys.length; ++k) {
                            char ch = (char)[tc.cleanKeys characterAtIndex:(NSUInteger)k];
                            double iki = (!prev || handForKey(prev) == handForKey(ch))
                                ? (0.125 + rngUnit(&rng) * 0.045) : (0.068 + rngUnit(&rng) * 0.040);
                            pumpAppEvents(iki);
                            prev = ch;
                            BOOL ok = sendVirtualKey(ctx, (uint16_t)keyCodeForLowerLetter(ch), &dt);
                            if (!ok) ++unhandledKeyCount;
                            if (allN < cap) { allMs[allN++] = dt; letMs[letN++] = dt; }
                            if (dt > 6.0) ++over6;
                            if (dt > 8.333) ++over8_3;
                            if (dt > 16.667) ++over16_7;
                        }
                    } else {
                        if (tc.mode == CaseClean) ++cleanTotal;
                        else ++blindTotal;
                        for (int k = 0; k < (int)tc.typedKeys.length; ++k) {
                            char ch = (char)[tc.typedKeys characterAtIndex:(NSUInteger)k];
                            double iki = (!prev || handForKey(prev) == handForKey(ch))
                                ? (0.125 + rngUnit(&rng) * 0.045) : (0.068 + rngUnit(&rng) * 0.040);
                            pumpAppEvents(iki);
                            prev = ch;
                            BOOL ok = sendVirtualKey(ctx, (uint16_t)keyCodeForLowerLetter(ch), &dt);
                            if (!ok) ++unhandledKeyCount;
                            if (allN < cap) { allMs[allN++] = dt; letMs[letN++] = dt; }
                            if (dt > 6.0) ++over6;
                            if (dt > 8.333) ++over8_3;
                            if (dt > 16.667) ++over16_7;
                        }
                    }

                    // Human pre-commit scan pause (180 ms), then press Spacebar once (keyCode 49).
                    pumpAppEvents(0.180);
                    (void)sendVirtualKey(ctx, 49, &dt);
                    if (allN < cap) { allMs[allN++] = dt; spMs[spN++] = dt; }
                    if (dt > 6.0) ++over6;
                    if (dt > 8.333) ++over8_3;
                    if (dt > 16.667) ++over16_7;
                    pumpAppEvents(0.060);

                    BOOL hasResidual = view.hasMarkedText;
                    NSRange mRange = view.markedRange;
                    NSString *fullStr = view.string ?: @"";
                    NSString *committed = fullStr;
                    if (hasResidual && mRange.location != NSNotFound && NSMaxRange(mRange) <= fullStr.length) {
                        committed = [fullStr stringByReplacingCharactersInRange:mRange withString:@""];
                    }
                    if (hasResidual) ++residualPreeditCount;

                    BOOL hit = (!hasResidual && [committed.precomposedStringWithCanonicalMapping
                                                 isEqualToString:tc.target.precomposedStringWithCanonicalMapping]);
                    if (!hit && verbose) {
                        printf("   [MISS mode=%d %s %s] typed=%s | want=%s | got=%s (res=%d)\n",
                               (int)tc.mode, tc.caseId.UTF8String, tc.typoTag.UTF8String,
                               tc.typedKeys.UTF8String, tc.target.UTF8String, committed.UTF8String, (int)hasResidual);
                    }
                    if (tc.mode == CaseClean && hit) ++cleanHits;
                    else if (tc.mode == CaseBlindTypo && hit) ++blindHits;
                    else if (tc.mode == CaseMidBackspace && hit) ++midBkHits;
                }
                (void)&&autoRecordSample;

                double wallSec = (monoMs() - wallT0) / 1000.0;
                qsort(allMs, allN, sizeof(double), compareDoubles);
                qsort(letMs, letN, sizeof(double), compareDoubles);
                qsort(bkMs, bkN, sizeof(double), compareDoubles);
                qsort(spMs, spN, sizeof(double), compareDoubles);

                int totalHits = cleanHits + blindHits + midBkHits;
                int totalCases = cleanTotal + blindTotal + midBkTotal;

                printf("========================================================================\n");
                printf("实机流式横评: %s (%s) | %d 句 (%zu 键, 耗时 %.1fs)\n",
                       label.UTF8String, resolvedID.UTF8String, totalCases, allN, wallSec);
                printf("------------------------------------------------------------------------\n");
                printf("1. 跨进程 IPC 单键耗时(ms): P50=%.3f | P95=%.3f | P99=%.3f | Max=%.3f\n",
                       percentileSorted(allMs, allN, 0.50), percentileSorted(allMs, allN, 0.95),
                       percentileSorted(allMs, allN, 0.99), allN ? allMs[allN - 1] : 0.0);
                printf("   分动作 P50/P99(ms): 字母=%.3f/%.3f | 退格=%.3f/%.3f | 空格上屏=%.3f/%.3f\n",
                       percentileSorted(letMs, letN, 0.50), percentileSorted(letMs, letN, 0.99),
                       percentileSorted(bkMs, bkN, 0.50), percentileSorted(bkMs, bkN, 0.99),
                       percentileSorted(spMs, spN, 0.50), percentileSorted(spMs, spN, 0.99));
                printf("   卡帧统计: >6ms=%zu | >8.3ms(120Hz)=%zu | >16.7ms(60Hz)=%zu\n",
                       over6, over8_3, over16_7);
                printf("2. 真人速度一次空格精确上屏: 总计 %d/%d (%.1f%%) | 一次未上完残留=%d 句\n",
                       totalHits, totalCases, 100.0 * totalHits / MAX(1, totalCases), residualPreeditCount);
                printf("   - 零错全拼长短句 : %2d/%2d (%.1f%%)\n",
                       cleanHits, cleanTotal, 100.0 * cleanHits / MAX(1, cleanTotal));
                printf("   - 盲打错拼0退格自愈: %2d/%2d (%.1f%%)\n",
                       blindHits, blindTotal, 100.0 * blindHits / MAX(1, blindTotal));
                printf("   - 中途退格回删改错 : %2d/%2d (%.1f%%)\n",
                       midBkHits, midBkTotal, 100.0 * midBkHits / MAX(1, midBkTotal));

                [imeReports addObject:@{
                    @"alias": alias,
                    @"label": label,
                    @"source_id": resolvedID,
                    @"total_keys": @(allN),
                    @"wall_seconds": @(wallSec),
                    @"ipc_latency_ms": @{
                        @"p50": @(percentileSorted(allMs, allN, 0.50)),
                        @"p95": @(percentileSorted(allMs, allN, 0.95)),
                        @"p99": @(percentileSorted(allMs, allN, 0.99)),
                        @"max": @(allN ? allMs[allN - 1] : 0.0),
                        @"letter_p50": @(percentileSorted(letMs, letN, 0.50)),
                        @"letter_p99": @(percentileSorted(letMs, letN, 0.99)),
                        @"backspace_p50": @(percentileSorted(bkMs, bkN, 0.50)),
                        @"backspace_p99": @(percentileSorted(bkMs, bkN, 0.99)),
                        @"space_p50": @(percentileSorted(spMs, spN, 0.50)),
                        @"space_p99": @(percentileSorted(spMs, spN, 0.99)),
                        @"over_6ms": @(over6),
                        @"over_8_3ms_120hz": @(over8_3),
                        @"over_16_7ms_60hz": @(over16_7)
                    },
                    @"one_shot_accuracy": @{
                        @"total_hits": @(totalHits),
                        @"total_cases": @(totalCases),
                        @"total_pct": @(100.0 * totalHits / MAX(1, totalCases)),
                        @"clean_hits": @(cleanHits),
                        @"clean_total": @(cleanTotal),
                        @"clean_pct": @(100.0 * cleanHits / MAX(1, cleanTotal)),
                        @"blind_typo_hits": @(blindHits),
                        @"blind_typo_total": @(blindTotal),
                        @"blind_typo_pct": @(100.0 * blindHits / MAX(1, blindTotal)),
                        @"mid_backspace_hits": @(midBkHits),
                        @"mid_backspace_total": @(midBkTotal),
                        @"mid_backspace_pct": @(100.0 * midBkHits / MAX(1, midBkTotal)),
                        @"partial_residual_clauses": @(residualPreeditCount),
                        @"unhandled_keys": @(unhandledKeyCount)
                    }
                }];

                free(allMs);
                free(letMs);
                free(bkMs);
                free(spMs);
                CFRelease(targetSrc);
            }
        } @finally {
            [ctx discardMarkedText];
            TISSelectInputSource(originalSource);
            CFRelease(originalSource);
            [window orderOut:nil];
            if (previousApp) {
                [previousApp activateWithOptions:0];
            }
        }

        if (jsonOut.length > 0) {
            NSDictionary *summary = @{
                @"macos_version": NSProcessInfo.processInfo.operatingSystemVersionString,
                @"cases_per_ime": @(cases.count),
                @"missing_imes": missingIMEs,
                @"results": imeReports
            };
            NSData *jd = [NSJSONSerialization dataWithJSONObject:summary
                                                         options:NSJSONWritingPrettyPrinted
                                                           error:nil];
            if (jd) {
                [NSFileManager.defaultManager createDirectoryAtPath:[jsonOut stringByDeletingLastPathComponent]
                                        withIntermediateDirectories:YES
                                                         attributes:nil
                                                              error:nil];
                [jd writeToFile:jsonOut atomically:YES];
            }
        }
        return 0;
    }
}
