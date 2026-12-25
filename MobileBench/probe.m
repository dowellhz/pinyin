// Offline comparison only. No IMK server, personal database, or system keyboard changes.
#import "SmartRanker.h"
#import "Learning.h"

// Each task starts with empty history. This exercises the storage/ranking API,
// not keyboard gestures, segmentation UI or persistence across app launches.
static NSNumber *trials(Engine *engine, NSArray<Candidate *> *items, NSString *key, NSString *target) {
    BOOL selectable=NO;
    for (Candidate *c in items) if (c.consumed==key.length && [c.text isEqual:target]) {
        if (c==items.firstObject) return @0;
        selectable=YES;
        break;
    }
    if (!selectable) {
        NSArray *parts=[engine syllables:key];
        if (parts.count!=target.length) return @6;
        for (NSUInteger i=0;i<parts.count;i++) {
            NSString *ch=[target substringWithRange:NSMakeRange(i,1)];
            if (![[[engine characters:parts[i]] valueForKey:@"text"] containsObject:ch]) return @6;
        }
    }
    LearnedWords *db=[[LearnedWords alloc] initWithPath:@":memory:"];
    if (!db) return nil;
    for (int n=1;n<=5;n++) {
        [db record:@{key:target}];
        Candidate *c=[db rank:items input:key].firstObject;
        if (c.consumed==key.length && [c.text isEqual:target]) return @(n);
    }
    return @6;
}

// Diagnostic only: isolate language ranking from busy-worker fallbacks.
// Score the final spelling once, without reporting simulated keystroke times.
@interface SettledRanker : SmartRanker
@end
@implementation SettledRanker
- (dispatch_time_t)rankingDeadline {
    return dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC);
}
@end

static double now(void) { return NSProcessInfo.processInfo.systemUptime; }

int main(int argc,char **argv) {
    @autoreleasepool {
        if (argc!=5) return 2;
        NSString *dir=@(argv[1]);
        Engine *engine=[[Engine alloc] initWithPath:[dir stringByAppendingPathComponent:@"Resources/words.bin"]];
        NSString *source=[NSString stringWithContentsOfFile:@(argv[2]) encoding:NSUTF8StringEncoding error:nil];
        if (!engine || !source) return 3;
        BOOL settled=[@(argv[3]) isEqual:@"settled"];
        BOOL useSmart=settled || [@(argv[3]) isEqual:@"smart"];
        if (!useSmart && ![@(argv[3]) isEqual:@"base"]) return 2;
        SmartRanker *smart=nil;
        if (useSmart) {
            Class ranker=settled ? SettledRanker.class : SmartRanker.class;
            smart=[[ranker alloc] initWithContents:dir];
            smart.enabled=YES;
            [smart warmUp];
            double end=now()+30;
            while(smart && !smart.ready && now()<end) [NSThread sleepForTimeInterval:.005];
            if (!smart.ready) return 4;
        }
        for (NSString *line in [source componentsSeparatedByString:@"\n"]) @autoreleasepool {
            if (!line.length || [line hasPrefix:@"id\t"]) continue;
            NSArray<NSString *> *f=[line componentsSeparatedByString:@"\t"];
            if (f.count!=5 && f.count!=7) return 5;
            NSString *key=f[3];
            // Each task is a separate composition. The settled diagnostic
            // still scores a single, complete spelling without a key history.
            QPRankState *state=settled ? nil : [smart newCompositionState];
            NSNumber *attempts=nil;
            NSMutableArray *times=[NSMutableArray array], *top=[NSMutableArray array];
            for (NSUInteger k=settled ? key.length : 1;k<=key.length;++k) @autoreleasepool {
                NSString *input=[key substringToIndex:k];
                if (atoi(argv[4])>0) [NSThread sleepForTimeInterval:atoi(argv[4])/1000.];
                double start=now();
                NSArray<Candidate *> *list=[engine lookup:input];
                if (smart) list=[smart rank:list input:input context:f[2] state:state];
                list=QPCandidatesForDisplay(list,input.length);
                [times addObject:@((now()-start)*1000)];
                if (k==key.length && f.count==7 && [f[0] hasPrefix:@"J"]) {
                    attempts=trials(engine,list,key,f[4]);
                    if (!attempts) return 7;
                }
                if(k==key.length) for(Candidate *c in list) {
                    [top addObject:@{@"text":c.text,@"consumed":@(c.consumed)}];
                    if (top.count==8) break;
                }
            }
            NSMutableDictionary *result=[@{@"id":f[0],@"candidates":top,@"times":times} mutableCopy];
            if (settled) {
                [result removeObjectForKey:@"times"];
                result[@"measurement"]=@"settled";
            }
            if (attempts) result[@"trials"]=attempts;
            NSData *json=[NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
            if (!json) return 6;
            fwrite(json.bytes,1,json.length,stdout);
            putchar('\n');
        }
        [smart shutdown];
        return 0;
    }
}
