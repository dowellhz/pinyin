#import "InputModes.h"
#import "Session.h"
#import <Carbon/Carbon.h>

static void type(Session *s, NSString *keys) {
    for (NSUInteger i=0;i<keys.length;i++) {
        NSString *key=[keys substringWithRange:NSMakeRange(i,1)];
        assert([s key:0 characters:key flags:0]);
    }
}
static void checkOfflineTools(Engine *engine, NSURL *file) {
    Session *s = [[Session alloc] initWithEngine:engine];
    s.quickText = [[QuickText alloc] initWithFile:file];
    type(s,@";fhjiantou1");
    assert([s.commit isEqual:@"→"]);
    type(s,@";ugongchang ");
    assert([s.commit isEqual:@"张"]);
    type(s,@";uszhh");
    assert([[s.items valueForKey:@"text"] containsObject:@"日"]);
    [s clear];
    assert([[engine charactersForStrokes:@"zhzphzn"] containsObject:@"张"]);
    assert([[engine charactersForStrokes:@"szpn"] containsObject:@"水"]);
    assert(![engine charactersForStrokes:@"abc"].count);
    type(s,@";v2+3*4 ");
    assert([s.commit isEqual:@"14"] && !s.raw.length);
    type(s,@";v10001.05=");
    assert([s.commit isEqual:@"壹万零壹元零伍分"]);
    type(s,@";v0.1+0.2 ");
    assert([s.commit isEqual:@"0.3"]);
    type(s,@";v1/0 ");
    assert(!s.commit.length && [s.raw isEqual:@";v1/0"]);
    assert([s key:kVK_Escape characters:@"" flags:0]);
    type(s,@";v3.14159 ");
    assert([s.commit isEqual:@"3.14159"]);
    s.spelling = QPMSPinyin;
    s.quickPick = YES;
    type(s,@"m;");
    assert([s.syllableLabel isEqual:@"ming"]);
    [s clear];
    type(s,@"oj");
    assert([s.syllableLabel isEqual:@"an"]);
    [s clear];
    type(s,@"nihk ");
    assert([s.commit isEqual:@"你好"]);
    s.spelling = QPNatural;
    s.typingOptions = QPParallelPinyin;
    type(s,@"xian");
    assert([s.syllableLabel isEqual:@"xi an"]);
    NSString *full = [engine literalWordForSounds:@[@"xian"]];
    NSUInteger slot = [[s.items valueForKey:@"text"] indexOfObject:full];
    assert(slot < PageSize && [s choose:slot] && !s.raw.length && [s.commit isEqual:full]);
    s.spelling = QPFullPinyin;
    for (NSString *key in @[@"'",@"]"]) {
        s.typingOptions = [key isEqual:@"'"] ? QPQuotePick : QPBracketPick;
        type(s,@"shi");
        NSString *expected = s.items[2].text;
        type(s,key);
        assert([s.commit isEqual:expected]);
    }
    s.typingOptions = QPTraditional | QPWideASCII | QPSmartASCII;
    type(s,@"zhongguo");
    assert([[s displayTextForCandidate:s.items.firstObject] isEqual:@"中國"]);
    type(s,@" ");
    assert([s.commit isEqual:@"中國"]);
    type(s,@"9");
    assert([s.commit isEqual:@"９"]);
    type(s,@"name@example.com ");
    assert([s.commit isEqual:@"name@example.com"]);
    type(s,@"abc");
    assert([s key:kVK_Return characters:@"\r" flags:0] && [s.commit isEqual:@"abc"]);
    type(s,@";dt1");
    assert(s.commit.length == 11 && [s.commit hasPrefix:@"日"]);
    [s.quickText preparePhrases];
    assert([[s.quickText directPhrases:@"dt"].firstObject isEqual:s.commit]);
    type(s,@";fh1");
    assert([s.commit isEqual:@"原短语"]);
    type(s,@";:fh1");
    assert([s.commit isEqual:@"→"]);
    puts("PASS tools, dates, layout collisions, parallel readings and output formats");
}

