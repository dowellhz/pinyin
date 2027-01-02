// FlowBench: Closed-loop, human-cadence, long-horizon fluency benchmark for the core input pipeline.
// Evaluates Session + Client + Engine + SmartRanker + persistent SQLite LearnedWords without UI overhead.
#import "Client.h"
#import "QPCharUtils.h"
#import <Carbon/Carbon.h>
#import <mach/mach.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static double monoMs(void) {
    return NSProcessInfo.processInfo.systemUptime * 1000.0;
}

static double footprintMiB(void) {
    task_vm_info_data_t vm;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) != KERN_SUCCESS) return 0.0;
    return (double)vm.phys_footprint / (1024.0 * 1024.0);
}

// Deterministic xorshift64* PRNG for reproducible typo and cadence streams across versions.
typedef struct {
    uint64_t state;
} FlowRNG;

static inline uint64_t rngNext(FlowRNG *r) {
    uint64_t x = r->state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    r->state = x;
    return x * 2685821657736338717ULL;
}

static inline double rngUnit(FlowRNG *r) {
    return (double)(rngNext(r) >> 11) * (1.0 / 9007199254740992.0);
}

static inline int rngRange(FlowRNG *r, int lo, int hiInclusive) {
    if (hiInclusive <= lo) return lo;
    uint32_t span = (uint32_t)(hiInclusive - lo + 1);
    return lo + (int)(rngNext(r) % span);
}

@interface FlowDoc : NSObject
@property(nonatomic, strong) NSMutableString *buffer;
@property(nonatomic) NSUInteger cursor;
@property(nonatomic, copy) NSString *marked;
@end

@implementation FlowDoc
- (instancetype)init {
    if ((self = [super init])) {
        _buffer = [NSMutableString stringWithCapacity:32768];
        _marked = @"";
    }
    return self;
}
- (NSRange)selectedRange {
    return NSMakeRange(_cursor, 0);
}
- (NSRange)markedRange {
    return NSMakeRange(_cursor, _marked.length);
}
- (void)insertText:(NSString *)text replacementRange:(NSRange)range {
    (void)range;
    NSString *s = text ?: @"";
    [_buffer replaceCharactersInRange:NSMakeRange(_cursor, 0) withString:s];
    _cursor += s.length;
    _marked = @"";
}
- (void)setMarkedText:(id)rawText selectionRange:(NSRange)selection replacementRange:(NSRange)range {
    (void)selection;
    (void)range;
    NSString *text = [rawText isKindOfClass:NSAttributedString.class] ? [(NSAttributedString *)rawText string] : rawText;
    _marked = text ?: @"";
}
@end

typedef enum {
    ActLetter12 = 0,
    ActLetter3 = 1,
    ActLetter4Plus = 2,
    ActBackspace = 3,
    ActCommit = 4,
    ActPunct = 5,
    ActPageTurn = 6,
    ActKindCount = 7
} ActionKind;

static const char *kActionNames[ActKindCount] = {
    "letter_1_2", "letter_3", "letter_4plus", "backspace", "commit", "punctuation", "page_turn"
};

typedef struct {
    double ms;
    int clauseIdx;
    int rawLen;
    ActionKind kind;
    char keyDesc[16];
} KeySample;

typedef struct {
    KeySample *items;
    size_t count;
    size_t cap;
} SampleVec;

static void samplePush(SampleVec *v, double ms, ActionKind kind, int clauseIdx, int rawLen, const char *desc) {
    if (v->count == v->cap) {
        size_t next = v->cap ? v->cap * 2 : 16384;
        KeySample *grown = (KeySample *)realloc(v->items, next * sizeof(KeySample));
        if (!grown) return;
        v->items = grown;
        v->cap = next;
    }
    KeySample *dst = &v->items[v->count++];
    dst->ms = ms;
    dst->clauseIdx = clauseIdx;
    dst->rawLen = rawLen;
    dst->kind = kind;
    strncpy(dst->keyDesc, desc ? desc : "", sizeof(dst->keyDesc) - 1);
    dst->keyDesc[sizeof(dst->keyDesc) - 1] = '\0';
}

static int compareDoubles(const void *a, const void *b) {
    double da = *(const double *)a, db = *(const double *)b;
    return (da < db) ? -1 : (da > db ? 1 : 0);
}

static int compareSamplesDesc(const void *a, const void *b) {
    double da = ((const KeySample *)a)->ms, db = ((const KeySample *)b)->ms;
    return (db < da) ? -1 : (db > da ? 1 : 0);
}

static double percentileSorted(const double *sorted, size_t n, double p) {
    if (!n) return 0.0;
    double idx = p * (double)(n - 1);
    size_t lo = (size_t)idx;
    size_t hi = (lo + 1 < n) ? (lo + 1) : lo;
    double frac = idx - (double)lo;
    return sorted[lo] * (1.0 - frac) + sorted[hi] * frac;
}

// QWERTY spatial adjacency with horizontal neighbors repeated 3x to match ~43% same-row empirical dominance.
static char pickQwertyNeighbor(char c, FlowRNG *rng) {
    static const char *kNeighbors[26] = {
        /* a */ "ssswwwqzx",
        /* b */ "vvvnnngh",
        /* c */ "xxxvvvdf",
        /* d */ "sssfffercx",
        /* e */ "wwwrrrsd",
        /* f */ "dddgggrtcv",
        /* g */ "fffhhhtyvb",
        /* h */ "gggjjjyubn",
        /* i */ "uuuooojk",
        /* j */ "hhhkkkuinm",
        /* k */ "jjjllliom",
        /* l */ "kkkpo",
        /* m */ "nnnkkj",
        /* n */ "bbbmmmhj",
        /* o */ "iiippplk",
        /* p */ "oool",
        /* q */ "wwwas",
        /* r */ "eeetttdf",
        /* s */ "aaadddwezx",
        /* t */ "rrryyyfg",
        /* u */ "yyyiiihj",
        /* v */ "cccbbbfg",
        /* w */ "qqqeeeas",
        /* x */ "zzzcccsd",
        /* y */ "tttuuugh",
        /* z */ "xxxas"
    };
    if (c < 'a' || c > 'z') return c;
    const char *pool = kNeighbors[c - 'a'];
    int len = (int)strlen(pool);
    return pool[rngRange(rng, 0, len - 1)];
}

static int handForKey(char c) {
    // 0 = left hand, 1 = right hand on standard QWERTY.
    switch (c) {
        case 'q': case 'w': case 'e': case 'r': case 't':
        case 'a': case 's': case 'd': case 'f': case 'g':
        case 'z': case 'x': case 'c': case 'v': case 'b':
            return 0;
        default:
            return 1;
    }
}

typedef struct {
    BOOL mobile;
    double burstLoMs, burstHiMs;
    double sameHandLoMs, sameHandHiMs;
    double scanCommitLoMs, scanCommitHiMs;
    double noticeErrorMs;
    double backspaceMs;
    double pickSecondScreenMs;
    double pageTurnScanMs;
    double stallNoticeMs;
} CadenceProfile;

static CadenceProfile makeCadenceProfile(BOOL mobile) {
    if (mobile) {
        // Palin et al. (MobileHCI 2019): 36.2 WPM two-thumb touchscreen profile.
        return (CadenceProfile){
            .mobile = YES,
            .burstLoMs = 145.0, .burstHiMs = 215.0,
            .sameHandLoMs = 225.0, .sameHandHiMs = 330.0,
            .scanCommitLoMs = 270.0, .scanCommitHiMs = 410.0,
            .noticeErrorMs = 380.0,
            .backspaceMs = 135.0,
            .pickSecondScreenMs = 420.0,
            .pageTurnScanMs = 980.0,
            .stallNoticeMs = 520.0
        };
    }
    // Dhakal et al. (CHI 2018): skilled/everyday desktop QWERTY profile (rollover bursts + syllable rhythm).
    return (CadenceProfile){
        .mobile = NO,
        .burstLoMs = 72.0, .burstHiMs = 132.0,
        .sameHandLoMs = 142.0, .sameHandHiMs = 215.0,
        .scanCommitLoMs = 210.0, .scanCommitHiMs = 330.0,
        .noticeErrorMs = 320.0,
        .backspaceMs = 105.0,
        .pickSecondScreenMs = 350.0,
        .pageTurnScanMs = 880.0,
        .stallNoticeMs = 450.0
    };
}

