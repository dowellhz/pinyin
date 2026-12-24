#import "InputModes.h"
#import "Session.h"
#import <Carbon/Carbon.h>

static void type(Session *s, NSString *keys) {
    for (NSUInteger i=0;i<keys.length;i++) {
        NSString *key=[keys substringWithRange:NSMakeRange(i,1)];
        assert([s key:0 characters:key flags:0]);
    }
}
static void typeEnglish(Session *s, NSString *keys) {
    for (NSUInteger i=0; i<keys.length; ++i)
        assert([s englishKey:0 characters:[keys substringWithRange:NSMakeRange(i,1)] flags:0]);
}
static void checkEnglish(Engine *engine) {
    Session *s=[[Session alloc] initWithEngine:engine];
    typeEnglish(s,@"h");
    assert(s.englishComposition && [s.preedit isEqual:@"h"] && s.items.count>=PageSize);
    [s englishKey:kVK_PageDown characters:@"" flags:0];
    assert(s.pageStart==PageSize);
    NSString *next=s.items[PageSize].text;
    assert([s englishKey:kVK_ANSI_1 characters:@"1" flags:0]);
    assert([s.commit isEqual:next] && !s.englishComposition);
    typeEnglish(s,@"hel");
    assert([s.items.firstObject.text isEqual:@"hello"]);
    assert([s.items[1].text isEqual:@"help"]);
    assert(![s englishKey:kVK_ANSI_Keypad2 characters:@"2" flags:NSEventModifierFlagNumericPad]);
    assert([s englishKey:kVK_ANSI_2 characters:@"2" flags:0] && [s.commit isEqual:@"help"]);
    typeEnglish(s,@"hel");
    NSString *last=s.items[7].text;
    assert([s englishKey:kVK_ANSI_8 characters:@"8" flags:0] && [s.commit isEqual:last]);
    typeEnglish(s,@"hel");
    assert([s englishKey:kVK_Escape characters:@"" flags:0] && [s.commit isEqual:@"hel"]);
    assert(![s englishKey:kVK_ANSI_2 characters:@"2" flags:0]);
    typeEnglish(s,@"hel");
    assert([s englishKey:kVK_DownArrow characters:@"" flags:0]);
    assert([s englishKey:kVK_Tab characters:@"\t" flags:0]);
    assert([s.commit isEqual:@"help"] && !s.raw.length && !s.items.count);
    typeEnglish(s,@"Hel");
    assert([s.items.firstObject.text isEqual:@"Hello"]);
    assert([s choose:0] && [s.commit isEqual:@"Hello"]);
    typeEnglish(s,@"HEL");
    assert([s.items.firstObject.text isEqual:@"HELLO"]);
    assert([s englishKey:kVK_Escape characters:@"" flags:0] && [s.commit isEqual:@"HEL"]);
    typeEnglish(s,@"githx");
    assert([s englishKey:kVK_Delete characters:@"" flags:0]);
    assert([s.items.firstObject.text isEqual:@"GitHub"]);
    assert([s englishKey:kVK_Tab characters:@"\t" flags:0] && [s.commit isEqual:@"GitHub"]);
    NSDictionary *words=@{@"anthro":@"Anthropic", @"langch":@"LangChain",
                          @"pych":@"PyCharm", @"ebit":@"EBITDA"};
    for (NSString *prefix in words) {
        typeEnglish(s,prefix);
        assert([s.items.firstObject.text isEqual:words[prefix]]);
        [s clear];
    }
    typeEnglish(s,@"women");
    assert([s.items.firstObject.text isEqual:@"women"]);
    for (Candidate *item in s.items) assert([item.text.lowercaseString hasPrefix:@"women"]);
    assert(![s englishKey:kVK_Space characters:@" " flags:0]);
    assert([s.preedit isEqual:@"women"]);
    [s clear];
    typeEnglish(s,@"Python");
    assert(![s englishKey:kVK_ANSI_3 characters:@"3" flags:0]);
    assert(![s englishKey:kVK_ANSI_V characters:@"v" flags:NSEventModifierFlagCommand]);
    assert(![s englishKey:kVK_Tab characters:@"\t" flags:NSEventModifierFlagShift]);
    assert([s.raw isEqual:@"Python"]);
    [s clear];
    typeEnglish(s,@"zzzzzzzzzz");
    assert(!s.items.count && ![s englishKey:kVK_Tab characters:@"\t" flags:0]);
    [s clear];
    typeEnglish(s,@"a");
    assert([s englishKey:kVK_Delete characters:@"" flags:0] && !s.englishComposition && !s.raw.length);
    engine.disableEnglish=YES;
    assert(![s englishKey:0 characters:@"h" flags:0] && !s.raw.length);
    engine.disableEnglish=NO;
}
static void checkModes(void) {
    ShiftTap *shift=[ShiftTap new];
    assert(![shift flags:NSEventModifierFlagShift key:kVK_Shift at:1]);
    assert([shift flags:0 key:kVK_Shift at:1.18]);
    [shift flags:NSEventModifierFlagShift key:kVK_RightShift at:2];
    [shift cancel];
    assert(![shift flags:0 key:kVK_RightShift at:2.1]);
    [shift flags:NSEventModifierFlagShift key:kVK_Shift at:3];
    assert(![shift flags:0 key:kVK_Shift at:3.9]);
    [shift flags:NSEventModifierFlagShift key:kVK_Shift at:4];
    [shift flags:NSEventModifierFlagShift|NSEventModifierFlagCommand key:kVK_Command at:4.1];
    assert(![shift flags:0 key:kVK_Shift at:4.18]);
    // Duplicate notifications and missing key codes can occur independently.
    for (NSNumber *side in @[@(kVK_Shift),@(kVK_RightShift),@0]) {
        NSUInteger code=side.unsignedIntegerValue;
        assert(![shift flags:NSEventModifierFlagShift key:code at:5]);
        assert(![shift flags:NSEventModifierFlagShift key:code at:5.1]);
        assert([shift flags:0 key:0 at:5.41]);
        assert(![shift flags:0 key:code at:5.42]);
        [shift flags:NSEventModifierFlagShift key:0 at:6];
        assert([shift flags:0 key:code at:6.1]);
        [shift flags:NSEventModifierFlagShift key:code at:7];
        [shift flags:NSEventModifierFlagShift key:code at:7.49];
        assert(![shift flags:0 key:code at:7.6]);
    }
    [shift flags:NSEventModifierFlagShift key:kVK_Shift at:8];
    [shift flags:NSEventModifierFlagShift key:kVK_RightShift at:8.02];
    assert(![shift flags:0 key:kVK_Shift at:8.1]);
    [shift flags:NSEventModifierFlagShift key:kVK_Shift at:9];
    [shift flags:NSEventModifierFlagShift|NSEventModifierFlagCommand key:0 at:9.01];
    [shift flags:NSEventModifierFlagShift key:0 at:9.02];
    assert(![shift flags:0 key:0 at:9.1]);
    assert(![shift flags:0 key:0 at:10]);
    NSString *name=NSUUID.UUID.UUIDString;
    NSUserDefaults *prefs=[[NSUserDefaults alloc] initWithSuiteName:name];
    InputModes *m=[[InputModes alloc] initWithDefaults:prefs];
    assert(!m.remember && m.tapEnabled);
    [m enter:@"com.apple.Terminal"];
    assert(!m.useEnglish);
    [m enter:@"example.chat"];
    m.remember=YES;
    m.useEnglish=NO;
    [m enter:@"com.apple.Terminal"];
    assert(m.useEnglish);
    m.useEnglish=NO;
    [m enter:@"example.chat"];
    assert([m shouldRestore:@"example.chat" current:@"com.apple.keylayout.ABC" secure:NO]);
    assert(![m shouldRestore:@"example.chat" current:@"com.apple.keylayout.ABC" secure:YES]);
    assert(![m shouldRestore:@"example.chat" current:@"other.input" secure:NO]);
    assert(![m shouldRestore:@"other.app" current:@"com.apple.keylayout.ABC" secure:NO]);
    m.useEnglish=YES;
    InputModes *again=[[InputModes alloc] initWithDefaults:prefs];
    [again enter:@"example.chat"];
    assert(again.useEnglish);
    [again enter:@"com.apple.Terminal"];
    assert(!again.useEnglish);
    [again forget];
    assert(![again shouldRestore:@"com.apple.Terminal" current:@"com.apple.keylayout.ABC" secure:NO]);
    [prefs removePersistentDomainForName:name];
}
@interface FakeBoard : NSObject
@property(nonatomic) NSInteger changeCount;
@property(nonatomic,copy) NSString *value;
@property(nonatomic,copy) NSArray *types;
@property(nonatomic) NSUInteger reads;
@end
@implementation FakeBoard
- (NSString *)stringForType:(NSString *)type {
    assert([type isEqual:NSPasteboardTypeString]);
    ++_reads; return _value;
}
@end
static void checkClipboard(QuickText *q) {
    FakeBoard *board=[FakeBoard new];
    board.changeCount=700;
    board.types=@[NSPasteboardTypeString];
    board.value=@"hello";
    [q capture:(id)board secure:NO];
    assert(!board.reads);
    q.historyEnabled=YES;
    ++board.changeCount;
    [q capture:(id)board secure:YES];
    assert(!board.reads);
    board.types=@[NSPasteboardTypeString,@"org.nspasteboard.ConcealedType"];
    ++board.changeCount;
    [q capture:(id)board secure:NO];
    assert(!board.reads);
    board.types=@[NSPasteboardTypeString];
    for (int i=0;i<20;i++) {
        board.value=[@(i) stringValue];
        ++board.changeCount;
        [q capture:(id)board secure:NO];
    }
    ++board.changeCount;
    [q capture:(id)board secure:NO];
    assert(q.history.count==12 && [q.history.firstObject isEqual:@"19"] && [q.history.lastObject isEqual:@"8"]);
    q.historyEnabled=NO;
    assert(!q.history.count);
}
int main(int argc, const char **argv) {
    @autoreleasepool {
        assert(argc==2);
        checkModes();
        Engine *e=[[Engine alloc] initWithPath:@(argv[1])];
        assert(e);
        checkEnglish(e);
        NSDictionary *examples=@{@"nihso":@"你好", @"nihoa":@"你好", @"nihhao":@"你好",
           @"zhonguo":@"中国", @"zhongugo":@"中国", @"wojintianxiangqubeijing":@"我今天想去北京",
           @"beijing":@"北京", @"shanghai":@"上海", @"claude":@"Claude",@"github":@"GitHub",@"python":@"Python",@"hello":@"hello",
           @"wozaiyongclaude":@"我在用Claude",@"woyongcodex":@"我用Codex",
           @"wozaibeijing":@"我在北京",@"women":@"我们",@"woaini":@"我爱你",
           @"nihaoshijie":@"你好世界",@"wozaiyongClaude":@"我在用Claude"};
        for (NSString *key in examples) {
            NSArray *items=[e lookup:key];
            if (![key isEqual:@"zhonguo"] && ![[items.firstObject text] isEqual:examples[key]]) NSLog(@"%@ => %@",key,[items valueForKey:@"text"]);
            if ([key isEqual:@"zhonguo"]) assert([[items valueForKey:@"text"] indexOfObject:examples[key]]<PageSize);
            else assert([[items.firstObject text] isEqual:examples[key]]);
        }
        assert([[[e lookup:@"gith"] valueForKey:@"text"] containsObject:@"GitHub"]);
        assert([[[e lookup:@"women"] valueForKey:@"text"] containsObject:@"women"]);
        e.disableEnglish=YES;
        assert(![[[e lookup:@"github"] valueForKey:@"text"] containsObject:@"GitHub"]);
        e.disableEnglish=NO;
        Session *s=[[Session alloc] initWithEngine:e];
        NSURL *file=[NSFileManager.defaultManager.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString];
        assert([@"# comment\nhf 你好，稍后联系\nhf 收到，谢谢" writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        QuickText *q=[[QuickText alloc] initWithFile:file];
        s.quickText=q;
        checkClipboard(q);
        type(s,@";hf2");
        assert([s.commit isEqual:@"收到，谢谢"] && !s.raw.length);
        type(s,@";dy");
        assert([[s.items valueForKey:@"text"] containsObject:@"你好，稍后联系"]);
        [s clear];
        type(s,@";rq1");
        assert(s.commit.length==10);
        type(s,@";;");
        assert([s.commit isEqual:@"；"]);
        type(s,@";xmzhangxiaoming");
        assert([s.items.firstObject.text isEqual:@"张"]);
        type(s,@"1");
        assert([s.preedit isEqual:@"张xiaoming"]);
        assert([s.items.firstObject.text isEqual:@"晓"]);
        type(s,@"11");
        assert([s.commit isEqual:@"张晓明"] && !s.raw.length);
        type(s,@";xmouyangzihao1111");
        assert([s.commit isEqual:@"欧阳子豪"] && !s.raw.length);
        type(s,@";xmwangyutong111");
        assert([s.commit isEqual:@"王雨桐"] && !s.raw.length);
        type(s,@"shi");
        NSString *eighth=s.items[7].text;
        type(s,@"8");
        assert([s.commit isEqual:eighth]);
        type(s,@"shi");
        [s key:kVK_DownArrow characters:@"" flags:0];
        assert(s.expanded && s.pageStart==0 && !s.selection);
        [s key:kVK_DownArrow characters:@"" flags:0];
        assert(s.selection==8);
        NSString *sixteen=s.items[15].text;
        type(s,@"8");
        assert([s.commit isEqual:sixteen]);
        type(s,@"shi");
        [s key:kVK_DownArrow characters:@"" flags:0];
        [s turnPage:1];
        assert(s.pageStart==24);
        [s key:kVK_Escape characters:@"" flags:0];
        assert(!s.expanded && s.items.count);
        [s clear];
        type(s,@"wozaiyongClaude ");
        assert([s.commit isEqual:@"我在用Claude"]);
        [NSFileManager.defaultManager removeItemAtURL:file error:nil];
        puts("English, mixed input, typos, shortcuts, clipboard, names, eight-column navigation, Shift and app modes OK");
    }
}