static void checkMixedWords(Engine *engine) {
    Session *s=[[Session alloc] initWithEngine:engine];
    NSDictionary *words=@{@"anthro":@"Anthropic", @"langch":@"LangChain",
                          @"pych":@"PyCharm", @"ebit":@"EBITDA", @"gith":@"GitHub",
                          @"hel":@"hello", @"women":@"women", @"woyongcodex":@"我用Codex"};
    for (NSString *prefix in words) {
        type(s,prefix);
        NSUInteger i=[[s.items valueForKey:@"text"] indexOfObject:words[prefix]];
        assert(i<PageSize);
        type(s,[@(i+1) stringValue]);
        assert([s.commit isEqual:words[prefix]] && !s.raw.length);
    }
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
    assert(m.pagingKeys == QPPageDefault && !(m.pagingKeys & QPPageTab));
    m.pagingKeys = QPPageOriginal;
    assert([[InputModes alloc] initWithDefaults:prefs].pagingKeys == QPPageOriginal);
    m.pagingKeys = QPPageArrows | QPPageTab;
    assert([[InputModes alloc] initWithDefaults:prefs].pagingKeys == (QPPageArrows | QPPageTab));
    assert(!m.remember && !m.restoreFromABC && m.tapEnabled);
    [m enter:@"com.apple.Terminal"];
    assert(!m.useEnglish);
    [m enter:@"example.chat"];
    m.remember=YES;
    m.useEnglish=NO;
    [m enter:@"com.apple.Terminal"];
    assert(m.useEnglish);
    m.useEnglish=NO;
    [m enter:@"example.chat"];
    assert(![m shouldRestore:@"example.chat" current:@"com.apple.keylayout.ABC" secure:NO]);
    assert(![[InputModes alloc] initWithDefaults:prefs].restoreFromABC);
    m.restoreFromABC=YES;
    assert([m shouldRestore:@"example.chat" current:@"com.apple.keylayout.ABC" secure:NO]);
    assert([m shouldRestore:@"example.chat" current:@"com.apple.keylayout.ABC" secure:NO sourceChanged:NO]);
    assert(![m shouldRestore:@"example.chat" current:@"com.apple.keylayout.ABC" secure:NO sourceChanged:YES]);
    assert(![m shouldRestore:@"example.chat" current:@"com.apple.keylayout.ABC" secure:YES]);
    assert(![m shouldRestore:@"example.chat" current:@"other.input" secure:NO]);
    assert(![m shouldRestore:@"other.app" current:@"com.apple.keylayout.ABC" secure:NO]);
    m.useEnglish=YES;
    InputModes *again=[[InputModes alloc] initWithDefaults:prefs];
    assert(again.restoreFromABC);
    [again enter:@"example.chat"];
    assert(again.useEnglish);
    assert(![again shouldRestore:@"example.chat" current:@"com.apple.keylayout.ABC" secure:NO]);
    [again enter:@"com.apple.Terminal"];
    assert(!again.useEnglish);
    [prefs removeObjectForKey:@"RestoreFromABC"];
    again=[[InputModes alloc] initWithDefaults:prefs];
    [again enter:@"com.apple.Terminal"];
    assert(again.restoreFromABC && [again shouldRestore:@"com.apple.Terminal" current:@"com.apple.keylayout.ABC" secure:NO]);
    again.restoreFromABC=NO;
    again=[[InputModes alloc] initWithDefaults:prefs];
    [again enter:@"com.apple.Terminal"];
    assert(!again.useEnglish && ![again shouldRestore:@"com.apple.Terminal" current:@"com.apple.keylayout.ABC" secure:NO]);
    again.restoreFromABC=YES;
    again.remember=NO;
    assert(![again shouldRestore:@"com.apple.Terminal" current:@"com.apple.keylayout.ABC" secure:NO]);
    again.remember=YES;
    [again forget];
    assert(![again shouldRestore:@"com.apple.Terminal" current:@"com.apple.keylayout.ABC" secure:NO]);
    [prefs removePersistentDomainForName:name];
}
static void checkApplicationRules(void) {
    NSString *name = NSUUID.UUID.UUIDString;
    NSUserDefaults *prefs = [[NSUserDefaults alloc] initWithSuiteName:name];
    InputModes *m = [[InputModes alloc] initWithDefaults:prefs];
    NSString *term = @"com.apple.Terminal", *chat = @"example.chat";
    [m enter:term];
    assert(m.showStatus && !m.useEnglish && !m.usesEnglishPunctuation);
    m.showStatus = NO;
    m.englishPunctuation = YES;
    m.appLanguage = QPLanguageEnglish;
    assert(m.useEnglish && [m.statusText isEqual:@"英文直输"]);
    m.useEnglish = NO;
    [m enter:term];
    assert(!m.useEnglish && m.usesEnglishPunctuation);
    [m enter:chat];
    assert(!m.useEnglish && m.appLanguage == QPLanguageInherit);
    m.appPunctuation = QPPunctuationChinese;
    assert(!m.usesEnglishPunctuation && [m.statusText isEqual:@"中文输入 · 中文标点"]);
    m.useEnglish = YES;
    [m enter:term];
    assert(m.useEnglish && m.usesEnglishPunctuation);
    m.useEnglish = NO;
    m.appLanguage = QPLanguageRemember;
    assert(m.hasRememberedLanguages);
    [m enter:chat];
    assert(m.useEnglish && !m.usesEnglishPunctuation);
    m.appLanguage = QPLanguageChinese;
    m.useEnglish = YES;
    [m enter:term];
    assert(!m.useEnglish && !m.remember);
    m.restoreFromABC = YES;
    assert(![m shouldRestore:term current:@"com.apple.keylayout.ABC" secure:NO]);
    assert(![m shouldRestore:term current:@"com.apple.keylayout.ABC" secure:YES]);
    [m enter:chat];
    assert(!m.useEnglish);
    m.englishPunctuation = NO;
    m.appPunctuation = QPPunctuationEnglish;
    m = [[InputModes alloc] initWithDefaults:prefs];
    [m enter:chat];
    assert(!m.showStatus && m.appLanguage == QPLanguageChinese && m.usesEnglishPunctuation);
    [m enter:term];
    assert(m.appLanguage == QPLanguageRemember && !m.useEnglish && !m.usesEnglishPunctuation);
    m.appLanguage = QPLanguageEnglish;
    m.useEnglish = NO;
    assert(![m shouldRestore:term current:@"com.apple.keylayout.ABC" secure:NO]);
    [m enter:nil];
    assert(!m.application.length && m.appLanguage == QPLanguageInherit);
    m.appLanguage = QPLanguageChinese;
    [m enter:term];
    assert(m.useEnglish);
    m.appLanguage = QPLanguageInherit;
    [m enter:chat];
    m.appLanguage = QPLanguageInherit;
    m.appPunctuation = QPPunctuationInherit;
    assert(!m.usesEnglishPunctuation && ![prefs dictionaryForKey:@"ApplicationLanguages"].count);
    assert(![prefs dictionaryForKey:@"ApplicationPunctuation"].count);
    [m forget];
    assert(!m.hasRememberedLanguages);
    [prefs removePersistentDomainForName:name];
}