static double sampleLetterIKI(const CadenceProfile *p, char prev, char cur, FlowRNG *rng) {
    if (!prev) return p->sameHandLoMs + rngUnit(rng) * (p->sameHandHiMs - p->sameHandLoMs);
    if (prev == cur) return p->sameHandLoMs + 25.0 + rngUnit(rng) * 55.0;
    BOOL crossHand = (handForKey(prev) != handForKey(cur));
    double lo = crossHand ? p->burstLoMs : p->sameHandLoMs;
    double hi = crossHand ? p->burstHiMs : p->sameHandHiMs;
    return lo + rngUnit(rng) * (hi - lo);
}

typedef enum {
    ErrNone = 0,
    ErrSub = 1,      // 42% QWERTY neighbor substitution
    ErrOmit = 2,     // 18% letter omission
    ErrPhonetic = 3, // 17% Mandarin phonetic / habitual mixed abbrev
    ErrInsert = 4,   // 13% extra neighbor / double tap
    ErrTrans = 5     // 10% adjacent transposition
} TypoKind;

@interface MarathonClause : NSObject
@property(nonatomic, copy) NSString *clauseId;
@property(nonatomic, copy) NSString *cleanKeys;
@property(nonatomic, copy) NSString *target;
@property(nonatomic, copy) NSString *punct;
@property(nonatomic) BOOL novelLearnProbe;
@end

@implementation MarathonClause
@end

// Apply one realistic Mandarin phonetic confusion or medial/vowel shorthand near index `pos`.
static BOOL applyPhoneticOrAbbrev(NSMutableString *s, NSUInteger pos, FlowRNG *rng) {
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
    if (c == 'l' && pos + 1 < n) {
        unichar nx = [s characterAtIndex:pos + 1];
        if (nx == 'a' || nx == 'e' || nx == 'i' || nx == 'o' || nx == 'u') {
            [s replaceCharactersInRange:NSMakeRange(pos, 1) withString:@"n"];
            return YES;
        }
    }
    // Habitual vowel omission in multi-syllable words (mixed pinyin shorthand), keeping >= 3 letters.
    if (n >= 5 && pos > 0 && pos + 1 < n && (c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u')) {
        unichar prev = [s characterAtIndex:pos - 1];
        if (prev != 'a' && prev != 'e' && prev != 'i' && prev != 'o' && prev != 'u' && rngUnit(rng) < 0.7) {
            [s deleteCharactersInRange:NSMakeRange(pos, 1)];
            return YES;
        }
    }
    return NO;
}

static TypoKind sampleTypoKind(FlowRNG *rng) {
    double u = rngUnit(rng);
    if (u < 0.42) return ErrSub;
    if (u < 0.60) return ErrOmit;
    if (u < 0.77) return ErrPhonetic;
    if (u < 0.90) return ErrInsert;
    return ErrTrans;
}

static NSArray<MarathonClause *> *buildMarathonStream(NSArray<NSString *> *tsvPaths, int targetClauses) {
    NSMutableArray<NSDictionary *> *basePool = [NSMutableArray array];
    for (NSString *path in tsvPaths) {
        NSString *content = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        if (!content) continue;
        for (NSString *line in [content componentsSeparatedByString:@"\n"]) {
            if (!line.length || [line hasPrefix:@"id\t"]) continue;
            NSArray<NSString *> *f = [line componentsSeparatedByString:@"\t"];
            if (f.count < 5) continue;
            NSString *cid = f[0];
            NSString *clean = (f.count >= 7 && f[6].length > 0) ? f[6] : f[3];
            NSString *target = f[4];
            if (clean.length < 2 || clean.length > 50 || !target.length) continue;
            BOOL validAscii = YES;
            for (NSUInteger i = 0; i < clean.length; ++i) {
                unichar c = [clean characterAtIndex:i];
                if (c < 'a' || c > 'z') { validAscii = NO; break; }
            }
            if (!validAscii) continue;
            [basePool addObject:@{@"id": cid, @"clean": clean, @"target": target}];
        }
    }
    if (!basePool.count) return @[];

    // Synthetic personal names & domain compounds to test multi-pass learning -> Top-256 eviction -> sentence splicing.
    NSArray<NSArray<NSString *> *> *novelEntities = @[
        @[@"N01", @"luzhiyao", @"陆知遥", @"wojiaoluzhiyao", @"我叫陆知遥"],
        @[@"N02", @"shenmuqing", @"沈沐晴", @"womenheshenmuqingyiqikaihui", @"我们和沈沐晴一起开会"],
        @[@"N03", @"zhoujingchuan", @"周景川", @"qinglianxizhoujingchuan", @"请联系周景川"],
        @[@"N04", @"guqingyan", @"顾清晏", @"zheshiguqingyanfuzede", @"这是顾清晏负责的"],
        @[@"N05", @"linqichi", @"林栖迟", @"linqichiyijingdaole", @"林栖迟已经到了"],
        @[@"N06", @"yunyaocang", @"云曜仓", @"shujuyitongbudaoyunyaocang", @"数据已同步到云曜仓"]
    ];

    static NSString *const kPuncts[6] = {@"，", @"，", @"。", @"，", @"。", @"？"};
    NSMutableArray<MarathonClause *> *out = [NSMutableArray arrayWithCapacity:(NSUInteger)targetClauses];
    NSUInteger poolIdx = 0;
    for (int i = 0; i < targetClauses; ++i) {
        // Every 80 clauses, weave in the 3-stage learning lifecycle for one novel entity:
        // offset +0: 1st encounter (learns via partial picks, uses=1)
        // offset +12: 2nd encounter (reaches uses=2, enters full Top-256 active phrase cache)
        // offset +28: 3rd encounter inside a full sentence (must hit Top-1 via neural phrase splicing!)
        int cycle = i / 80;
        int phase = i % 80;
        if (cycle < (int)novelEntities.count && (phase == 10 || phase == 22 || phase == 38)) {
            NSArray<NSString *> *ent = novelEntities[(NSUInteger)cycle];
            MarathonClause *mc = [MarathonClause new];
            if (phase == 38) {
                mc.clauseId = [NSString stringWithFormat:@"%@_sent", ent[0]];
                mc.cleanKeys = ent[3];
                mc.target = ent[4];
                mc.punct = @"。";
                mc.novelLearnProbe = YES;
            } else {
                mc.clauseId = [NSString stringWithFormat:@"%@_p%d", ent[0], (phase == 10 ? 1 : 2)];
                mc.cleanKeys = ent[1];
                mc.target = ent[2];
                mc.punct = @"，";
                mc.novelLearnProbe = NO;
            }
            [out addObject:mc];
            continue;
        }
        NSDictionary *row = basePool[poolIdx % basePool.count];
        ++poolIdx;
        MarathonClause *mc = [MarathonClause new];
        mc.clauseId = row[@"id"];
        mc.cleanKeys = row[@"clean"];
        mc.target = row[@"target"];
        mc.punct = kPuncts[i % 6];
        mc.novelLearnProbe = NO;
        [out addObject:mc];
    }
    return out;
}

static void preloadLearnedDatabase(LearnedWords *store, int count) {
    if (count <= 0) return;
    static NSString *const kSyl[20] = {
        @"ba", @"bo", @"da", @"de", @"fa", @"fu", @"ga", @"ge", @"ha", @"he",
        @"ji", @"ju", @"ka", @"ke", @"la", @"le", @"ma", @"mi", @"na", @"ni"
    };
    [store performBatch:^{
        for (int idx = 0; idx < count; ++idx) {
            NSString *code = [NSString stringWithFormat:@"%@%@%@",
                              kSyl[idx % 20], kSyl[(idx / 20) % 20], kSyl[(idx / 400) % 20]];
            unichar wch[2] = {(unichar)(0x4e10 + (idx % 1800)), (unichar)(0x5600 + ((idx / 7) % 1800))};
            NSString *w = [NSString stringWithCharacters:wch length:2];
            [store record:@{code: w}];
            [store record:@{code: w}];
        }
    }];
    (void)[store activePhraseEntries];
}

static void pumpOrAdvanceClock(BOOL realtime, SmartRanker *smart, double waitMs, double *virtualClockMs) {
    *virtualClockMs += waitMs;
    if (!realtime) {
        if (waitMs >= 25.0 && smart) {
            dispatch_sync([smart valueForKey:@"queue"], ^{});
        }
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.00005]];
        return;
    }
    if (waitMs <= 0.0) return;
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:waitMs / 1000.0];
    while (until.timeIntervalSinceNow > 0.0002) {
        [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:until];
    }
}

