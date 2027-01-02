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
- (void)setMarkedText:(id)rawText selectionRange:(NSRange)selection replacementRange:(NSRange)range {
    NSString *text = [rawText isKindOfClass:NSAttributedString.class] ? [(NSAttributedString *)rawText string] : rawText;
    assert(selection.location==text.length && range.location==NSNotFound);
    self.marked=text.length;
}
@end

// Emulate terminal clients using only their positions and our own output.
typedef NS_ENUM(NSUInteger, CursorMode) {
    CursorNormal, CursorMissing, CursorFixed, CursorCells, CursorNoMarkedRange, CursorUnavailable
};
@interface TerminalEditor : Editor
@property(nonatomic) CursorMode mode;
@end
@implementation TerminalEditor
- (NSRange)markedRange {
    if (_mode==CursorUnavailable) [NSException raise:@"NoRange" format:@"No marked range"];
    if (_mode==CursorMissing || _mode==CursorNoMarkedRange) return NSMakeRange(NSNotFound,0);
    return [super markedRange];
}
- (NSRange)selectedRange {
    if (_mode==CursorUnavailable) [NSException raise:@"NoRange" format:@"No selected range"];
    if (_mode==CursorMissing) return NSMakeRange(NSNotFound,0);
    return [super selectedRange];
}
- (void)insertText:(NSString *)text replacementRange:(NSRange)range {
    [super insertText:text replacementRange:range];
    if (_mode==CursorFixed) self.cursor=0;
    if (_mode==CursorCells) self.cursor+=text.length;
}
@end

static void waitUntilNilKey(Session *s, NSString *key, NSTimeInterval maxWait) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:maxWait];
    while ([s valueForKey:key] != nil && deadline.timeIntervalSinceNow > 0) {
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.015]];
    }
}

static void type(Session *s, Editor *editor, NSString *keys) {
    for (NSUInteger i=0; i<keys.length; ++i) {
        [s prepareContextIn:(id<IMKTextInput>)editor];
        assert([s key:0 characters:[keys substringWithRange:NSMakeRange(i,1)] flags:0]);
        [s deliverTo:(id<IMKTextInput>)editor];
    }
}

