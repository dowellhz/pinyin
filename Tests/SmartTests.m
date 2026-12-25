#import "Client.h"
#import <mach/mach.h>
#import <Carbon/Carbon.h>

// Timed replay and busy-worker checks use the app deadline. Only deterministic
// language assertions wait for the model to finish on a loaded test machine.
@interface SmartRanker (TestClock)
- (dispatch_time_t)rankingDeadline;
@end
@interface TestRanker : SmartRanker
@property(nonatomic) BOOL waitForScores;
@end
@implementation TestRanker
- (dispatch_time_t)rankingDeadline {
    return self.waitForScores ? dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC) : [super rankingDeadline];
}
@end

@interface Editor : NSObject
@property(nonatomic) NSUInteger cursor;
@property(nonatomic) NSUInteger marked;
@property(nonatomic) BOOL selection;
@end
@implementation Editor
- (NSRange)markedRange { return NSMakeRange(self.cursor,self.marked); }
- (NSRange)selectedRange { return NSMakeRange(self.cursor,self.selection ? 1 : 0); }
- (void)insertText:(NSString *)text replacementRange:(NSRange)range {
    assert(range.location==NSNotFound);
    self.cursor+=text.length;
    self.marked=0;
}
- (void)setMarkedText:(NSString *)text selectionRange:(NSRange)selection replacementRange:(NSRange)range {
    assert(selection.location==text.length && range.location==NSNotFound);
    self.marked=text.length;
}
@end

static void type(Session *s, Editor *editor, NSString *keys) {
    for (NSUInteger i=0; i<keys.length; ++i) {
        [s prepareContextIn:(id<IMKTextInput>)editor];
        assert([s key:0 characters:[keys substringWithRange:NSMakeRange(i,1)] flags:0]);
        [s deliverTo:(id<IMKTextInput>)editor];
    }
}

// Hold the worker to force a real timeout and a second, busy lookup.
static void checkDeadline(SmartRanker *smart, NSArray *base) {
    dispatch_queue_t queue=[smart valueForKey:@"queue"];
    dispatch_semaphore_t resume=dispatch_semaphore_create(0);
    dispatch_async(queue,^{
        dispatch_semaphore_wait(resume,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC));
    });
    for (int i=0; i<2; i++) assert([smart rank:base input:@"bianyi" context:@"病毒发生了"]==base);
    dispatch_semaphore_signal(resume);
    dispatch_sync(queue,^{});
    assert([[[base firstObject] text] isEqual:@"编译"]);
}

static void checkShutdown(SmartRanker *smart) {
    dispatch_queue_t queue=[smart valueForKey:@"queue"];
    dispatch_semaphore_t resume=dispatch_semaphore_create(0);
    dispatch_semaphore_t drained=dispatch_semaphore_create(0);
    dispatch_async(queue,^{
        assert(!dispatch_semaphore_wait(resume,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
    });
    // Simulate quitting with an async unload still pending from a menu toggle.
    smart.enabled=NO;
    dispatch_async(queue,^{
        assert(![smart valueForKey:@"model"] && ![smart valueForKey:@"fragments"]);
        dispatch_semaphore_signal(drained);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_MSEC),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
        dispatch_semaphore_signal(resume);
    });
    [smart shutdown];
    assert(!dispatch_semaphore_wait(drained,DISPATCH_TIME_NOW));
    assert(!smart.enabled && !smart.ready);
    // Quitting during warm-up and both shutdown entry points must be safe.
    smart.enabled=YES;
    [smart warmUp];
    [smart shutdown];
    [smart shutdown];
    assert(!smart.enabled && !smart.ready && ![smart valueForKey:@"model"]);
}

static double now(void) { return NSProcessInfo.processInfo.systemUptime; }
static double footprint(void) {
    struct task_vm_info info;
    mach_msg_type_number_t count=TASK_VM_INFO_COUNT;
    assert(task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&info,&count)==KERN_SUCCESS);
    return info.phys_footprint/1048576.;
}
static void load(SmartRanker *smart) {
    smart.enabled=YES;
    [smart warmUp];
    double end=now()+5;
    while (!smart.ready && now()<end) [NSThread sleepForTimeInterval:0.002];
    assert(smart.ready);
}

static void checkSentence(Engine *engine, SmartRanker *smart, NSString *key,
                          NSString *original, NSString *expected) {
    NSArray<Candidate *> *base=[engine lookup:key];
    assert([base.firstObject.text isEqual:original]);
    Session *s=[[Session alloc] initWithEngine:engine];
    s.ranker=smart;
    Editor *doc=[Editor new];
    type(s,doc,key);
    if (![s.items.firstObject.text isEqual:expected])
        NSLog(@"%@ expected %@, got %@",key,expected,s.items.firstObject.text);
    assert(!s.context.length && [s.items.firstObject.text isEqual:expected]);
    assert(s.items.firstObject.consumed==key.length && s.items.count>=base.count);
    NSArray *texts=[s.items valueForKey:@"text"];
    assert([NSSet setWithArray:texts].count==texts.count);
    for (Candidate *item in base) assert([texts containsObject:item.text]);
    type(s,doc,@" ");
    assert([s.commit isEqual:expected] && !s.raw.length && !doc.marked);
    assert([s.context isEqual:expected]);
}