@interface LimitedEngine : Engine
@property(nonatomic) NSUInteger limit;
@end
@implementation LimitedEngine
- (NSArray<Candidate *> *)lookup:(NSString *)input {
    NSArray *items = [super lookup:input];
    return [items subarrayWithRange:NSMakeRange(0, MIN(items.count, _limit))];
}
@end

static void checkPaging(NSString *path) {
    LimitedEngine *engine = [[LimitedEngine alloc] initWithPath:path];
    engine.limit = GridSize + 1;
    Session *s = [[Session alloc] initWithEngine:engine];
    s.pagingKeys = QPPageDefault;
    type(s, @"shi");
    assert(s.items.count == GridSize + 1);
    NSString *tenth = s.items[9].text;
    assert([s key:kVK_DownArrow characters:@"" flags:NSEventModifierFlagFunction | NSEventModifierFlagNumericPad]);
    assert(s.expanded && s.selection == PageSize && !s.commit);
    type(s, @"2");
    assert([s.commit isEqual:tenth]);

    type(s, @"shi,");
    assert([s.commit hasSuffix:@"，"] && !s.raw.length);
    type(s, @"shi.");
    assert(s.pageStart == PageSize && !s.expanded);
    type(s, @"]");
    assert(s.pageStart == 2 * PageSize);
    type(s, @"[");
    assert(s.pageStart == PageSize);
    type(s, @",");
    assert(!s.selection && !s.commit);
    type(s, @"=.");
    assert(s.selection == 2 * PageSize);
    assert([s key:kVK_DownArrow characters:@"" flags:0]);
    assert(s.selection == GridSize && s.pageStart == GridSize);
    type(s, @".]2");
    assert(s.selection == GridSize && !s.commit);
    assert([s key:kVK_UpArrow characters:@"" flags:0]);
    assert(s.selection == 2 * PageSize && !s.pageStart && s.expanded);
    type(s, @".");
    assert(s.selection == GridSize);
    assert([s key:kVK_Escape characters:@"" flags:0]);
    assert(!s.expanded && s.selection == GridSize);
    type(s, @"-");
    assert(s.selection == 2 * PageSize);
    [s clear];

    engine.limit = PageSize + 1;
    type(s, @"shi");
    assert([s key:kVK_RightArrow characters:@"" flags:0]);
    assert([s key:kVK_DownArrow characters:@"" flags:0]);
    assert(s.selection == PageSize && s.expanded);
    assert([s key:kVK_UpArrow characters:@"" flags:0] && !s.selection);
    assert([s key:kVK_UpArrow characters:@"" flags:0] && !s.expanded);
    s.pagingKeys = QPPageTab;
    assert([s key:kVK_Tab characters:@"\t" flags:0] && s.selection == PageSize);
    assert([s key:kVK_Tab characters:@"\t" flags:NSEventModifierFlagShift] && !s.selection);
    type(s, @".");
    assert([s.commit hasSuffix:@"。"]);
    assert(![s key:kVK_Tab characters:@"\t" flags:0]);
    s.pagingKeys = QPPageDefault;
    type(s, @"shi");
    assert(![s key:0 characters:@"." flags:NSEventModifierFlagCommand]);
    assert(!s.selection && !s.commit);
    assert([s key:0 characters:@">" flags:NSEventModifierFlagShift] && [s.commit hasSuffix:@"》"]);
    engine.limit = PageSize;
    type(s, @"shi,");
    assert([s.commit hasSuffix:@"，"]);
    type(s, @"shi]");
    assert([s.commit hasSuffix:@"】"]);
    assert(![s key:0 characters:@"1" flags:0] && ![s key:0 characters:@"." flags:0]);

    s.typingOptions = QPSmartASCII;
    type(s, @"shi.");
    assert([s.commit hasSuffix:@"。"] && !s.raw.length);
    engine.limit = GridSize + 1;
    for (NSNumber *width in @[@5,@7,@8]) {
        s.candidateCount = width.integerValue;
        type(s, @"shi.");
        assert(s.pageStart == s.candidateCount);
        type(s, @",");
        assert(!s.pageStart && !s.commit);
        type(s, @"a");
        assert([s.preedit isEqual:@"shia"]);
        [s clear];
        type(s, @"shi..a");
        assert([s.preedit isEqual:@"shia"]);
        [s clear];
        type(s, @"shi.");
        [s turnPage:-1];
        type(s, @"a");
        assert([s.preedit isEqual:@"shia"]);
        [s clear];
    }
    s.pagingKeys = QPPageOriginal;
    type(s, @"ni.");
    assert([s.commit hasSuffix:@"。"] && !s.raw.length);
    s.pagingKeys = QPPageDefault;
    s.englishPunctuation = YES;
    type(s, @"shi,");
    assert([s.commit hasSuffix:@","]);
    s.typingOptions |= QPEditPinyin;
    type(s, @"ni.hao");
    assert(s.preeditSelection.location == s.preedit.length);
    assert([s key:kVK_LeftArrow characters:@"" flags:0]);
    assert([s.preedit isEqual:@"nihao"] && s.preeditSelection.location == 4);
    [s clear];
    type(s, @"mail.example.com/");
    assert([s.preedit isEqual:@"mail.example.com/"]);
    assert([s key:kVK_Delete characters:@"" flags:0]);
    assert([s.items.firstObject.text isEqual:@"mail.example.com"]);
    type(s, @" ");
    assert([s.commit isEqual:@"mail.example.com"]);
}