static void checkOutputHistory(Engine *engine, SmartRanker *smart) {
    for (CursorMode mode=CursorNormal; mode<=CursorUnavailable; ++mode) {
        TerminalEditor *doc=[TerminalEditor new];
        doc.mode=mode;
        Session *s=[[Session alloc] initWithEngine:engine];
        s.application=mode%2 ? @"com.apple.Terminal" : @"com.googlecode.iterm2";
        s.ranker=smart;
        s.learning=[[LearnedWords alloc] initWithPath:@":memory:"];
        type(s,doc,@"bingdu fashengle ");
        assert([s.context isEqual:@"病毒发生了"]);
        // In-memory history never supplies synthetic positions to SQLite.
        NSArray *joined=[s.learning rank:@[] input:@"bingdufashengle"];
        assert((joined.count>0)==(mode==CursorNormal));
        type(s,doc,@"bianyi");
        assert([s.items.firstObject.text isEqual:@"变异"] && s.items.firstObject.consumed==6);
        type(s,doc,@" ");
        assert([s.context isEqual:@"病毒发生了变异"]);
        [s finishIn:(id<IMKTextInput>)doc];
        assert(!s.context.length);
        type(s,doc,@"zheduandaima bianyi");
        assert([s.context isEqual:@"这段代码"] && [s.items.firstObject.text isEqual:@"编译"]);
        [s clear];
        type(s,doc,@"bingdubianyi");
        NSUInteger index=[[s.items valueForKey:@"text"] indexOfObject:@"病毒"];
        assert(index!=NSNotFound && [s choose:index]);
        assert(!s.context.length && [s.raw isEqual:@"bianyi"] && [s.items.firstObject.text isEqual:@"变异"]);
        [s deliverTo:(id<IMKTextInput>)doc];
        // Partial preedit uses `inlinePrefix` to rank the remainder without entering committed `s.context` early.
        assert(!s.context.length && [s.inlinePrefix isEqual:@"病毒"] && [s.items.firstObject.text isEqual:@"变异"]);
        type(s,doc,@" ");
        assert([s.context isEqual:@"病毒变异"]);
        // Aborting after a partial pick must never leak the uncommitted prefix into committed `s.context`.
        [s clear];
        type(s,doc,@"bingdubianyi");
        index=[[s.items valueForKey:@"text"] indexOfObject:@"病毒"];
        assert(index!=NSNotFound && [s choose:index]);
        [s deliverTo:(id<IMKTextInput>)doc];
        assert(!s.context.length && [s.inlinePrefix isEqual:@"病毒"]);
        [s activateForClient:doc];
        assert(!s.context.length && !s.inlinePrefix.length);
        doc.marked=0;
        type(s,doc,@"bingdufashenglebianyi");
        assert([s.items.firstObject.text isEqual:@"病毒发生了变异"]);
        assert([s.items[1].text isEqual:@"病毒"] && s.items[1].consumed==6);
        type(s,doc,@"2");
        assert(!s.context.length && [s.inlinePrefix isEqual:@"病毒"] && [s.raw isEqual:@"fashenglebianyi"]);
        assert(doc.marked==s.inlinePrefix.length+s.raw.length);
        type(s,doc,@" ");
        assert([s.context isEqual:@"病毒发生了变异"] && !doc.marked);
        s.application=@"org.example.editor";
        assert(!s.context.length);
        if (mode!=CursorNormal) {
            type(s,doc,@"bingdu ");
            [s prepareContextIn:(id<IMKTextInput>)doc];
            if (mode==CursorNoMarkedRange) assert([s.context isEqual:@"病毒"]);
            else assert(!s.context.length);
        }
    }
    TerminalEditor *doc=[TerminalEditor new];
    doc.mode=CursorCells;
    Session *s=[[Session alloc] initWithEngine:engine];
    s.ranker=smart;
    s.application=@"com.apple.Terminal";
    type(s,doc,@"bingdu ");
    assert(s.context.length && doc.cursor==4);
    --doc.cursor;
    [s prepareContextIn:(id<IMKTextInput>)doc];
    assert(!s.context.length);
    type(s,doc,@"bingdu ");
    doc.selection=YES;
    [s prepareContextIn:(id<IMKTextInput>)doc];
    assert(!s.context.length);
    doc.selection=NO;
    doc.mode=CursorMissing;
    type(s,doc,@"bingdu ");
    assert(s.context.length);
    [s setValue:@(NSProcessInfo.processInfo.systemUptime-16) forKey:@"contextTime"];
    assert(!s.context.length);
    type(s,doc,@"bingdu ");
    TerminalEditor *other=[TerminalEditor new];
    other.mode=CursorMissing;
    [s prepareContextIn:(id<IMKTextInput>)other];
    assert(!s.context.length);
    type(s,doc,@"bingdu ");
    [s recordOutput:@"ASCII" endingAt:NSNotFound client:doc];
    assert(!s.context.length);
    // Chinese punctuation acts strictly as a clause-break signal and never enters pure-Chinese `s.context`.
    type(s,doc,@"bingdu ");
    assert([s.context isEqual:@"病毒"]);
    type(s,doc,@",");
    assert(!s.context.length);
    type(s,doc,@"nihao!");
    assert(!s.context.length);
    // Active idle timer purges `_context` from memory during sustained idle WITHOUT reading `s.context`,
    // and an older timer task cannot wipe newer committed text (sized for virtualized CI runners too).
    [s setValue:@0.20 forKey:@"contextIdleTimeout"];
    s.learning = [[LearnedWords alloc] initWithPath:@":memory:"];
    type(s,doc,@"bingdu ");
    assert([[s valueForKey:@"_context"] isEqual:@"病毒"]);
    assert([s valueForKey:@"_recent"] != nil);
    waitUntilNilKey(s, @"_context", 1.5);
    assert([s valueForKey:@"_context"] == nil && [s valueForKey:@"_commit"] == nil && [s valueForKey:@"_recent"] == nil);
    // Active preedit must NOT be deleted when prior committed context expires during mid-word pause,
    // and completing the word commits cleanly; reset context afterwards to isolate the next timer check.
    type(s,doc,@"bingdu ");
    type(s,doc,@"sh");
    assert([s.raw isEqual:@"sh"]);
    waitUntilNilKey(s, @"_context", 1.5);
    assert([s valueForKey:@"_context"] == nil && [s.raw isEqual:@"sh"] && [s.preedit isEqual:@"sh"]);
    type(s,doc,@"ijie ");
    assert([s.commit isEqual:@"世界"] && [[s valueForKey:@"_context"] isEqual:@"世界"]);
    [s resetContext];
    s.learning = nil;
    // P2: Non-Chinese / shortcut commit (where applyCommittedContext resets context) still releases `_commit` after idle timeout!
    QuickText *qt = [[QuickText alloc] initWithFile:[NSURL fileURLWithPath:@"/tmp/qp-nonexistent-phrases.txt"]];
    s.quickText = qt;
    type(s,doc,@";rq ");
    assert([s valueForKey:@"_commit"] != nil && [s valueForKey:@"_context"] == nil);
    waitUntilNilKey(s, @"_commit", 1.5);
    assert([s valueForKey:@"_commit"] == nil);
    s.quickText = nil;
    [s resetContext];
    [s setValue:@0.60 forKey:@"contextIdleTimeout"];
    type(s,doc,@"bingdu ");
    NSTimeInterval firstCommitAt = NSProcessInfo.processInfo.systemUptime;
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.18]];
    [s setValue:@1.30 forKey:@"contextIdleTimeout"];
    type(s,doc,@"fashengle ");
    NSTimeInterval secondCommitAt = NSProcessInfo.processInfo.systemUptime;
    NSString *ctxAfterSecond = [s valueForKey:@"_context"];
    if (![ctxAfterSecond isEqual:@"病毒发生了"]) {
        fprintf(stderr, "[SmartTests] post-second-commit context mismatch: dt=%.3fs ctxLen=%lu\n",
                secondCommitAt - firstCommitAt, (unsigned long)ctxAfterSecond.length);
    }
    assert([ctxAfterSecond isEqual:@"病毒发生了"]);
    while (NSProcessInfo.processInfo.systemUptime - firstCommitAt < 0.72) {
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
    NSTimeInterval afterFirstWindowAt = NSProcessInfo.processInfo.systemUptime;
    NSString *ctxAfterFirstWindow = [s valueForKey:@"_context"];
    if (![ctxAfterFirstWindow isEqual:@"病毒发生了"]) {
        fprintf(stderr, "[SmartTests] stale-timer window context mismatch: dt1=%.3fs dt2=%.3fs ctxLen=%lu\n",
                afterFirstWindowAt - firstCommitAt, afterFirstWindowAt - secondCommitAt,
                (unsigned long)ctxAfterFirstWindow.length);
    }
    assert([ctxAfterFirstWindow isEqual:@"病毒发生了"]);
    waitUntilNilKey(s, @"_context", 2.5);
    NSString *ctxAfterExpiry = [s valueForKey:@"_context"];
    if (ctxAfterExpiry != nil) {
        fprintf(stderr, "[SmartTests] expiry timeout mismatch: dt1=%.3fs dt2=%.3fs ctxLen=%lu\n",
                NSProcessInfo.processInfo.systemUptime - firstCommitAt,
                NSProcessInfo.processInfo.systemUptime - secondCommitAt,
                (unsigned long)ctxAfterExpiry.length);
    }
    assert(ctxAfterExpiry == nil);
    [s setValue:@15.0 forKey:@"contextIdleTimeout"];
    s.learning=[[LearnedWords alloc] initWithPath:@":memory:"];
    s.learning.paused=YES;
    type(s,doc,@"bingdu bianyi");
    assert([s.context isEqual:@"病毒"] && [s.items.firstObject.text isEqual:@"变异"]);
    s.learning.paused=NO;
    assert(![s.learning rank:@[] input:@"bingdu"].count);
}

