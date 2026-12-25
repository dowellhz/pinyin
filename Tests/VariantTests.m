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
@end

#define Check(condition) do { if (!(condition)) { fprintf(stderr,"Variant check failed, line %d\n",__LINE__); return 1; } } while (0)
static BOOL type(Session *s, NSString *keys) {
    for (NSUInteger i=0;i<keys.length;i++)
        if (![s key:0 characters:[keys substringWithRange:NSMakeRange(i,1)] flags:0]) return NO;
    return YES;
}

static void finish(dispatch_queue_t worker) {
    dispatch_sync(worker,^{});
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.005]];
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
        for (int mode=0;mode<8;mode++) {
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
            }
            NSString *before=s.items.firstObject.text;
            dispatch_semaphore_signal(go);
            finish(worker);
            engine.disableCorrections=NO;
            if (!mode) {
                Check(updates==1 && [s.items.firstObject.text isEqual:word]);
                Check(type(s,@" ") && [s.commit isEqual:word] && !s.raw.length);
            } else if (mode==5) {
                // Backspace schedules a valid new lookup. The stale full-key
                // response must not be visible, even when both jobs finish.
                Check(updates<=1 && [s.items.firstObject.text isEqual:shorter]);
                Check([s.raw isEqual:[keys substringToIndex:keys.length-1]]);
            } else {
                Check(!updates && (before==s.items.firstObject.text || [s.items.firstObject.text isEqual:before]));
                if (mode==1) Check([s.commit isEqual:literal] && !s.raw.length);
            }
        }
        [smart shutdown];
        Check(!smart.ready && !smart.supportsVariants);
        puts("Spelling, English, corrections switch, pins, late delivery and invalidation OK");
    }
}
