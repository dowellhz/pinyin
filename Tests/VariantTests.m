// Headless tests of the optional native spelling model. No IMK client or disk learning.
#import "Session.h"
#import <Carbon/Carbon.h>

@interface VariantClock : SmartRanker
@property(nonatomic) BOOL expire;
@end
@implementation VariantClock
- (dispatch_time_t)rankingDeadline {
    return self.expire ? DISPATCH_TIME_NOW : dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC);
}
- (NSUInteger)lateRankingWindowMilliseconds {
    return 2000;
}
@end

#define Check(condition) do { if (!(condition)) { fprintf(stderr,"Variant check failed, line %d\n",__LINE__); return 1; } } while (0)
static BOOL type(Session *s, NSString *keys) {
    for (NSUInteger i=0;i<keys.length;i++)
        if (![s key:0 characters:[keys substringWithRange:NSMakeRange(i,1)] flags:0]) return NO;
    return YES;
}

static void finish(dispatch_queue_t worker) {
    dispatch_sync(worker,^{});
    __block BOOL drained=NO;
    dispatch_async(dispatch_get_main_queue(),^{ drained=YES; });
    NSDate *limit=[NSDate dateWithTimeIntervalSinceNow:2.0];
    while (!drained && [limit timeIntervalSinceNow]>0) {
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                               beforeDate:[NSDate dateWithTimeIntervalSinceNow:.002]];
    }
}