// Hold the worker to force a real timeout and a second, busy lookup.
static void checkDeadline(SmartRanker *smart, NSArray *base) {
    dispatch_queue_t queue=[smart valueForKey:@"queue"];
    dispatch_semaphore_t resume=dispatch_semaphore_create(0);
    dispatch_async(queue,^{
        dispatch_semaphore_wait(resume,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC));
    });
    QPRankState *state=[smart newCompositionState];
    for (int i=0; i<2; i++) {
        assert([smart rank:base input:@"bianyi" context:@"病毒发生了" state:state]==base);
        assert(!state.strongContext);
    }
    dispatch_semaphore_signal(resume);
    dispatch_sync(queue,^{});
    assert(!state.strongContext);
    assert([[[base firstObject] text] isEqual:@"编译"]);
}

static void checkWorkContexts(Engine *engine, SmartRanker *smart) {
    for (NSArray<NSString *> *test in @[
        @[@"互联网", @"dachang", @"大厂"], @[@"猪", @"dachang", @"大肠"],
        @[@"都", @"na", @"拿"], @[@"输入", @"ciyuan", @"词元"],
        @[@"接口", @"liantiao", @"联调"], @[@"产品", @"paiqi", @"排期"],
        @[@"精神", @"neihao", @"内耗"], @[@"数据", @"maidian", @"埋点"]]) {
        NSArray<Candidate *> *base=[engine lookup:test[1]];
        NSArray<Candidate *> *ranked=[smart rank:base input:test[1] context:test[0]];
        assert([ranked.firstObject.text isEqual:test[2]] && ranked.firstObject.consumed==test[1].length);
    }
    LearnedWords *memory=[[LearnedWords alloc] initWithPath:@":memory:"];
    assert([memory setPreference:WordPin code:@"dachang" word:@"大肠"]);
    NSArray *ranked=[smart rank:[engine lookup:@"dachang"] input:@"dachang" context:@"互联网"];
    assert([[memory rank:ranked input:@"dachang"].firstObject.text isEqual:@"大肠"]);
}