@interface FakeBoard : NSObject
@property(nonatomic) NSInteger changeCount;
@property(nonatomic,copy) NSString *value;
@property(nonatomic,copy) NSArray *types;
@property(nonatomic) NSUInteger reads;
@property(nonatomic) NSUInteger typeQueries;
@end
@implementation FakeBoard
- (NSArray *)types {
    ++_typeQueries;
    return _types;
}
- (NSString *)stringForType:(NSString *)type {
    assert([type isEqual:NSPasteboardTypeString]);
    ++_reads; return _value;
}
@end
@interface FakeBoardItem : NSObject
@property(nonatomic,copy) NSArray<NSString *> *types;
@end
@implementation FakeBoardItem
@end
@interface DataBoard : FakeBoard
@property(nonatomic,copy) NSData *rawData;
@property(nonatomic,copy) NSArray *pasteboardItems;
@property(nonatomic) NSUInteger dataReads;
@end
@implementation DataBoard
- (NSData *)dataForType:(NSString *)type {
    assert([type isEqual:NSPasteboardTypeString]);
    ++_dataReads;
    return _rawData;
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
    NSUInteger prevTypeQueries = board.typeQueries;
    [q capture:(id)board secure:YES];
    assert(!board.reads && board.typeQueries == prevTypeQueries);
    // Re-polling same changeCount after leaving secure input must NOT retroactively capture the secret!
    [q capture:(id)board secure:NO];
    assert(!board.reads && !q.history.count);
    for (NSString *secretType in @[@"org.nspasteboard.ConcealedType",
                                   @"org.nspasteboard.TransientType",
                                   @"org.nspasteboard.AutoGeneratedType",
                                   @"com.bitwarden.secret",
                                   @"com.apple.pasteboard.promised-file-url"]) {
        board.types=@[NSPasteboardTypeString, secretType];
        ++board.changeCount;
        [q capture:(id)board secure:NO];
        assert(!board.reads);
    }
    board.types=@[NSPasteboardTypeString];
    for (int i=0;i<20;i++) {
        board.value=[@(i) stringValue];
        ++board.changeCount;
        [q capture:(id)board secure:NO];
    }
    ++board.changeCount;
    [q capture:(id)board secure:NO];
    assert(q.history.count==12 && [q.history.firstObject isEqual:@"19"] && [q.history.lastObject isEqual:@"8"]);
    DataBoard *huge=[DataBoard new];
    huge.changeCount=900;
    huge.types=@[NSPasteboardTypeString];
    huge.rawData=[NSMutableData dataWithLength:20000];
    huge.value=@"should never decode stringForType";
    [q capture:(id)huge secure:NO];
    assert(huge.dataReads==1 && huge.reads==0 && [q.history.firstObject isEqual:@"19"]);
    huge.rawData=[@"短文本" dataUsingEncoding:NSUTF8StringEncoding];
    ++huge.changeCount;
    [q capture:(id)huge secure:NO];
    assert(huge.dataReads==2 && huge.reads==0 && [q.history.firstObject isEqual:@"短文本"]);
    FakeBoardItem *promisedItem = [FakeBoardItem new];
    promisedItem.types = @[NSPasteboardTypeString, @"dyn.promised-remote-clipboard"];
    huge.pasteboardItems = @[promisedItem];
    ++huge.changeCount;
    [q capture:(id)huge secure:NO];
    assert(huge.dataReads==2 && huge.reads==0);
    q.historyEnabled=NO;
    assert(!q.history.count);
}
int main(int argc, const char **argv) {
    @autoreleasepool {
        assert(argc==2);
        checkModes();
        checkApplicationRules();
        checkPaging(@(argv[1]));
        Engine *e=[[Engine alloc] initWithPath:@(argv[1])];
        assert(e);
        checkMixedWords(e);
        NSDictionary *examples=@{@"nihso":@"你好", @"nihoa":@"你好", @"nihhao":@"你好",
           @"zhonguo":@"中国", @"zhongugo":@"中国", @"wojintianxiangqubeijing":@"我今天想去北京",
           @"beijing":@"北京", @"shanghai":@"上海", @"claude":@"Claude",@"github":@"GitHub",@"python":@"Python",@"hello":@"hello",
           @"wozaiyongclaude":@"我在用Claude",@"woyongcodex":@"我用Codex",
           @"chakanip":@"查看IP", @"diaoyongapi":@"调用API", @"chakanlog":@"查看log",
           @"peizhivpn":@"配置VPN", @"tijiaopr":@"提交PR", @"chakanpng":@"查看PNG",
           @"shoujisimka":@"手机SIM卡", @"yongwomen":@"用我们", @"cdbao":@"充电宝",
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
        assert(![[[e lookup:@"chakanip"] valueForKey:@"text"] containsObject:@"查看IP"]);
        e.disableEnglish=NO;
        // A lower-case acronym colliding with a likely typo stays selectable.
        // Explicit case and a technical verb still indicate English intent.
        NSString *shortIndex = [@(argv[1]).stringByDeletingLastPathComponent
                                stringByAppendingPathComponent:@"short.qps"];
        if ([NSFileManager.defaultManager fileExistsAtPath:shortIndex]) {
            NSArray<Candidate *> *rows = [e lookup:@"woui"];
            assert([rows.firstObject.text isEqual:@"我会"] && rows.firstObject.corrected);
            assert([[rows valueForKey:@"text"] indexOfObject:@"我UI"] == 1);
            assert([[e lookup:@"woUI"].firstObject.text isEqual:@"我UI"]);
            assert([[e lookup:@"peizhiui"].firstObject.text isEqual:@"配置UI"]);
            assert([[e lookup:@"chakanid"].firstObject.text isEqual:@"查看ID"]);
        }
        Session *s=[[Session alloc] initWithEngine:e];
        NSURL *file=[NSFileManager.defaultManager.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString];
        assert([@"# comment\nhf 你好，稍后联系\nhf 收到，谢谢\ndt 日{{日期}}\nfh 原短语" writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        QuickText *q=[[QuickText alloc] initWithFile:file];
        s.quickText=q;
        checkOfflineTools(e,file);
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
        s.englishPunctuation = YES;
        type(s,@";;");
        assert([s.commit isEqual:@";"]);
        type(s,@";rq1");
        assert(s.commit.length == 10);
        type(s,@"xi'an!");
        assert([s.commit isEqual:@"西安!"]);
        for (NSString *mark in @[@".", @":", @"!", @"?", @",", @"/", @"@"]) {
            assert(![s key:0 characters:mark flags:0] && !s.raw.length);
        }
        s.englishPunctuation = NO;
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

        // Misreading pronunciation hints: show inline tone annotation only on misread spelling, commit pure Hanzi.
        [s clear];
        type(s,@"moban");
        assert([s.items.firstObject.text isEqual:@"模板"]);
        assert([[s displayTextForCandidate:s.items.firstObject] isEqual:@"模mú板"]);
        type(s,@" ");
        assert([s.commit isEqual:@"模板"]);
        type(s,@"mo'ban");
        assert([s.items.firstObject.text isEqual:@"模板"]);
        assert([[s displayTextForCandidate:s.items.firstObject] isEqual:@"模mú板"]);
        type(s,@" ");
        assert([s.commit isEqual:@"模板"]);
        type(s,@"muban");
        assert([s.items.firstObject.text isEqual:@"模板"]);
        assert([[s displayTextForCandidate:s.items.firstObject] isEqual:@"模板"]);
        type(s,@" ");
        assert([s.commit isEqual:@"模板"]);
        type(s,@"daimamoban");
        assert([s.items.firstObject.text isEqual:@"代码模板"]);
        assert([[s displayTextForCandidate:s.items.firstObject] isEqual:@"代码模mú板"]);
        type(s,@" ");
        assert([s.commit isEqual:@"代码模板"]);

        [NSFileManager.defaultManager removeItemAtURL:file error:nil];
        puts("English, mixed input, typos, shortcuts, clipboard, names, eight-column navigation, Shift and app modes OK");
    }
}