// Optional local evaluation from a TSV of group, preceding text, input, expected.
static void compare(Engine *e, SmartRanker *smart, NSString *file) {
    NSString *rows=[NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:nil];
    assert(rows);
    int base=0, ranked=0, second=0, page=0, total=0;
    NSMutableArray *elapsed=[NSMutableArray array];
    for (NSString *line in [rows componentsSeparatedByString:@"\n"]) @autoreleasepool {
        if (!line.length || [line hasPrefix:@"#"]) continue;
        NSArray *fields=[line componentsSeparatedByString:@"\t"];
        assert(fields.count==4);
        NSString *context=[fields[1] isEqual:@"-"] ? @"" : fields[1];
        NSString *input=fields[2];
        for (NSUInteger n=1;n<=input.length;n++) {
            NSString *key=[input substringToIndex:n];
            NSArray<Candidate *> *items=[e lookup:key];
            double start=now();
            NSArray<Candidate *> *result=[smart rank:items input:key context:context];
            [elapsed addObject:@((now()-start)*1000)];
            if (n==input.length) {
                total++;
                base+=items.firstObject.consumed==n && [items.firstObject.text isEqual:fields[3]];
                for (NSUInteger i=0; i<MIN(result.count,PageSize); ++i) {
                    if (result[i].consumed==n && [result[i].text isEqual:fields[3]]) {
                        ranked+=i==0;
                        second+=i==1;
                        ++page;
                        break;
                    }
                }
            }
        }
    }
    [elapsed sortUsingSelector:@selector(compare:)];
    printf("Top 1 %d -> %d of %d, second %d, top 8 %d, %lu keys, ranking p95 %.2f ms\n",
           base,ranked,total,second,page,(unsigned long)elapsed.count,[elapsed[elapsed.count*95/100] doubleValue]);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc>=2);
        NSString *contents=@(argv[1]);
        Engine *e=[[Engine alloc] initWithPath:[contents stringByAppendingPathComponent:@"Resources/words.bin"]];
        assert(e);
        TestRanker *smart=[[TestRanker alloc] initWithContents:contents];
        if (@available(macOS 13.4,*)) { assert(smart); }
        else { assert(!smart); return 0; }
        assert(![[SmartRanker alloc] initWithContents:@"/nonexistent"]);
        NSArray<Candidate *> *base=[e lookup:@"bianyi"];
        assert([base.firstObject.text isEqual:@"编译"]);
        assert([smart rank:base input:@"bianyi" context:@"病毒发生了"]==base && !smart.ready);
        double before=footprint();
        load(smart);
        for (int i=2;i<argc;i++) compare(e,smart,@(argv[i]));
        dispatch_sync([smart valueForKey:@"queue"],^{});
        checkDeadline(smart,base);
        smart.waitForScores=YES;
        NSArray<Candidate *> *result=[smart rank:base input:@"bianyi" context:@"病毒发生了"];
        assert([result.firstObject.text isEqual:@"变异"] && result.count==base.count);
        // A two-syllable reading can depend on the first character too.
        NSArray<Candidate *> *lamps=[e lookup:@"diandeng"];
        NSArray<NSString *> *texts=[lamps valueForKey:@"text"];
        assert([texts containsObject:@"电灯"] && [texts containsObject:@"点灯"]);
        for (Candidate *item in lamps) if ([item.text isEqual:@"巅峰"]) assert(item.corrected);
        for (NSArray *pair in @[@[@"打开房间的",@"电灯"], @[@"古人天黑以后会",@"点灯"]]) {
            NSArray<Candidate *> *chosen=[smart rank:lamps input:@"diandeng" context:pair[0]];
            assert([chosen.firstObject.text isEqual:pair[1]]);
            assert(!chosen.firstObject.corrected && chosen.firstObject.consumed==8);
        }
        NSArray *splits=[e sentenceAlternatives:@"fanganle"];
        assert([splits containsObject:@"反感了"] && [splits containsObject:@"方案了"]);
        assert([e sentenceAlternatives:@"fang'anle"].count==0);
        assert(splits.count<=16 && [NSSet setWithArray:splits].count==splits.count);
        assert([[e placeForInput:@"yiwu"] isEqual:@"义乌"]);
        assert(![e placeForInput:@"yi'wu"] && ![e placeForInput:@"yw"]);
        for (NSArray *sample in @[@[@"前往",@"yiwu",@"义乌"], @[@"我叫",@"zhangwei",@"张伟"],
                                   @[@"联系人是",@"wanglin",@"王琳"]]) {
            NSString *key=sample[1];
            NSArray<Candidate *> *before=[e lookup:key];
            NSArray<Candidate *> *after=[smart rank:before input:key context:sample[0]];
            assert([after.firstObject.text isEqual:sample[2]] && after.firstObject.consumed==key.length);
            assert(!after.firstObject.corrected);
            assert([[after valueForKey:@"text"] containsObject:before.firstObject.text]);
        }
        assert(![[e lookup:@"yiwu"].firstObject.text isEqual:@"义乌"]);
        NSString *longKey=@"chachadaimayounaxiexuyaoyouhua";
        NSString *expected=@"查查代码有哪些需要优化";
        NSArray *readings=[e sentenceAlternatives:longKey];
        assert([readings containsObject:expected] && [readings containsObject:@"查查代码有哪些需要有话"]);
        assert(![e sentenceAlternatives:@"chacha'daima"].count);
        assert(![e sentenceAlternatives:@"jcyx"].count);
        assert(![e sentenceAlternatives:[@"" stringByPaddingToLength:64 withString:@"a" startingAtIndex:0]].count);
        checkSentence(e,smart,longKey,expected,expected);
        checkSentence(e,smart,@"chuanghuguanhaolema",@"窗户关好了吗",@"窗户关好了吗");
        NSString *login=@"如果重新安装还需要登录账号吗";
        checkSentence(e,smart,@"ruguochongxinanzhuanghaixuyaodengluzhanghaoma",login,login);
        checkSentence(e,smart,@"yinherili",@"银河日历",@"银河日历");
        checkSentence(e,smart,@"xiaomanyuebao",@"小满月报",@"小满月报");
        checkSentence(e,smart,@"xuyaoyoushijian",@"需要有时间",@"需要有时间");
        checkSentence(e,smart,@"jcyx",@"检查一下",@"检查一下");
        checkSentence(e,smart,@"qbwjcyx",@"请帮我检查一下",@"请帮我检查一下");
        checkSentence(e,smart,@"kyxm",@"开源项目",@"开源项目");
        checkSentence(e,smart,@"bingdufashenglebianyi",@"病毒发生了编译",@"病毒发生了变异");
        checkSentence(e,smart,@"zhezhongbingdufashenglebianyi",@"这种病毒发生了编译",@"这种病毒发生了变异");
        checkSentence(e,smart,@"daimabianyi",@"代码编译",@"代码编译");
        assert([smart rank:base input:@"bianyi" context:@""]==base);
        assert([smart rank:base input:@"BianYi" context:@"病毒发生了"]==base);
        assert([smart rank:base input:@"bi'anyi" context:@"病毒发生了"]==base);
        Session *s=[[Session alloc] initWithEngine:e];
        s.ranker=smart;
        Editor *doc=[Editor new];
        type(s,doc,@"qingbangwo ");
        assert([s.context isEqual:@"请帮我"]);
        type(s,doc,@"jcyx");
        assert([s.items.firstObject.text isEqual:@"检查一下"] && s.items.firstObject.consumed==4);
        assert([[s.items valueForKey:@"text"] containsObject:@"轿车一下"]);
        type(s,doc,@" ");
        assert(!s.raw.length && [s.context isEqual:@"请帮我检查一下"]);
        doc.cursor=0;
        [s prepareContextIn:(id<IMKTextInput>)doc];
        assert(!s.context.length);
        type(s,doc,@"bingdu ");
        doc.selection=YES;
        [s prepareContextIn:(id<IMKTextInput>)doc];
        assert(!s.context.length);
        doc.selection=NO;
        s.learning=[[LearnedWords alloc] initWithPath:@":memory:"];
        for (int i=0; i<2; i++) [s.learning record:@{@"bianyi":@"编译"}];
        [s recordCommit:@"病毒发生了" at:0];
        doc.cursor=5;
        type(s,doc,@"bianyi");
        assert([s.items.firstObject.text isEqual:@"编译"]);
        [s clear];
        assert(!s.context.length);
        [s recordCommit:@"中文" at:NSNotFound];
        assert(!s.context.length);
        [s recordCommit:[@"" stringByPaddingToLength:80 withString:@"词" startingAtIndex:0] at:0];
        assert(s.context.length==64);
        [s recordCommit:@"GitHub" at:80];
        assert(!s.context.length);
        [s recordCommit:@"中文" at:0];
        smart.enabled=NO;
        NSArray *sentence=[e lookup:@"bingdufashenglebianyi"];
        assert([smart rank:sentence input:@"bingdufashenglebianyi" context:@""]==sentence);
        assert([smart rank:base input:@"bianyi" context:@"病毒发生了"]==base);
        load(smart);
        assert(!s.context.length);
        printf("Smart ranking, client isolation and personalization OK, footprint delta %.2f MiB\n",footprint()-before);
        checkShutdown(smart);
    }
    return 0;
}