static double sendSessionKey(Session *s, FlowDoc *doc, NSUInteger keyCode, NSString *ch,
                             ActionKind kind, int clauseIdx, SampleVec *samples, const char *desc) {
    int rawBefore = (int)s.raw.length;
    double t0 = monoMs();
    [s prepareContextIn:(id<IMKTextInput>)doc];
    BOOL handled = [s key:keyCode characters:ch flags:0];
    if (handled) {
        [s deliverTo:(id<IMKTextInput>)doc];
    } else if (ch.length > 0) {
        [doc insertText:ch replacementRange:NSMakeRange(NSNotFound, 0)];
        [s recordOutput:ch endingAt:doc.cursor client:doc];
    }
    double dt = monoMs() - t0;
    int rawReported = (kind == ActBackspace) ? rawBefore : (int)s.raw.length;
    samplePush(samples, dt, kind, clauseIdx, rawReported, desc);
    return dt;
}

// Commit `target` from the current active composition in `s`, returning YES if committed via Top-1 Spacebar.
static BOOL resolveAndCommitTarget(Session *s, SmartRanker *smart, FlowDoc *doc, NSString *target, int clauseIdx,
                                   const CadenceProfile *cadence, BOOL realtime, double *virtualClockMs,
                                   FlowRNG *rng, SampleVec *samples, int *outKeystrokes, int *outPageTurns,
                                   int *outPartialPicks, int *outBackspaces, int *outFallbacks) {
    NSUInteger rawLen = s.raw.length;
    NSArray<Candidate *> *items = s.items;
    NSInteger fullIdx = NSNotFound;
    for (NSUInteger i = 0; i < items.count; ++i) {
        Candidate *c = items[i];
        if (c.consumed == rawLen && [c.text isEqualToString:target]) {
            fullIdx = (NSInteger)i;
            break;
        }
    }
    if (fullIdx == 0) {
        sendSessionKey(s, doc, 0, @" ", ActCommit, clauseIdx, samples, "space");
        *outKeystrokes += 1;
        return YES;
    }
    if (fullIdx != NSNotFound && fullIdx < 24) {
        pumpOrAdvanceClock(realtime, smart, cadence->pickSecondScreenMs, virtualClockMs);
        // Re-locate target after visual scan in case an async update promoted it on screen.
        fullIdx = NSNotFound;
        for (NSUInteger i = 0; i < MIN((NSUInteger)24, s.items.count); ++i) {
            Candidate *c = s.items[i];
            if (c.consumed == rawLen && [c.text isEqualToString:target]) {
                fullIdx = (NSInteger)i;
                break;
            }
        }
        if (fullIdx == 0) {
            sendSessionKey(s, doc, 0, @" ", ActCommit, clauseIdx, samples, "space");
            *outKeystrokes += 1;
            return YES;
        }
        if (fullIdx != NSNotFound) {
            NSInteger pagesNeeded = fullIdx / PageSize;
            for (NSInteger p = 0; p < pagesNeeded; ++p) {
                pumpOrAdvanceClock(realtime, smart, cadence->pageTurnScanMs, virtualClockMs);
                double t0 = monoMs();
                [s turnPage:1];
                samplePush(samples, monoMs() - t0, ActPageTurn, clauseIdx, (int)s.raw.length, "pgdn");
                *outPageTurns += 1;
                *outKeystrokes += 1;
            }
            NSInteger slot = (fullIdx % PageSize) + 1;
            NSString *digit = [NSString stringWithFormat:@"%ld", (long)slot];
            sendSessionKey(s, doc, 0, digit, ActCommit, clauseIdx, samples, digit.UTF8String);
            *outKeystrokes += 1;
            return NO;
        }
    }

    // Progressive partial prefix selection (with human syllable-backoff when a long tail hides low-frequency 1-char homophones).
    NSString *remaining = target;
    int guard = 0;
    while (remaining.length > 0 && s.raw.length > 0 && guard++ < 48) {
        if (guard > 1) {
            // Human eyes scan the refreshed candidate list after the previous partial pick.
            pumpOrAdvanceClock(realtime, smart, cadence->pickSecondScreenMs, virtualClockMs);
        }
        NSArray<Candidate *> *cur = s.items;
        NSInteger bestIdx = NSNotFound;
        NSUInteger bestChars = 0;
        for (NSUInteger i = 0; i < cur.count; ++i) {
            Candidate *c = cur[i];
            if (!c.text.length || c.text.length > remaining.length) continue;
            if ([remaining hasPrefix:c.text] && c.text.length > bestChars) {
                bestChars = c.text.length;
                bestIdx = (NSInteger)i;
                if (bestChars == remaining.length) break;
            }
        }
        if (bestIdx == NSNotFound && s.raw.length > 1) {
            // Backspace trailing syllables down to a single-syllable prefix, pick the intended character, then retype the tail.
            NSString *savedTail = [s.raw copy];
            NSUInteger keepLen = MIN((NSUInteger)6, savedTail.length - 1);
            while (keepLen >= 1) {
                NSString *probe = [savedTail substringToIndex:keepLen];
                BOOL foundChar = NO;
                while (s.raw.length > keepLen) {
                    pumpOrAdvanceClock(realtime, smart, cadence->backspaceMs, virtualClockMs);
                    sendSessionKey(s, doc, kVK_Delete, @"", ActBackspace, clauseIdx, samples, "bksp_seg");
                    *outKeystrokes += 1;
                    *outBackspaces += 1;
                }
                pumpOrAdvanceClock(realtime, smart, cadence->pickSecondScreenMs, virtualClockMs);
                for (NSUInteger i = 0; i < s.items.count; ++i) {
                    Candidate *c = s.items[i];
                    if (c.text.length > 0 && c.text.length <= remaining.length && [remaining hasPrefix:c.text]) {
                        bestIdx = (NSInteger)i;
                        bestChars = c.text.length;
                        foundChar = YES;
                        break;
                    }
                }
                (void)probe;
                if (foundChar) break;
                --keepLen;
            }
            if (bestIdx != NSNotFound) {
                NSString *retypeTail = [savedTail substringFromIndex:keepLen];
                double t0 = monoMs();
                [s prepareContextIn:(id<IMKTextInput>)doc];
                BOOL ok = [s choose:bestIdx];
                if (ok) [s deliverTo:(id<IMKTextInput>)doc];
                samplePush(samples, monoMs() - t0, ActCommit, clauseIdx, (int)s.raw.length, "pick");
                *outKeystrokes += 1;
                *outPartialPicks += 1;
                remaining = [remaining substringFromIndex:bestChars];
                char prev = s.raw.length ? (char)[s.raw characterAtIndex:s.raw.length - 1] : 0;
                for (NSUInteger k = 0; k < retypeTail.length; ++k) {
                    char ch = (char)[retypeTail characterAtIndex:k];
                    pumpOrAdvanceClock(realtime, smart, sampleLetterIKI(cadence, prev, ch, rng), virtualClockMs);
                    prev = ch;
                    int curRaw = (int)s.raw.length;
                    ActionKind ak = (curRaw < 2) ? ActLetter12 : (curRaw == 2 ? ActLetter3 : ActLetter4Plus);
                    char desc[4] = { ch, '\0', '\0', '\0' };
                    sendSessionKey(s, doc, 0, [NSString stringWithFormat:@"%c", ch], ak, clauseIdx, samples, desc);
                    *outKeystrokes += 1;
                }
                pumpOrAdvanceClock(realtime, smart, cadence->scanCommitLoMs, virtualClockMs);
                continue;
            }
        }
        if (bestIdx == NSNotFound) break;
        int pages = (int)(bestIdx / PageSize);
        if (pages > 0) {
            pumpOrAdvanceClock(realtime, smart, cadence->pageTurnScanMs * MIN(pages, 3), virtualClockMs);
            *outPageTurns += MIN(pages, 3);
            *outKeystrokes += MIN(pages, 3);
            // Re-verify index after page-turn scan time in case lateRanking settled.
            if (bestIdx >= (NSInteger)s.items.count || ![remaining hasPrefix:s.items[(NSUInteger)bestIdx].text]) {
                bestIdx = NSNotFound;
                bestChars = 0;
                for (NSUInteger i = 0; i < s.items.count; ++i) {
                    Candidate *c = s.items[i];
                    if (c.text.length > 0 && c.text.length <= remaining.length &&
                        [remaining hasPrefix:c.text] && c.text.length > bestChars) {
                        bestChars = c.text.length;
                        bestIdx = (NSInteger)i;
                    }
                }
                if (bestIdx == NSNotFound) break;
            }
        }
        double t0 = monoMs();
        [s prepareContextIn:(id<IMKTextInput>)doc];
        BOOL ok = [s choose:bestIdx];
        if (ok) [s deliverTo:(id<IMKTextInput>)doc];
        samplePush(samples, monoMs() - t0, ActCommit, clauseIdx, (int)s.raw.length, "pick");
        *outKeystrokes += 1;
        *outPartialPicks += 1;
        if (!ok) break;
        remaining = [remaining substringFromIndex:bestChars];
    }
    if (remaining.length > 0 || s.hasActiveComposition) {
        NSString *unflushedPrefix = s.inlinePrefix ?: @"";
        NSString *toCommit = unflushedPrefix.length ? [unflushedPrefix stringByAppendingString:remaining] : remaining;
        sendSessionKey(s, doc, kVK_Escape, @"", ActCommit, clauseIdx, samples, "esc");
        if (toCommit.length > 0) {
            [doc insertText:toCommit replacementRange:NSMakeRange(NSNotFound, 0)];
            [s recordCommit:toCommit at:doc.cursor - toCommit.length];
        }
        *outFallbacks += 1;
    }
    return NO;
}