static void checkComposition(Engine *engine, SmartRanker *smart) {
    Session *a=[[Session alloc] initWithEngine:engine];
    Session *b=[[Session alloc] initWithEngine:engine];
    a.ranker=b.ranker=smart;
    [a recordCommit:@"病毒发生了" at:0];
    [b recordCommit:@"这段代码还没有" at:0];
    for (NSUInteger i=0; i<6; ++i) {
        NSString *letter=[@"bianyi" substringWithRange:NSMakeRange(i,1)];
        assert([a key:0 characters:letter flags:0]);
        assert([b key:0 characters:letter flags:0]);
    }
    assert([a.items.firstObject.text isEqual:@"变异"] && [b.items.firstObject.text isEqual:@"编译"]);
    id saved=[a valueForKey:@"rankState"];
    assert(saved && [b valueForKey:@"rankState"] && saved!=[b valueForKey:@"rankState"]);
    assert([a key:kVK_Delete characters:@"\x7f" flags:0] && [a key:0 characters:@"i" flags:0]);
    assert(saved==[a valueForKey:@"rankState"] && [a.items.firstObject.text isEqual:@"变异"]);
    assert([b key:kVK_Escape characters:@"\x1b" flags:0] && ![b valueForKey:@"rankState"]);
    assert([a key:0 characters:@" " flags:0] && ![a valueForKey:@"rankState"]);
    assert([a key:0 characters:@"n" flags:0] && [a valueForKey:@"rankState"]!=saved);
    [a checkCursor:NSNotFound];
    assert(![a valueForKey:@"rankState"]);
    assert([a key:0 characters:@"i" flags:0] && [a valueForKey:@"rankState"]);
    a.application=@"org.example.other";
    assert(![a valueForKey:@"rankState"]);
    assert([a key:0 characters:@"h" flags:0] && [a valueForKey:@"rankState"]);
    [a clear];
    assert(![a valueForKey:@"rankState"]);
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

static void checkNameReadings(Engine *engine, SmartRanker *smart) {
    for (NSArray<NSString *> *sample in @[@[@"zhangxiaoming",@"张小明",@"张晓明"],
                                           @[@"wangjianguo",@"王建国",@"王健国"],
                                           @[@"lihaoran",@"李浩然",@"李皓然"]]) {
        NSString *key=sample[0], *expected=sample[1], *other=sample[2];
        LearnedWords *preferences=[[LearnedWords alloc] initWithPath:@":memory:"];
        assert(preferences);
        for (int pass=0; pass<3; ++pass) {
            Session *session=[[Session alloc] initWithEngine:engine];
            Editor *editor=[Editor new];
            session.ranker=smart;
            session.learning=preferences;
            if (pass==1) assert([preferences setPreference:WordPin code:key word:other]);
            if (pass==2) assert([preferences setPreference:WordDefault code:key word:other]);
            NSString *wanted=pass==1 ? other : expected;
            type(session,editor,key);
            assert([session.items.firstObject.text isEqual:wanted]);
            assert(session.items.firstObject.consumed==key.length);
            NSArray *texts=[session.items valueForKey:@"text"];
            assert([NSSet setWithArray:texts].count==texts.count);
            type(session,editor,@" ");
            assert([session.commit isEqual:wanted] && !session.raw.length && !editor.marked);
        }
    }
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

static void checkTwoSyllables(Engine *engine, SmartRanker *smart) {
    NSArray<Candidate *> *base = [engine lookup:@"shia"];
    for (NSNumber *size in @[@5, @7, @8]) {
        Session *session = [[Session alloc] initWithEngine:engine];
        session.ranker = smart;
        session.candidateCount = size.integerValue;
        Editor *editor = [Editor new];
        type(session, editor, @"shia");
        NSArray *texts = [session.items valueForKey:@"text"];
        assert([texts[0] isEqual:base[0].text] && [texts[1] isEqual:base[1].text]);
        assert([NSSet setWithArray:texts].count == texts.count);
        for (Candidate *item in base) assert([texts containsObject:item.text]);
        assert([texts[2] isEqual:@"是啊"] && session.items[2].consumed == 4);
        NSUInteger cut = [texts indexOfObject:@"是"];
        assert(cut < size.unsignedIntegerValue && session.items[cut].consumed == 3);
        type(session, editor, @"3");
        assert([session.commit isEqual:@"是啊"] && !session.raw.length && !editor.marked);
    }
}

static void checkInitialPairs(Engine *engine, SmartRanker *smart) {
    for (NSString *key in @[@"", @"xxxx", @"x'x", @"xi", @"XX", @"字母", @"x1"])
        assert(![engine segmentWordsForInitials:key].count);
    for (NSString *key in @[@"w", @"xx", @"jh", @"srf"]) {
        NSArray *words = [engine segmentWordsForInitials:key];
        assert(words.count && words.count <= (key.length == 2 ? 24u : 8u));
        assert([NSSet setWithArray:words].count == words.count);
        for (NSString *word in words) assert(word.length == key.length);
    }
    Session *session = [[Session alloc] initWithEngine:engine];
    session.ranker = smart;
    session.candidateCount = PageSize;
    Editor *editor = [Editor new];
    type(session, editor, @"xxjh");
    NSArray *texts = [session.items valueForKey:@"text"];
    assert([texts.firstObject isEqual:@"想想就好"]);
    assert([NSSet setWithArray:texts].count == texts.count);
    for (Candidate *item in [engine lookup:@"xxjh"]) assert([texts containsObject:item.text]);
    NSUInteger index = [texts indexOfObject:@"学习计划"];
    assert(index > 0 && index < PageSize);
    Candidate *choice = session.items[index];
    assert(choice.consumed == 4 && choice.composedInitials);
    type(session, editor, [@(index + 1) stringValue]);
    assert([session.commit isEqual:@"学习计划"] && !session.raw.length && !editor.marked);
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

static void checkCustomTies(Engine *engine, TestRanker *smart) {
    NSString *ctx=@"病毒发生了";
    assert([engine loadVocabularyText:@"编译\tbian yi\n变异\tbian yi\n便衣\tbian yi\t1\n" error:nil]);
    for (NSString *key in @[@"bianyi",@"by"]) {
        NSArray<Candidate *> *base=[engine lookup:key];
        assert(base.firstObject.customTieCount==2 && [base.firstObject.text isEqual:@"编译"]);
        assert([smart rank:base input:key context:@""]==base);
        NSArray<Candidate *> *ranked=[smart rank:base input:key context:ctx];
        assert(ranked.count==base.count && ranked[0]==base[1] && ranked[1]==base[0]);
        assert([ranked.firstObject.text isEqual:@"变异"] && ranked.firstObject.customWord);
        for (NSUInteger i=2;i<base.count;++i) assert(ranked[i]==base[i]);
    }
    assert([engine loadVocabularyText:@"编译\tbian yi\t2\n变异\tbian yi\t1\n" error:nil]);
    NSArray<Candidate *> *priority=[engine lookup:@"bianyi"];
    assert(!priority.firstObject.customTieCount && [smart rank:priority input:@"bianyi" context:ctx]==priority);
    assert([engine loadVocabularyText:@"编译\tbian yi\n便衣\tbian yi\n变异\tbian yi\t1\n" error:nil]);
    NSArray<Candidate *> *limited=[smart rank:[engine lookup:@"bianyi"] input:@"bianyi" context:ctx];
    assert([limited[2].text isEqual:@"变异"] && limited[2].customWord);
    assert([engine loadVocabularyText:@"西安\txi an\n先\txian\n" error:nil]);
    NSArray<Candidate *> *mixed=[engine lookup:@"xian"];
    assert(mixed.firstObject.customTieCount==2 && [smart rank:mixed input:@"xian" context:@"请"]==mixed);
    assert([engine loadVocabularyText:@"音乐\tyin yue\t5\n音悦\tyin yue\t3\n音乐\tyin le\t1\n" error:nil]);
    assert([[engine lookup:@"yinyue"].firstObject.text isEqual:@"音乐"]);
    assert([engine loadVocabularyText:@"" error:nil]);
    assert(![engine lookup:@"bianyi"].firstObject.customWord);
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
        BOOL nameScores=[NSFileManager.defaultManager fileExistsAtPath:
                         [contents stringByAppendingPathComponent:@"Resources/name-scores.json"]];
        if (nameScores) checkNameReadings(e,smart);
        double before=footprint();
        load(smart);
        if (nameScores) checkNameReadings(e,smart);
        for (int i=2;i<argc;i++) compare(e,smart,@(argv[i]));
        dispatch_sync([smart valueForKey:@"queue"],^{});
        checkDeadline(smart,base);
        smart.waitForScores=YES;
        checkCustomTies(e,smart);
        checkTwoSyllables(e,smart);
        checkInitialPairs(e,smart);
        checkWorkContexts(e,smart);
        checkSentence(e,smart,@"duchangdouzaiyingye",@"赌场都在营业",@"赌场都在营业");
        checkComposition(e,smart);
        checkOutputHistory(e,smart);
        NSArray<Candidate *> *result=[smart rank:base input:@"bianyi" context:@"病毒发生了"];
        assert([result.firstObject.text isEqual:@"变异"] && result.count==base.count);
        Candidate *custom=[Candidate new];
        custom.text=@"编译";
        custom.consumed=6;
        custom.customWord=YES;
        NSArray *pinned=@[custom,result.firstObject];
        assert([smart rank:pinned input:@"bianyi" context:@"病毒发生了"]==pinned);
        if ([NSFileManager.defaultManager fileExistsAtPath:
             [contents stringByAppendingPathComponent:@"Resources/pairs.qpl"]]) {
            // Deliberately omit the correct compound. One shared pass must be
            // able to supply both characters without dropping a partial choice.
            Candidate *literal=[Candidate new], *partial=[Candidate new];
            literal.text=@"点等";
            literal.consumed=8;
            literal.sentencePrefixLength=1;
            partial.text=@"点";
            partial.consumed=4;
            NSArray *original=@[literal,partial];
            NSArray<Candidate *> *expanded=[smart rank:original input:@"diandeng" context:@"打开房间的"];
            assert(expanded.count==3 && [expanded.firstObject.text isEqual:@"电灯"]);
            assert(expanded.firstObject.consumed==8 && expanded[1]==literal && expanded[2]==partial);
            literal.corrected=YES;
            assert([smart rank:original input:@"diandeng" context:@"打开房间的"]==original);
        }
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
        assert([[s.items valueForKey:@"text"] containsObject:@"坚持一下"]);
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
        // A global count should not override a clear decision in context.
        assert([s.items.firstObject.text isEqual:@"变异"]);
        assert([s.items[1].text isEqual:@"编译"]);
        [s clear];
        assert([s.learning setPreference:WordPin code:@"bianyi" word:@"编译"]);
        [s recordCommit:@"病毒发生了" at:0];
        type(s,doc,@"bianyi");
        assert([s.items.firstObject.text isEqual:@"编译"]);
        [s clear];
        assert([s.learning setPreference:WordDefault code:@"bianyi" word:@"编译"]);
        for (int i=0; i<8; ++i) [s.learning record:@{@"bianyi":@"变异"}];
        type(s,doc,@"bianyi");
        assert([s.items.firstObject.text isEqual:@"变异"]);
        [s clear];
        doc.cursor=0;
        type(s,doc,@"zheduandaima bianyi");
        assert([s.items.firstObject.text isEqual:@"编译"]);
        [s clear];
        // Learned 2..6-char phrases also inject into multi-word clauses & 6..16-char neural sentence lattice,
        // and immediately vanish on pause or erase.
        for (int i=0; i<2; ++i) [s.learning record:@{@"linshan":@"琳珊"}];
        doc.cursor=0;
        type(s,doc,@"wojiaolinshan");
        assert([s.items.firstObject.text isEqual:@"我叫琳珊"]);
        [s clear];
        doc.cursor=0;
        type(s,doc,@"womenhelinshanyiqiquchifan");
        assert([s.items.firstObject.text isEqual:@"我们和琳珊一起去吃饭"]);
        [s clear];
        s.learning.paused=YES;
        type(s,doc,@"wojiaolinshan");
        assert(![s.items.firstObject.text isEqual:@"我叫琳珊"]);
        [s clear];
        s.learning.paused=NO;
        assert([s.learning erase]);
        type(s,doc,@"wojiaolinshan");
        assert(![s.items.firstObject.text isEqual:@"我叫琳珊"]);
        [s clear];

        // 1.1.0 Code Review P1 regression: first-keystroke latency after learning writes at 0 / 500 / 3,900 entries
        // must stay well under the 2.0 ms budget while newly learned phrases remain immediately active in sentence ranking.
        {
            static NSString *const kSylPool[20] = {
                @"ba", @"bo", @"da", @"de", @"fa", @"fu", @"ga", @"ge", @"ha", @"he",
                @"ji", @"ju", @"ka", @"ke", @"la", @"le", @"ma", @"mi", @"na", @"ni"
            };
            int counts[3] = {0, 500, 3900};
            for (int ci = 0; ci < 3; ++ci) {
                const int targetN = counts[ci];
                LearnedWords *benchStore = [[LearnedWords alloc] initWithPath:@":memory:"];
                [benchStore performBatch:^{
                    for (int idx = 0; idx < targetN; ++idx) {
                        NSString *s0 = kSylPool[idx % 20];
                        NSString *s1 = kSylPool[(idx / 20) % 20];
                        NSString *s2 = kSylPool[(idx / 400) % 20];
                        NSString *code = [NSString stringWithFormat:@"%@%@%@", s0, s1, s2];
                        unichar wch[2] = {(unichar)(0x4e10 + (idx % 1800)), (unichar)(0x5600 + ((idx / 7) % 1800))};
                        NSString *w = [NSString stringWithCharacters:wch length:2];
                        [benchStore record:@{code: w}];
                        [benchStore record:@{code: w}];
                    }
                }];
                (void)[benchStore activePhraseEntries]; // Pre-warm snapshot as in review benchmark
                s.learning = benchStore;
                double samples[101];
                for (int trial = 0; trial < 101; ++trial) {
                    NSString *mutCode = [NSString stringWithFormat:@"ceshi%c%c", 'a' + (trial / 26), 'a' + (trial % 26)];
                    [benchStore record:@{mutCode: @"测试"}];
                    double t0 = NSProcessInfo.processInfo.systemUptime;
                    assert([s key:0 characters:@"a" flags:0]);
                    samples[trial] = (NSProcessInfo.processInfo.systemUptime - t0) * 1000.0;
                    [s clear];
                }
                for (int a = 0; a < 101; ++a) {
                    for (int b = a + 1; b < 101; ++b) {
                        if (samples[b] < samples[a]) { double tmp = samples[a]; samples[a] = samples[b]; samples[b] = tmp; }
                    }
                }
                double medMs = samples[50], p95Ms = samples[95];
                assert(medMs < 2.0);
                printf("First-key after record (%4d entries): median %.3f ms, p95 %.3f ms\n", targetN, medMs, p95Ms);
                if (targetN == 3900) {
                    // Full 256-entry phrase cache + 3,900 records: when a new word reaches uses=2 and enters the cache,
                    // the 3rd keystroke (which reads activePhraseEntries) must stay instant without rebuilding SQLite.
                    BOOL savedWait = smart.waitForScores;
                    smart.waitForScores = NO;
                    double k3Direct[51], k3Variant[51];
                    for (int t = 0; t < 51; ++t) {
                        NSString *evictCode = [NSString stringWithFormat:@"xinci%c%c", 'a' + (t / 26), 'a' + (t % 26)];
                        [benchStore record:@{evictCode: @"新词"}];
                        [benchStore record:@{evictCode: @"新词"}];
                        assert([s key:0 characters:@"w" flags:0]);
                        assert([s key:0 characters:@"a" flags:0]);
                        double td0 = NSProcessInfo.processInfo.systemUptime;
                        assert([s key:0 characters:@"n" flags:0]);
                        k3Direct[t] = (NSProcessInfo.processInfo.systemUptime - td0) * 1000.0;
                        [s clear];

                        NSString *evictCode2 = [NSString stringWithFormat:@"xincj%c%c", 'a' + (t / 26), 'a' + (t % 26)];
                        [benchStore record:@{evictCode2: @"新词"}];
                        [benchStore record:@{evictCode2: @"新词"}];
                        assert([s key:0 characters:@"w" flags:0]);
                        assert([s key:0 characters:@"o" flags:0]);
                        double tv0 = NSProcessInfo.processInfo.systemUptime;
                        assert([s key:0 characters:@"j" flags:0]);
                        k3Variant[t] = (NSProcessInfo.processInfo.systemUptime - tv0) * 1000.0;
                        [s clear];
                    }
                    dispatch_sync([smart valueForKey:@"queue"], ^{});
                    smart.waitForScores = savedWait;
                    for (int a = 0; a < 51; ++a) {
                        for (int b = a + 1; b < 51; ++b) {
                            if (k3Direct[b] < k3Direct[a]) {
                                double tmp = k3Direct[a]; k3Direct[a] = k3Direct[b]; k3Direct[b] = tmp;
                            }
                            if (k3Variant[b] < k3Variant[a]) {
                                double tmp = k3Variant[a]; k3Variant[a] = k3Variant[b]; k3Variant[b] = tmp;
                            }
                        }
                    }
                    assert(k3Direct[25] < 1.0);
                    assert(k3Variant[25] < 6.0);
                    printf("Third-key after full-cache eviction (3900 entries): syllable median %.3f ms (p95 %.3f ms), "
                           "mixed-variant median %.3f ms (p95 %.3f ms)\n",
                           k3Direct[25], k3Direct[48], k3Variant[25], k3Variant[48]);

                    for (int r = 0; r < 2; ++r) [benchStore record:@{@"linshan": @"琳珊"}];
                    doc.cursor = 0;
                    type(s, doc, @"wojiaolinshan");
                    assert([s.items.firstObject.text isEqual:@"我叫琳珊"]);
                    [s clear];
                }
            }
            s.learning = [[LearnedWords alloc] initWithPath:@":memory:"];
        }

        // Shared SmartRanker memory-warning cooldown across enable/warmUp cycles:
        {
            [smart enterMemoryCooldown:15.0];
            assert(smart.inMemoryCooldown && !smart.ready);
            [smart warmUp];
            smart.enabled = NO;
            smart.enabled = YES;
            [smart warmUp];
            assert(smart.inMemoryCooldown && !smart.ready);
            NSArray *coolSent = [e lookup:@"bingdufashenglebianyi"];
            assert([smart rank:coolSent input:@"bingdufashenglebianyi" context:@""] == coolSent);
            [smart enterMemoryCooldown:0];
            [smart enterMemoryCooldown:0.03];
            assert(smart.inMemoryCooldown);
            [NSThread sleepForTimeInterval:0.05];
            assert(!smart.inMemoryCooldown);
            smart.enabled = NO;
            assert([smart rank:coolSent input:@"bingdufashenglebianyi" context:@""] == coolSent);
            assert(!smart.ready);
            load(smart);
            assert(smart.ready);
        }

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