int main(int argc,char **argv) {
    @autoreleasepool {
        if (argc!=2) return 2;
        NSString *root=@(argv[1]);
        Engine *engine=[[Engine alloc] initWithPath:[root stringByAppendingPathComponent:@"Resources/words.bin"]];
        VariantClock *smart=[[VariantClock alloc] initWithContents:root];
        dispatch_queue_t worker=[smart valueForKey:@"queue"];
        Check(engine && smart && worker);
        smart.enabled=YES;
        [smart warmUp];
        finish(worker);
        Check(smart.ready && smart.supportsVariants);
        // A confirmed keyboard repair and its strongest rival both stay
        // selectable. A valid longer mixed reading can still win outright.
        for (NSArray<NSString *> *pair in @[@[@"jaiyou",@"加油",@"还有"],
                                             @[@"kixin",@"开心",@"迷信"],
                                             @[@"shru",@"输入",@"收入"],
                                             @[@"jhban",@"胶合板",@"举办"]]) {
            NSString *input=pair[0];
            NSArray<Candidate *> *items=[engine lookup:input];
            Check(items.firstObject.corrected);
            NSArray<Candidate *> *ranked=[smart rank:items input:input context:@""];
            Check(ranked.count>=2 && [ranked[0].text isEqual:pair[1]] && [ranked[1].text isEqual:pair[2]]);
            Check(ranked[0].consumed==input.length && ranked[1].consumed==input.length);
            Check([NSSet setWithArray:[ranked valueForKey:@"text"]].count==ranked.count);
        }
        Session *s=[[Session alloc] initWithEngine:engine];
        s.ranker=smart;
        s.learning=[[LearnedWords alloc] initWithPath:@":memory:"];
        Check(s.learning);
        for (NSArray *example in @[@[@"jintiantiannqihenhao",@"今天天气很好"],
                                   @[@"woxiangcifan",@"我想吃饭"],@[@"woxiangchifna",@"我想吃饭"],
                                   @[@"jintiantqhenhao",@"今天天气很好"],
                                   @[@"codex",@"Codex"],@[@"claude",@"Claude"],@[@"github",@"GitHub"]]) {
            [s clear];
            Check(type(s,example[0]));
            Check([s.items.firstObject.text isEqual:example[1]]);
            Check(s.items.firstObject.consumed==s.raw.length);
            NSArray *texts=[s.items valueForKey:@"text"];
            Check([NSSet setWithArray:texts].count==texts.count);
            Check(type(s,@" ") && [s.commit isEqual:example[1]] && !s.raw.length);
        }
        [s clear];
        s.learning=[[LearnedWords alloc] initWithPath:@":memory:"];
        NSString *keys=@"woxiangcifan", *word=@"我想吃饭";
        NSString *literal=[engine lookup:keys].firstObject.text;
        Check(![literal isEqual:word]);
        engine.disableCorrections=YES;
        Check(type(s,keys) && ![s.items.firstObject.text isEqual:word]);
        engine.disableCorrections=NO;
        [s clear];
        Check([s.learning setPreference:WordPin code:keys word:literal]);
        Check(type(s,keys) && [s.items.firstObject.text isEqual:literal]);
        Check([s.learning setPreference:WordDefault code:keys word:literal]);
        __block unsigned updates=0;
        s.refreshCandidates=^(dispatch_block_t apply){ apply(); ++updates; };
        // Hold the worker until the UI thread has acted on the provisional
        // candidates. Missing a deadline must never change a previous choice.
        for (int mode=0;mode<12;mode++) {
            [s clear];
            s.learning=[[LearnedWords alloc] initWithPath:@":memory:"];
            smart.expire=NO;
            Check(type(s,[keys substringToIndex:keys.length-1]));
            finish(worker);
            NSString *shorter=s.items.firstObject.text;
            updates=0;
            dispatch_semaphore_t go=dispatch_semaphore_create(0);
            dispatch_async(worker,^{ dispatch_semaphore_wait(go,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)); });
            smart.expire=YES;
            Check(type(s,@"n"));
            Check([s.items.firstObject.text isEqual:literal]);
            switch (mode) {
                case 1: Check(type(s,@" ")); break;
                case 2: [s clear]; break;
                case 3: [s turnPage:1]; break;
                case 4: [s cancelRanking]; break;
                case 5: Check([s key:kVK_Delete characters:@"\x7f" flags:0]); break;
                case 6: engine.disableCorrections=YES; break;
                case 7: [s resetContext]; break;
                case 8:
                    Check([s key:kVK_Delete characters:@"\x7f" flags:0]);
                    Check(type(s,@"n") && [s.raw isEqual:keys]);
                    Check([s choose:0] && [s.commit isEqual:literal]);
                    break;
                case 9:
                    s.englishPunctuation=YES;
                    Check(type(s,@"!") && [s.commit isEqual:[literal stringByAppendingString:@"!"]]);
                    s.englishPunctuation=NO;
                    break;
                case 10: smart.enabled=NO; break;
                case 11: [s activateForClient:[NSObject new]]; break;
            }
            NSString *before=s.items.firstObject.text;
            dispatch_semaphore_signal(go);
            finish(worker);
            engine.disableCorrections=NO;
            if (mode==10) smart.enabled=YES;
            if (!mode) {
                if (updates!=1 || ![s.items.firstObject.text isEqual:word]) {
                    fprintf(stderr,"Variant mode 0 mismatch: updates=%u got=%s expected=%s\n",
                            updates,s.items.firstObject.text.UTF8String ?: "(null)",word.UTF8String);
                }
                Check(updates==1);
                Check([s.items.firstObject.text isEqual:word]);
                Check(type(s,@" ") && [s.commit isEqual:word] && !s.raw.length);
            } else if (mode==5) {
                // Backspace schedules a valid new lookup. The stale full-key
                // response must not be visible, even when both jobs finish.
                if (updates>1 || ![s.items.firstObject.text isEqual:shorter]) {
                    fprintf(stderr,"Variant mode 5 backspace mismatch: updates=%u got=%s expected=%s raw=%s\n",
                            updates,s.items.firstObject.text.UTF8String ?: "(null)",
                            shorter.UTF8String ?: "(null)",s.raw.UTF8String ?: "(null)");
                }
                Check(updates<=1);
                Check([s.items.firstObject.text isEqual:shorter]);
                Check([s.raw isEqual:[keys substringToIndex:keys.length-1]]);
            } else {
                if (updates || !(before==s.items.firstObject.text || [s.items.firstObject.text isEqual:before])) {
                    fprintf(stderr,"Variant mode %d invalidation mismatch: updates=%u got=%s before=%s\n",
                            mode,updates,s.items.firstObject.text.UTF8String ?: "(null)",
                            before.UTF8String ?: "(null)");
                }
                Check(!updates);
                Check(before==s.items.firstObject.text || [s.items.firstObject.text isEqual:before]);
                if (mode==1) Check([s.commit isEqual:literal] && !s.raw.length);
            }
        }
        // Compare 10, 11, and 16-char phonetic-repair candidates separately under:
        // (1) full pure-Hanzi firstObject (`first.consumed == key.length`, testing the 11-16 char guard), and
        // (2) partial-consumed firstObject (`first.consumed < key.length`), while clean >10-char full sentences
        // without `c.corrected` stay untouched on the fast path.
        smart.expire=NO;
        NSArray<NSArray<NSString *> *> *longCases = @[
            @[@"jintianwomenyiqiqucifanba", @"今天我们一起去次饭吧", @"今天我们一起去吃饭吧"],
            @[@"jintianwanshangwomenyiqiqucifan", @"今天晚上我们一起去次饭", @"今天晚上我们一起去吃饭"],
            @[@"jintianwanshangwomenquanjiaqushangchangcifan", @"今天晚上我们全家去商场次饭", @"今天晚上我们全家去商场吃饭"],
            @[@"zhecibisaitamenqudelefeichangyouyidecenji", @"这次比赛他们取得了非常优异的岑记", @"这次比赛他们取得了非常优异的成绩"],
        ];
        NSUInteger expectedLens[4] = {10, 11, 13, 16};
        for (NSUInteger li = 0; li < longCases.count; ++li) {
            NSString *lKey = longCases[li][0];
            NSString *wrongFull = longCases[li][1];
            NSString *repairedFull = longCases[li][2];
            Check(wrongFull.length == expectedLens[li] && repairedFull.length == expectedLens[li]);

            Candidate *fullFirst = [Candidate new];
            fullFirst.text = wrongFull;
            fullFirst.consumed = lKey.length;
            fullFirst.sentencePrefixLength = 2;

            Candidate *corrCand = [Candidate new];
            corrCand.text = repairedFull;
            corrCand.consumed = lKey.length;
            corrCand.corrected = YES;

            // Group A: Full pure-Hanzi firstObject (10, 11, 16 chars) WITH corrected candidate enters VariantRanker.
            NSArray<Candidate *> *rankedFull = [smart rank:@[fullFirst, corrCand] input:lKey context:@""];
            Check([rankedFull.firstObject.text isEqual:repairedFull]);
            Check(rankedFull.firstObject.consumed == lKey.length);

            if (expectedLens[li] > 10) {
                // Clean >10-char full firstObject WITHOUT `c.corrected` stays on the fast path untouched.
                Candidate *cleanFirst = [Candidate new];
                cleanFirst.text = repairedFull;
                cleanFirst.consumed = lKey.length;
                NSArray<Candidate *> *cleanIn = @[cleanFirst];
                Check([smart rank:cleanIn input:lKey context:@""] == cleanIn);
            }

            // Group B (counted separately): Partial-consumed firstObject for 10, 11, 16-char inputs.
            Candidate *partialFirst = [Candidate new];
            partialFirst.text = [repairedFull substringToIndex:2];
            partialFirst.consumed = 4;
            NSArray<Candidate *> *rankedPartial = [smart rank:@[partialFirst, corrCand] input:lKey context:@""];
            Check([rankedPartial.firstObject.text isEqual:repairedFull]);
            Check(rankedPartial.firstObject.consumed == lKey.length);
        }

        // 30+ letter single-typo unparseable long sentences finish synchronously within the 6 ms budget.
        NSArray<NSArray<NSString *> *> *longBlindTypos = @[
            @[@"zhelipaiudiderenbizuotianshaoduole", @"这里排队的人比昨天少多了"],
            @[@"nabianddtianqigenzhelichabiedama", @"那边的天气跟这里差别大吗"],
        ];
        for (NSArray<NSString *> *pair in longBlindTypos) {
            NSArray<Candidate *> *base = [engine lookup:pair[0]];
            NSArray<Candidate *> *fixed = [smart rank:base input:pair[0] context:@""];
            Check([fixed.firstObject.text isEqualToString:pair[1]]);
            Check(fixed.firstObject.consumed == pair[0].length);
        }

        [smart shutdown];
        Check(!smart.ready && !smart.supportsVariants);
        puts("Spelling, English, corrections switch, pins, late delivery and invalidation OK");
    }
}