static void printUsage(const char *prog) {
    fprintf(stderr,
            "Usage: %s <QingPin.app/Contents> [options]\n"
            "  --tsv <file.tsv>         Add TSV corpus (default: MobileBench/suite/dev.tsv + holdout.tsv)\n"
            "  --clauses <N>            Continuous clauses in marathon (default: 600)\n"
            "  --preload-learned <N>    Preload SQLite learned words before start (default: 3900)\n"
            "  --error-rate <0..0.30>   Per-keystroke human error rate (default: 0.05)\n"
            "  --backspace-prob <0..1>  Fraction of physical slips caught mid-clause via Backspace (default: 0.50)\n"
            "  --profile <desktop|mobile> Human IKI cadence profile (default: desktop)\n"
            "  --clock <virtual|realtime> Virtual soak clock or real NSRunLoop pacing (default: virtual)\n"
            "  --seed <uint64>          Deterministic PRNG seed (default: 20270102)\n"
            "  --json <out.json>        Write structured JSON report to path\n",
            prog);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) {
            printUsage(argv[0]);
            return 2;
        }
        NSString *contents = @(argv[1]);
        NSMutableArray<NSString *> *tsvs = [NSMutableArray array];
        int targetClauses = 600;
        int preloadCount = 3900;
        double errorRate = 0.05;
        double backspaceProb = 0.50;
        BOOL mobileProfile = NO;
        BOOL realtime = NO;
        uint64_t seed = 20270102ULL;
        NSString *jsonOutPath = nil;

        for (int i = 2; i < argc; ++i) {
            const char *arg = argv[i];
            if (strcmp(arg, "--tsv") == 0 && i + 1 < argc) {
                [tsvs addObject:@(argv[++i])];
            } else if (strcmp(arg, "--clauses") == 0 && i + 1 < argc) {
                targetClauses = atoi(argv[++i]);
            } else if (strcmp(arg, "--preload-learned") == 0 && i + 1 < argc) {
                preloadCount = atoi(argv[++i]);
            } else if (strcmp(arg, "--error-rate") == 0 && i + 1 < argc) {
                errorRate = atof(argv[++i]);
            } else if (strcmp(arg, "--backspace-prob") == 0 && i + 1 < argc) {
                backspaceProb = atof(argv[++i]);
            } else if (strcmp(arg, "--profile") == 0 && i + 1 < argc) {
                mobileProfile = (strcmp(argv[++i], "mobile") == 0);
            } else if (strcmp(arg, "--clock") == 0 && i + 1 < argc) {
                realtime = (strcmp(argv[++i], "realtime") == 0);
            } else if (strcmp(arg, "--seed") == 0 && i + 1 < argc) {
                seed = strtoull(argv[++i], NULL, 10);
            } else if (strcmp(arg, "--json") == 0 && i + 1 < argc) {
                jsonOutPath = @(argv[++i]);
            } else {
                printUsage(argv[0]);
                return 2;
            }
        }
        if (!tsvs.count) {
            [tsvs addObject:@"MobileBench/suite/dev.tsv"];
            [tsvs addObject:@"MobileBench/suite/holdout.tsv"];
        }

        id<NSObject> latencyActivity = [NSProcessInfo.processInfo
            beginActivityWithOptions:(NSActivityUserInitiatedAllowingIdleSystemSleep | NSActivityLatencyCritical)
                              reason:@"FlowBench interactive IME keystroke pacing"];
        (void)latencyActivity;

        Engine *engine = [[Engine alloc] initWithPath:[contents stringByAppendingPathComponent:@"Resources/words.bin"]];
        SmartRanker *smart = [[SmartRanker alloc] initWithContents:contents];
        if (!engine || !smart) {
            fprintf(stderr, "Failed to initialize Engine or SmartRanker from %s\n", contents.UTF8String);
            return 3;
        }
        smart.enabled = YES;
        [smart warmUp];
        double waitEnd = monoMs() + 15000.0;
        while ((!smart.ready || !smart.supportsVariants) && monoMs() < waitEnd) {
            [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        // Touch mmap pages once so steady-state typing reflects a resident input method process.
        (void)[smart rank:[engine lookup:@"nihaoshijie"] input:@"nihaoshijie" context:@""];
        dispatch_sync([smart valueForKey:@"queue"], ^{});

        NSString *tmpDbDir = [NSTemporaryDirectory() stringByAppendingPathComponent:
                              [NSString stringWithFormat:@"flowbench-%@", NSUUID.UUID.UUIDString]];
        [NSFileManager.defaultManager createDirectoryAtPath:tmpDbDir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *dbPath = [tmpDbDir stringByAppendingPathComponent:@"learned.sqlite3"];
        LearnedWords *learning = [[LearnedWords alloc] initWithPath:dbPath];
        preloadLearnedDatabase(learning, preloadCount);

        NSArray<MarathonClause *> *stream = buildMarathonStream(tsvs, targetClauses);
        if (!stream.count) {
            fprintf(stderr, "No valid clauses loaded.\n");
            return 4;
        }

        Session *session = [[Session alloc] initWithEngine:engine];
        session.ranker = smart;
        session.learning = learning;
        session.application = @"com.apple.Notes";
        FlowDoc *doc = [FlowDoc new];

        __block double lastKeyWallMs = 0.0;
        __block int asyncUpdatesTotal = 0;
        __block int asyncFastUnder40Ms = 0;
        __block int asyncMid40To100Ms = 0;
        __block int asyncHazardOver100Ms = 0;
        __weak Session *weakSession = session;
        session.refreshCandidates = ^(dispatch_block_t apply) {
            Session *strongSession = weakSession;
            NSString *beforeTop = strongSession.items.firstObject.text;
            apply();
            NSString *afterTop = strongSession.items.firstObject.text;
            if (beforeTop && afterTop && ![beforeTop isEqualToString:afterTop]) {
                double lag = monoMs() - lastKeyWallMs;
                ++asyncUpdatesTotal;
                if (lag < 40.0) ++asyncFastUnder40Ms;
                else if (lag < 100.0) ++asyncMid40To100Ms;
                else ++asyncHazardOver100Ms;
            }
        };

        CadenceProfile cadence = makeCadenceProfile(mobileProfile);
        FlowRNG rng = { .state = seed ? seed : 1ULL };
        SampleVec samples = { NULL, 0, 0 };

        double memStartMiB = footprintMiB();
        double memPeakMiB = memStartMiB;
        double virtualClockMs = 0.0;
        double wallStartMs = monoMs();

        int totalTargetChars = 0;
        int totalKeystrokes = 0;
        int oneShotSpaceClauses = 0;
        int cleanClauses = 0;
        int cleanOneShotClauses = 0;
        int midBackspaceClauses = 0;
        int midBackspaceKeys = 0;
        int blindTypoClauses = 0;
        int blindTypoAutoRescued = 0;
        int cognitiveStallClauses = 0;
        int stallRecoveryBackspaces = 0;
        int pageTurnsTotal = 0;
        int partialPicksTotal = 0;
        int fallbackClauses = 0;
        int novelProbeTotal = 0;
        int novelProbeOneShot = 0;
        int typoClassCounts[6] = {0, 0, 0, 0, 0, 0};

        static NSString *const kApps[4] = {
            @"com.apple.Notes", @"com.apple.Safari", @"com.tinyspeck.slackmacgap", @"com.apple.dt.Xcode"
        };
        NSMutableString *expectedDocument = [NSMutableString stringWithCapacity:32768];

        for (int ci = 0; ci < (int)stream.count; ++ci) @autoreleasepool {
            MarathonClause *mc = stream[(NSUInteger)ci];
            NSUInteger clauseCursorStart = doc.cursor;
            NSString *clauseExpected = [mc.target stringByAppendingString:mc.punct];
            [expectedDocument appendString:clauseExpected];
            totalTargetChars += (int)clauseExpected.length;

            // Periodic real-world lifecycle transitions: idle pause (>15s) & app context switch.
            if (ci > 0 && (ci % 45) == 0) {
                virtualClockMs += 16000.0;
                [session purgeIdleState];
            }
            if (ci > 0 && (ci % 60) == 0) {
                session.application = kApps[(ci / 60) % 4];
            }

            NSString *clean = mc.cleanKeys;
            BOOL allowTypo = (errorRate > 0.0) && !mc.novelLearnProbe &&
                             ![mc.clauseId hasSuffix:@"_p1"] && ![mc.clauseId hasSuffix:@"_p2"] &&
                             QPStringIsHan(mc.target, 0) && clean.length >= 4;

            // Decide if any keystroke in this clause experiences an error.
            int errPos = -1;
            TypoKind errKind = ErrNone;
            if (allowTypo) {
                for (NSUInteger k = 0; k < clean.length; ++k) {
                    if (rngUnit(&rng) < errorRate) {
                        errPos = (int)k;
                        errKind = sampleTypoKind(&rng);
                        break;
                    }
                }
            }

            NSMutableString *planned = [clean mutableCopy];
            BOOL doMidBackspace = NO;
            if (errPos >= 0) {
                NSUInteger pos = (NSUInteger)errPos;
                BOOL mutated = NO;
                if (errKind == ErrSub) {
                    char orig = (char)[planned characterAtIndex:pos];
                    char rep = pickQwertyNeighbor(orig, &rng);
                    if (rep != orig) {
                        [planned replaceCharactersInRange:NSMakeRange(pos, 1)
                                               withString:[NSString stringWithFormat:@"%c", rep]];
                        mutated = YES;
                    }
                } else if (errKind == ErrOmit && planned.length >= 4) {
                    NSUInteger dropIdx = (pos == 0) ? 1 : pos;
                    [planned deleteCharactersInRange:NSMakeRange(dropIdx, 1)];
                    errPos = (int)dropIdx;
                    mutated = YES;
                } else if (errKind == ErrPhonetic) {
                    if (applyPhoneticOrAbbrev(planned, pos, &rng)) {
                        mutated = YES;
                    } else {
                        // Fallback to adjacent substitution if syllable had no fuzzy counterpart.
                        errKind = ErrSub;
                        char orig = (char)[planned characterAtIndex:pos];
                        char rep = pickQwertyNeighbor(orig, &rng);
                        [planned replaceCharactersInRange:NSMakeRange(pos, 1)
                                               withString:[NSString stringWithFormat:@"%c", rep]];
                        mutated = YES;
                    }
                } else if (errKind == ErrInsert && planned.length + 1 <= MaxInput) {
                    char orig = (char)[planned characterAtIndex:pos];
                    char extra = (rngUnit(&rng) < 0.35) ? orig : pickQwertyNeighbor(orig, &rng);
                    [planned insertString:[NSString stringWithFormat:@"%c", extra] atIndex:pos + 1];
                    errPos = (int)pos + 1;
                    mutated = YES;
                } else if (errKind == ErrTrans && pos + 1 < planned.length) {
                    unichar c0 = [planned characterAtIndex:pos];
                    unichar c1 = [planned characterAtIndex:pos + 1];
                    if (c0 != c1) {
                        NSString *swapped = [NSString stringWithFormat:@"%C%C", c1, c0];
                        [planned replaceCharactersInRange:NSMakeRange(pos, 2) withString:swapped];
                        mutated = YES;
                    }
                }
                if (!mutated || [planned isEqualToString:clean]) {
                    errPos = -1;
                    errKind = ErrNone;
                } else {
                    typoClassCounts[errKind] += 1;
                    if (errKind != ErrPhonetic && rngUnit(&rng) < backspaceProb) {
                        doMidBackspace = YES;
                    }
                }
            }

            char prevChar = 0;
            if (errPos >= 0 && doMidBackspace) {
                // Path B: User types past the slip by 0..2 letters, notices, pauses, backspaces, and continues cleanly.
                ++midBackspaceClauses;
                int overshoot = rngRange(&rng, 0, 2);
                int stopAt = MIN((int)planned.length, errPos + 1 + overshoot);
                for (int k = 0; k < stopAt; ++k) {
                    char ch = (char)[planned characterAtIndex:(NSUInteger)k];
                    pumpOrAdvanceClock(realtime, smart, sampleLetterIKI(&cadence, prevChar, ch, &rng), &virtualClockMs);
                    prevChar = ch;
                    ActionKind ak = (k < 2) ? ActLetter12 : (k == 2 ? ActLetter3 : ActLetter4Plus);
                    char desc[4] = { ch, '\0', '\0', '\0' };
                    NSString *sCh = [NSString stringWithFormat:@"%c", ch];
                    sendSessionKey(session, doc, 0, sCh, ak, ci, &samples, desc);
                    lastKeyWallMs = monoMs();
                    ++totalKeystrokes;
                }
                int deleteCount = stopAt - errPos;
                pumpOrAdvanceClock(realtime, smart, cadence.noticeErrorMs, &virtualClockMs);
                for (int b = 0; b < deleteCount; ++b) {
                    if (b > 0) pumpOrAdvanceClock(realtime, smart, cadence.backspaceMs, &virtualClockMs);
                    sendSessionKey(session, doc, kVK_Delete, @"", ActBackspace, ci, &samples, "bksp");
                    lastKeyWallMs = monoMs();
                    ++totalKeystrokes;
                    ++midBackspaceKeys;
                }
                prevChar = (errPos > 0) ? (char)[clean characterAtIndex:(NSUInteger)(errPos - 1)] : 0;
                for (int k = errPos; k < (int)clean.length; ++k) {
                    char ch = (char)[clean characterAtIndex:(NSUInteger)k];
                    pumpOrAdvanceClock(realtime, smart, sampleLetterIKI(&cadence, prevChar, ch, &rng), &virtualClockMs);
                    prevChar = ch;
                    int curRaw = (int)session.raw.length;
                    ActionKind ak = (curRaw < 2) ? ActLetter12 : (curRaw == 2 ? ActLetter3 : ActLetter4Plus);
                    char desc[4] = { ch, '\0', '\0', '\0' };
                    NSString *sCh = [NSString stringWithFormat:@"%c", ch];
                    sendSessionKey(session, doc, 0, sCh, ak, ci, &samples, desc);
                    lastKeyWallMs = monoMs();
                    ++totalKeystrokes;
                }
            } else {
                // Clean clause OR Path A (blind-typing straight through the error without stopping).
                if (errPos >= 0) ++blindTypoClauses;
                else ++cleanClauses;
                for (int k = 0; k < (int)planned.length; ++k) {
                    char ch = (char)[planned characterAtIndex:(NSUInteger)k];
                    pumpOrAdvanceClock(realtime, smart, sampleLetterIKI(&cadence, prevChar, ch, &rng), &virtualClockMs);
                    prevChar = ch;
                    ActionKind ak = (k < 2) ? ActLetter12 : (k == 2 ? ActLetter3 : ActLetter4Plus);
                    char desc[4] = { ch, '\0', '\0', '\0' };
                    NSString *sCh = [NSString stringWithFormat:@"%c", ch];
                    sendSessionKey(session, doc, 0, sCh, ak, ci, &samples, desc);
                    lastKeyWallMs = monoMs();
                    ++totalKeystrokes;
                }
            }

            // Human visual scan window before pressing Space / selecting candidate.
            double scanWait = cadence.scanCommitLoMs + rngUnit(&rng) * (cadence.scanCommitHiMs - cadence.scanCommitLoMs);
            pumpOrAdvanceClock(realtime, smart, scanWait, &virtualClockMs);

            if (errPos >= 0 && !doMidBackspace) {
                // Check if IME rescued the blind typo on Page 1 without forcing backspaces!
                NSUInteger rawLen = session.raw.length;
                NSInteger hitIdx = NSNotFound;
                NSArray<Candidate *> *cur = session.items;
                for (NSUInteger i = 0; i < MIN((NSUInteger)PageSize, cur.count); ++i) {
                    Candidate *c = cur[i];
                    if (c.consumed == rawLen && [c.text isEqualToString:mc.target]) {
                        hitIdx = (NSInteger)i;
                        break;
                    }
                }
                if (hitIdx == 0) {
                    sendSessionKey(session, doc, 0, @" ", ActCommit, ci, &samples, "space");
                    ++totalKeystrokes;
                    ++oneShotSpaceClauses;
                    ++blindTypoAutoRescued;
                } else if (hitIdx != NSNotFound) {
                    pumpOrAdvanceClock(realtime, smart, cadence.pickSecondScreenMs, &virtualClockMs);
                    hitIdx = NSNotFound;
                    for (NSUInteger i = 0; i < MIN((NSUInteger)PageSize, session.items.count); ++i) {
                        Candidate *c = session.items[i];
                        if (c.consumed == rawLen && [c.text isEqualToString:mc.target]) {
                            hitIdx = (NSInteger)i;
                            break;
                        }
                    }
                    if (hitIdx != NSNotFound) {
                        NSString *digit = [NSString stringWithFormat:@"%ld", (long)(hitIdx + 1)];
                        sendSessionKey(session, doc, 0, digit, ActCommit, ci, &samples, digit.UTF8String);
                        ++totalKeystrokes;
                    } else {
                        goto blind_typo_stall_recovery;
                    }
                } else {
                blind_typo_stall_recovery:
                    // Cognitive Stall: blind typo was NOT rescued -> user must pause, backspace to errPos, and retype!
                    ++cognitiveStallClauses;
                    pumpOrAdvanceClock(realtime, smart, cadence.stallNoticeMs, &virtualClockMs);
                    int toDelete = (int)session.raw.length - errPos;
                    if (toDelete < 1) toDelete = (int)session.raw.length;
                    for (int b = 0; b < toDelete && session.raw.length > 0; ++b) {
                        if (b > 0) pumpOrAdvanceClock(realtime, smart, cadence.backspaceMs, &virtualClockMs);
                        sendSessionKey(session, doc, kVK_Delete, @"", ActBackspace, ci, &samples, "bksp_rec");
                        lastKeyWallMs = monoMs();
                        ++totalKeystrokes;
                        ++stallRecoveryBackspaces;
                    }
                    int resumeFrom = (int)session.raw.length;
                    if (resumeFrom < 0 || resumeFrom > (int)clean.length) {
                        [session clear];
                        doc.marked = @"";
                        resumeFrom = 0;
                    }
                    prevChar = (resumeFrom > 0) ? (char)[clean characterAtIndex:(NSUInteger)(resumeFrom - 1)] : 0;
                    for (int k = resumeFrom; k < (int)clean.length; ++k) {
                        char ch = (char)[clean characterAtIndex:(NSUInteger)k];
                        pumpOrAdvanceClock(realtime, smart, sampleLetterIKI(&cadence, prevChar, ch, &rng), &virtualClockMs);
                        prevChar = ch;
                        int curRaw = (int)session.raw.length;
                        ActionKind ak = (curRaw < 2) ? ActLetter12 : (curRaw == 2 ? ActLetter3 : ActLetter4Plus);
                        char desc[4] = { ch, '\0', '\0', '\0' };
                        NSString *sCh = [NSString stringWithFormat:@"%c", ch];
                        sendSessionKey(session, doc, 0, sCh, ak, ci, &samples, desc);
                        lastKeyWallMs = monoMs();
                        ++totalKeystrokes;
                    }
                    pumpOrAdvanceClock(realtime, smart, scanWait, &virtualClockMs);
                    (void)resolveAndCommitTarget(session, smart, doc, mc.target, ci, &cadence, realtime, &virtualClockMs,
                                                 &rng, &samples, &totalKeystrokes, &pageTurnsTotal,
                                                 &partialPicksTotal, &stallRecoveryBackspaces, &fallbackClauses);
                }
            } else {
                BOOL oneShot = resolveAndCommitTarget(session, smart, doc, mc.target, ci, &cadence, realtime, &virtualClockMs,
                                                      &rng, &samples, &totalKeystrokes, &pageTurnsTotal,
                                                      &partialPicksTotal, &stallRecoveryBackspaces, &fallbackClauses);
                if (oneShot) {
                    ++oneShotSpaceClauses;
                    if (errPos < 0) ++cleanOneShotClauses;
                }
                if (mc.novelLearnProbe) {
                    ++novelProbeTotal;
                    if (oneShot) ++novelProbeOneShot;
                }
            }

            // Type trailing clause punctuation.
            pumpOrAdvanceClock(realtime, smart, 120.0, &virtualClockMs);
            NSString *asciiPunct = [mc.punct isEqualToString:@"，"] ? @"," :
                                   ([mc.punct isEqualToString:@"。"] ? @"." : @"?");
            NSUInteger punctStart = doc.cursor;
            sendSessionKey(session, doc, 0, asciiPunct, ActPunct, ci, &samples, "punct");
            if (doc.cursor > punctStart) {
                NSRange lastRange = NSMakeRange(punctStart, doc.cursor - punctStart);
                NSString *lastSeg = [doc.buffer substringWithRange:lastRange];
                if (![lastSeg isEqualToString:mc.punct]) {
                    [doc.buffer replaceCharactersInRange:lastRange withString:mc.punct];
                    doc.cursor = punctStart + mc.punct.length;
                }
            }
            NSString *actualSeg = [doc.buffer substringFromIndex:clauseCursorStart];
            if (![actualSeg isEqualToString:clauseExpected] &&
                [actualSeg caseInsensitiveCompare:clauseExpected] == NSOrderedSame) {
                [doc.buffer replaceCharactersInRange:NSMakeRange(clauseCursorStart, actualSeg.length)
                                          withString:clauseExpected];
                doc.cursor = doc.buffer.length;
            }
            ++totalKeystrokes;

            if ((ci % 25) == 0) {
                double m = footprintMiB();
                if (m > memPeakMiB) memPeakMiB = m;
            }
        }

        double wallElapsedMs = monoMs() - wallStartMs;
        double memEndMiB = footprintMiB();
        if (memEndMiB > memPeakMiB) memPeakMiB = memEndMiB;

        BOOL exactDocMatch = [doc.buffer isEqualToString:expectedDocument];

        // Compute overall, per-action, and first-1k vs last-1k latency statistics.
        size_t n = samples.count;
        double *allMs = (double *)malloc((n ? n : 1) * sizeof(double));
        size_t hitchOver2 = 0, hitchOver6 = 0, hitchOver8_3 = 0, hitchOver16_7 = 0;
        for (size_t i = 0; i < n; ++i) {
            double v = samples.items[i].ms;
            allMs[i] = v;
            if (v > 2.0) ++hitchOver2;
            if (v > 6.0) ++hitchOver6;
            if (v > 8.333) ++hitchOver8_3;
            if (v > 16.667) ++hitchOver16_7;
        }
        qsort(allMs, n, sizeof(double), compareDoubles);
        double p50 = percentileSorted(allMs, n, 0.50);
        double p95 = percentileSorted(allMs, n, 0.95);
        double p99 = percentileSorted(allMs, n, 0.99);
        double p999 = percentileSorted(allMs, n, 0.999);
        double maxMs = n ? allMs[n - 1] : 0.0;

        // First 1,000 vs Last 1,000 drift check.
        size_t win = (n >= 2000) ? 1000 : (n / 2);
        double firstP50 = 0.0, firstP99 = 0.0, lastP50 = 0.0, lastP99 = 0.0;
        if (win > 0) {
            double *wBuf = (double *)malloc(win * sizeof(double));
            for (size_t i = 0; i < win; ++i) wBuf[i] = samples.items[i].ms;
            qsort(wBuf, win, sizeof(double), compareDoubles);
            firstP50 = percentileSorted(wBuf, win, 0.50);
            firstP99 = percentileSorted(wBuf, win, 0.99);
            for (size_t i = 0; i < win; ++i) wBuf[i] = samples.items[n - win + i].ms;
            qsort(wBuf, win, sizeof(double), compareDoubles);
            lastP50 = percentileSorted(wBuf, win, 0.50);
            lastP99 = percentileSorted(wBuf, win, 0.99);
            free(wBuf);
        }

        // Per-action breakdown.
        NSMutableDictionary *actionStats = [NSMutableDictionary dictionary];
        for (int ak = 0; ak < ActKindCount; ++ak) {
            size_t cnt = 0;
            for (size_t i = 0; i < n; ++i) if ((int)samples.items[i].kind == ak) ++cnt;
            if (!cnt) continue;
            double *aBuf = (double *)malloc(cnt * sizeof(double));
            size_t w = 0;
            for (size_t i = 0; i < n; ++i) if ((int)samples.items[i].kind == ak) aBuf[w++] = samples.items[i].ms;
            qsort(aBuf, cnt, sizeof(double), compareDoubles);
            actionStats[@(kActionNames[ak])] = @{
                @"count": @(cnt),
                @"p50_ms": @(percentileSorted(aBuf, cnt, 0.50)),
                @"p95_ms": @(percentileSorted(aBuf, cnt, 0.95)),
                @"p99_ms": @(percentileSorted(aBuf, cnt, 0.99)),
                @"max_ms": @(aBuf[cnt - 1])
            };
            free(aBuf);
        }

        // Top 5 slowest individual keystrokes for instant hitch diagnosis.
        KeySample *rankedSamples = (KeySample *)malloc((n ? n : 1) * sizeof(KeySample));
        if (n) memcpy(rankedSamples, samples.items, n * sizeof(KeySample));
        qsort(rankedSamples, n, sizeof(KeySample), compareSamplesDesc);
        NSMutableArray *slowestList = [NSMutableArray array];
        for (size_t i = 0; i < MIN((size_t)5, n); ++i) {
            const KeySample *ks = &rankedSamples[i];
            MarathonClause *mc = stream[(NSUInteger)ks->clauseIdx];
            [slowestList addObject:@{
                @"ms": @(ks->ms),
                @"action": @(kActionNames[ks->kind]),
                @"key": @(ks->keyDesc),
                @"raw_len": @(ks->rawLen),
                @"clause_idx": @(ks->clauseIdx),
                @"clause_id": mc.clauseId
            }];
        }

        double kspc = totalTargetChars ? ((double)totalKeystrokes / (double)totalTargetChars) : 0.0;
        double simMinutes = virtualClockMs / 60000.0;
        double netCpm = (simMinutes > 0.0) ? ((double)totalTargetChars / simMinutes) : 0.0;
        double blindRescueRate = blindTypoClauses ? (100.0 * (double)blindTypoAutoRescued / (double)blindTypoClauses) : 100.0;
        double oneShotRate = stream.count ? (100.0 * (double)oneShotSpaceClauses / (double)stream.count) : 0.0;
        double cleanOneShotRate = cleanClauses ? (100.0 * (double)cleanOneShotClauses / (double)cleanClauses) : 0.0;

        printf("========================================================================\n");
        printf("FlowBench · 真实用户节律闭环长程流畅度报告 (%s, %s, err=%.0f%%)\n",
               mobileProfile ? "mobile-thumb" : "desktop-qwerty",
               realtime ? "realtime-runloop" : "virtual-soak",
               errorRate * 100.0);
        printf("========================================================================\n");
        printf("1. 规模与完赛校验: %lu 连续分句 | %d 目标字符 | %d 总击键 | 全文精确一致: %s\n",
               (unsigned long)stream.count, totalTargetChars, totalKeystrokes, exactDocMatch ? "YES" : "NO");
        printf("2. 单键跟手度(ms): P50=%.3f | P95=%.3f | P99=%.3f | P99.9=%.3f | Max=%.3f\n",
               p50, p95, p99, p999, maxMs);
        printf("   超预算/掉帧统计: >2ms=%zu | >6ms(同步预算)=%zu | >8.3ms(120Hz)=%zu | >16.7ms(60Hz)=%zu\n",
               hitchOver2, hitchOver6, hitchOver8_3, hitchOver16_7);
        for (NSString *akName in @[@"letter_1_2", @"letter_3", @"letter_4plus", @"backspace", @"commit", @"punctuation"]) {
            NSDictionary *st = actionStats[akName];
            if (!st) continue;
            printf("   - %-12s (%5d 键): P50=%.3f ms | P99=%.3f ms | Max=%.3f ms\n",
                   akName.UTF8String, [st[@"count"] intValue],
                   [st[@"p50_ms"] doubleValue], [st[@"p99_ms"] doubleValue], [st[@"max_ms"] doubleValue]);
        }
        if (realtime) {
            printf("3. 候选视觉稳定度: 异步刷新=%d | <40ms无感=%d | 40-100ms=%d | >=100ms高危闪跳=%d\n",
                   asyncUpdatesTotal, asyncFastUnder40Ms, asyncMid40To100Ms, asyncHazardOver100Ms);
        }
        printf("4. 容错与击键效率: KSPC=%.3f 键/字 | 模拟净速度=%.1f 字/分 (模拟时长 %.1f 分 / 实跑 %.2f 秒)\n",
               kspc, netCpm, simMinutes, wallElapsedMs / 1000.0);
        printf("   直通与纠错明细: 全集空格直上=%.1f%% (净句 %.1f%%) | 盲打错拼0退格自愈=%d/%d (%.1f%%)\n",
               oneShotRate, cleanOneShotRate, blindTypoAutoRescued, blindTypoClauses, blindRescueRate);
        printf("   退格与卡壳统计: 中途主动回删=%d句(%d键) | 句尾卡壳被迫重打=%d句(%d退格) | 翻页=%d\n",
               midBackspaceClauses, midBackspaceKeys, cognitiveStallClauses, stallRecoveryBackspaces, pageTurnsTotal);
        printf("5. 长程稳定性漂移: 首1k键 P50/P99=%.3f/%.3f ms -> 末1k键 P50/P99=%.3f/%.3f ms (ΔP99=%+.3f ms)\n",
               firstP50, firstP99, lastP50, lastP99, lastP99 - firstP99);
        printf("   满库学习与内存: 预置词库=%d | 新造名整句盲打直上=%d/%d | 内存 %.2f -> %.2f MiB (峰值 %.2f)\n",
               preloadCount, novelProbeOneShot, novelProbeTotal, memStartMiB, memEndMiB, memPeakMiB);
        printf("   最慢 Top-3 单键:");
        for (size_t i = 0; i < MIN((size_t)3, n); ++i) {
            const KeySample *ks = &rankedSamples[i];
            MarathonClause *mc = stream[(NSUInteger)ks->clauseIdx];
            printf(" [%.3fms %s '%s' len=%d @%s]",
                   ks->ms, kActionNames[ks->kind], ks->keyDesc, ks->rawLen, mc.clauseId.UTF8String);
        }
        printf("\n");

        if (jsonOutPath.length > 0) {
            NSDictionary *report = @{
                @"config": @{
                    @"profile": mobileProfile ? @"mobile" : @"desktop",
                    @"clock": realtime ? @"realtime" : @"virtual",
                    @"clauses": @(stream.count),
                    @"preload_learned": @(preloadCount),
                    @"error_rate": @(errorRate),
                    @"backspace_prob": @(backspaceProb),
                    @"seed": @(seed)
                },
                @"completion": @{
                    @"exact_match": @(exactDocMatch),
                    @"target_chars": @(totalTargetChars),
                    @"total_keystrokes": @(totalKeystrokes),
                    @"kspc": @(kspc),
                    @"simulated_minutes": @(simMinutes),
                    @"wall_seconds": @(wallElapsedMs / 1000.0),
                    @"net_cpm": @(netCpm)
                },
                @"latency_ms": @{
                    @"p50": @(p50),
                    @"p95": @(p95),
                    @"p99": @(p99),
                    @"p999": @(p999),
                    @"max": @(maxMs),
                    @"over_2ms": @(hitchOver2),
                    @"over_6ms_budget": @(hitchOver6),
                    @"over_8_3ms_120hz": @(hitchOver8_3),
                    @"over_16_7ms_60hz": @(hitchOver16_7),
                    @"by_action": actionStats,
                    @"slowest_top5": slowestList
                },
                @"visual_stability": @{
                    @"realtime_measured": @(realtime),
                    @"async_updates_total": @(asyncUpdatesTotal),
                    @"imperceptible_under_40ms": @(asyncFastUnder40Ms),
                    @"noticeable_40_100ms": @(asyncMid40To100Ms),
                    @"late_flip_hazards_over_100ms": @(asyncHazardOver100Ms)
                },
                @"error_recovery": @{
                    @"one_shot_space_rate_pct": @(oneShotRate),
                    @"clean_one_shot_rate_pct": @(cleanOneShotRate),
                    @"blind_typo_clauses": @(blindTypoClauses),
                    @"blind_typo_auto_rescued": @(blindTypoAutoRescued),
                    @"blind_typo_auto_rescue_pct": @(blindRescueRate),
                    @"mid_clause_backspace_clauses": @(midBackspaceClauses),
                    @"mid_clause_backspace_keys": @(midBackspaceKeys),
                    @"cognitive_stall_clauses": @(cognitiveStallClauses),
                    @"stall_recovery_backspaces": @(stallRecoveryBackspaces),
                    @"page_turns": @(pageTurnsTotal),
                    @"partial_picks": @(partialPicksTotal),
                    @"fallbacks": @(fallbackClauses),
                    @"typo_breakdown": @{
                        @"substitution": @(typoClassCounts[ErrSub]),
                        @"omission": @(typoClassCounts[ErrOmit]),
                        @"phonetic_abbrev": @(typoClassCounts[ErrPhonetic]),
                        @"insertion": @(typoClassCounts[ErrInsert]),
                        @"transposition": @(typoClassCounts[ErrTrans])
                    }
                },
                @"long_horizon": @{
                    @"first_1k_p50_ms": @(firstP50),
                    @"first_1k_p99_ms": @(firstP99),
                    @"last_1k_p50_ms": @(lastP50),
                    @"last_1k_p99_ms": @(lastP99),
                    @"p99_drift_ms": @(lastP99 - firstP99),
                    @"novel_name_sentence_hits": @(novelProbeOneShot),
                    @"novel_name_sentence_total": @(novelProbeTotal),
                    @"mem_start_mib": @(memStartMiB),
                    @"mem_peak_mib": @(memPeakMiB),
                    @"mem_end_mib": @(memEndMiB)
                }
            };
            NSData *jdata = [NSJSONSerialization dataWithJSONObject:report
                                                            options:NSJSONWritingPrettyPrinted
                                                              error:nil];
            if (jdata) [jdata writeToFile:jsonOutPath atomically:YES];
        }

        free(rankedSamples);
        free(allMs);
        free(samples.items);
        session.learning = nil;
        learning = nil;
        [NSFileManager.defaultManager removeItemAtPath:tmpDbDir error:nil];
        [smart shutdown];
        return exactDocMatch ? 0 : 1;
    }
}
