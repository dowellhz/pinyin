#import "Session.h"
#import <Carbon/Carbon.h>

static void type(Session *s, NSString *text) {
    for (NSUInteger i = 0; i < text.length; ++i) {
        BOOL handled = [s key:0 characters:[text substringWithRange:NSMakeRange(i,1)] flags:0];
        assert(handled);
    }
}

static Candidate *choice(NSString *text, NSUInteger used) {
    Candidate *c = [Candidate new];
    c.text = text;
    c.consumed = used;
    return c;
}

static void checkSentencePage(Engine *engine) {
    Candidate *best = choice(@"今天去北京", 15);
    Candidate *other = choice(@"今天去背景", 15);
    Candidate *word = choice(@"今天", 7);
    Candidate *letter = choice(@"今", 3);
    NSArray *ranked = @[best, other, choice(@"金田", 7), word, choice(@"金", 3),
                        choice(@"尽", 3), choice(@"进", 3), choice(@"近", 3), letter, choice(@"仅", 3)];
    NSArray<Candidate *> *page = QPCandidatesForDisplay(ranked, 15);
    assert(page.firstObject == best && page[1] == word && page[2] == letter);
    assert(page[PageSize] == other && ranked[1] == other);
    assert(page.count == ranked.count && [[NSSet setWithArray:page] isEqual:[NSSet setWithArray:ranked]]);
    assert([QPCandidatesForDisplay(page, 15) isEqual:page]);
    assert(QPCandidatesForDisplay(ranked, 16) == ranked);
    for (NSString *text in @[@"今天北京", @"今天用Mac"]) {
        best.text = text;
        assert(QPCandidatesForDisplay(ranked, 15) == ranked);
    }
    best.text = @"今天去北京";
    best.customWord = YES;
    assert(QPCandidatesForDisplay(ranked, 15) == ranked);
    best.customWord = NO;
    NSArray *few = @[best, other, word];
    assert(([QPCandidatesForDisplay(few, 15) isEqual:@[best, word, other]]));

    Session *s = [[Session alloc] initWithEngine:engine];
    NSString *keys = @"bingdufashenglebianyi";
    NSArray<Candidate *> *raw = [engine lookup:keys];
    type(s, keys);
    assert([s.items.firstObject.text isEqual:raw.firstObject.text]);
    assert(s.items.count == raw.count && s.items.count > PageSize);
    for (NSUInteger i = 1; i < PageSize; ++i)
        assert(s.items[i].consumed > 0 && s.items[i].consumed < keys.length);
    assert([s.items[1].text isEqual:@"病毒"]);
    type(s, @"2");
    assert([s.commit isEqual:@"病毒"] && [s.raw isEqual:@"fashenglebianyi"]);
    assert([s.preedit isEqual:s.raw]);
    [s clear];
    type(s, keys);
    type(s, @" ");
    assert([s.commit isEqual:raw.firstObject.text] && !s.raw.length);
    type(s, keys);
    Candidate *next = s.items[PageSize];
    assert(next.consumed == keys.length && [next.text isEqual:raw[1].text]);
    type(s, @"=1");
    assert([s.commit isEqual:next.text] && !s.raw.length);
    type(s, @"jin'tian'wan'shang'chi'shen'me");
    NSUInteger i = [[s.items valueForKey:@"text"] indexOfObject:@"今天"];
    assert(i < PageSize && [s choose:i]);
    assert([s.commit isEqual:@"今天"] && [s.raw isEqual:@"wan'shang'chi'shen'me"]);
}

static void checkCorrections(Engine *engine) {
    NSDictionary *pairs = @{
        @"si":@"是", @"sijie":@"世界", @"si'jie":@"世界", @"zongguo":@"中国",
        @"chengsi":@"城市", @"shengme":@"什么", @"shenhuo":@"生活",
        @"zengme":@"怎么", @"xuesen":@"学生", @"zhognguo":@"中国",
        @"pingyin":@"拼音", @"sengme":@"什么"
    };
    for (NSString *key in pairs) {
        NSArray<Candidate *> *items = [engine lookup:key];
        NSUInteger i = [[items valueForKey:@"text"] indexOfObject:pairs[key]];
        if (i >= PageSize) NSLog(@"Missing %@ for %@ in %@", pairs[key], key, [items valueForKey:@"text"]);
        assert(i < PageSize && items[i].consumed == key.length);
        engine.disableCorrections = YES;
        NSArray<Candidate *> *literal = [engine lookup:key];
        if (literal.firstObject.consumed == key.length)
            assert([[items valueForKey:@"text"] containsObject:literal.firstObject.text]);
        engine.disableCorrections = NO;
    }
    assert([[engine lookup:@"sijie"].firstObject.text isEqual:@"世界"]);
    assert([[engine lookup:@"chensi"].firstObject.text isEqual:@"沉思"]);
    assert([[engine lookup:@"si"].firstObject.text isEqual:@"死"]);
    assert(![[[engine lookup:@"s'ijie"] valueForKey:@"text"] containsObject:@"世界"]);
    assert(![[[engine lookup:@"shenme"] valueForKey:@"text"] containsObject:@"生么"]);
    engine.disableCorrections = YES;
    assert(![[[engine lookup:@"sijie"] valueForKey:@"text"] containsObject:@"世界"]);
    engine.disableCorrections = NO;
}

static void checkExpandedCandidates(Engine *engine) {
    NSDictionary *cases=@{@"wohuidaojiale":@"我回到家了", @"nihaao":@"你好", @"jiaali":@"家里", @"diannaao":@"电脑",
        @"zhaopiang":@"照片", @"wanshan":@"完善", @"zifu":@"字符",
        @"ceshj":@"测试环境", @"shujk":@"数据库", @"sjku":@"数据库",
        @"chengddz":@"成都东站", @"nanjinglukoujichang":@"南京禄口机场"};
    for (NSString *key in cases) {
        Candidate *c=[engine lookup:key].firstObject;
        if (![c.text isEqual:cases[key]]) NSLog(@"%@ -> %@ expected %@",key,c.text,cases[key]);
        assert([c.text isEqual:cases[key]] && c.consumed==key.length);
    }
    NSDictionary *names=@{@"zhangzihao":@"张子豪", @"ouyangsiyuan":@"欧阳思远",
        @"luyifan":@"陆一帆", @"zhouzihan":@"周子涵", @"chenwenjing":@"陈文静"};
    for (NSString *key in names) {
        NSArray<Candidate *> *rows=[engine lookup:key];
        NSArray *texts=[rows valueForKey:@"text"];
        NSUInteger i=[texts indexOfObject:names[key]];
        if (i>=PageSize) NSLog(@"%@ missing %@ in %@",key,names[key],texts);
        assert(i<PageSize && rows[i].consumed==key.length);
        assert([NSSet setWithArray:texts].count==texts.count);
    }
    engine.disableCorrections=YES;
    assert(![[engine lookup:@"nihaao"].firstObject.text isEqual:@"你好"]);
    engine.disableCorrections=NO;
}

static void checkEverydayWords(Engine *engine) {
    NSDictionary *literals=@{@"dachang":@"大厂", @"hulianwangdachang":@"互联网大厂",
        @"duchang":@"赌场", @"dachangganjun":@"大肠杆菌", @"zuidachangdu":@"最大长度",
        @"dou":@"都", @"du":@"度", @"dushi":@"都市", @"dushu":@"读书",
        @"zhanlue":@"战略", @"zhanlve":@"战略", @"nuexin":@"虐心", @"nvexin":@"虐心"};
    for (NSString *key in literals) {
        Candidate *c=[engine lookup:key].firstObject;
        assert(c.consumed==key.length && [c.text isEqual:literals[key]] && !c.corrected);
    }
    assert([[[engine lookup:@"du"] valueForKey:@"text"] indexOfObject:@"都"]<PageSize);
    assert([[[engine lookup:@"duchang"] valueForKey:@"text"] indexOfObject:@"独唱"]<PageSize);
    assert([[engine continuationForInput:@"dachang" context:@"互联网"] isEqual:@"大厂"]);
    assert([[engine continuationForInput:@"dachang" context:@"猪"] isEqual:@"大肠"]);
    assert(![engine continuationForInput:@"dachang" context:@"无关"]);
    assert(![engine continuationForInput:@"da'chang" context:@"互联网"]);
    assert(![engine continuationForInput:@"dc" context:@"互联网"]);
}

static void checkShortWords(Engine *engine) {
    // A repair found by more than one search is moved, not duplicated.
    // The extra key belongs to the repaired word, including at the end.
    NSDictionary *repairs = @{@"fnazao":@"烦躁", @"wanbii":@"完毕",
                              @"duoxiangg":@"多想", @"laiidao":@"来到"};
    for (NSString *key in repairs) {
        NSArray<Candidate *> *choices = [engine lookup:key];
        Candidate *top = choices.firstObject;
        assert([top.text isEqual:repairs[key]] && top.corrected && top.consumed == key.length);
        assert([NSSet setWithArray:[choices valueForKey:@"text"]].count == choices.count);
    }
    engine.disableCorrections = YES;
    for (NSString *key in repairs) {
        NSArray<Candidate *> *choices = [engine lookup:key];
        for (Candidate *item in choices) assert(!item.corrected);
        assert(![choices.firstObject.text isEqual:repairs[key]] ||
               choices.firstObject.consumed < key.length);
    }
    engine.disableCorrections = NO;
    // Complete pinyin for one word can also be another word with a missing key.
    NSArray<Candidate *> *ambiguous = [engine lookup:@"judian"];
    assert([ambiguous.firstObject.text isEqual:@"据点"] && !ambiguous.firstObject.corrected);
    NSUInteger hotel = [[ambiguous valueForKey:@"text"] indexOfObject:@"酒店"];
    assert(hotel < PageSize && ambiguous[hotel].corrected && ambiguous[hotel].consumed == 6);

    // Well-attested whole words can displace an unsupported two-character
    // split. This should not depend on the model or the corrections toggle.
    NSDictionary *literal = @{
        @"zhenbie":@"甄别", @"danmu":@"弹幕", @"mutong":@"木桶",
        // Keep established direct terms ahead of supplemental readings.
        @"huitui":@"回退", @"erhai":@"洱海", @"shaobing":@"少冰"
    };
    for (int disabled=0; disabled<=1; ++disabled) {
        engine.disableCorrections=disabled;
        for (NSString *key in literal) {
            Candidate *first = [engine lookup:key].firstObject;
            assert([first.text isEqual:literal[key]] && first.consumed == key.length);
            assert(!first.corrected && !first.sentencePrefixLength);
        }
    }
    engine.disableCorrections=NO;
    // A literal may have replaced the original path object. An independent
    // keyboard correction must still be reachable on the first page.
    NSArray<Candidate *> *options = [engine lookup:@"hendu"];
    for (NSString *word in @[@"很多", @"狠毒"]) {
        NSUInteger i = [[options valueForKey:@"text"] indexOfObject:word];
        assert(i<PageSize && options[i].consumed==5);
        assert(options[i].corrected == [word isEqual:@"很多"]);
    }

    // Exercise every subset of fully spelled syllables, including internal
    // ones, and the ambiguous ren + g / reng boundary.
    NSDictionary<NSString *,NSArray<NSString *> *> *cases = @{
        @"数据库": @[@"shu", @"ju", @"ku"],
        @"人工智能": @[@"ren", @"gong", @"zhi", @"neng"],
        @"信息安全": @[@"xin", @"xi", @"an", @"quan"]
    };
    for (NSString *word in cases) {
        NSArray<NSString *> *parts = cases[word];
        for (NSUInteger mask = 0; mask < (1u << parts.count); ++mask) {
            NSMutableString *key = [NSMutableString string];
            for (NSUInteger i = 0; i < parts.count; ++i)
                [key appendString:(mask & (1u << i)) ? parts[i] : [parts[i] substringToIndex:1]];
            NSArray<Candidate *> *items = [engine lookup:key];
            NSArray *texts = [items valueForKey:@"text"];
            NSUInteger rank = [texts indexOfObject:word];
            if (rank >= PageSize) NSLog(@"%@ missing %@ in %@", key, word, texts);
            assert(rank < PageSize && items[rank].consumed == key.length);
            assert(!items[rank].corrected && [NSSet setWithArray:texts].count == texts.count);
        }
    }
    engine.disableCorrections = YES;
    engine.disableEnglish = YES;
    for (NSString *key in @[@"jin", @"jing", @"yin", @"shou", @"xing"]) {
        NSArray<Candidate *> *page = [engine lookup:key];
        assert(page.count >= PageSize);
        for (NSUInteger i = 0; i < PageSize; ++i)
            assert(page[i].consumed == key.length && page[i].text.length == 1);
    }
    engine.disableEnglish = NO;
    assert([[engine lookup:@"sjuk"].firstObject.text isEqual:@"数据库"]);
    assert(![[[engine lookup:@"s'ju'k"] valueForKey:@"text"] containsObject:@"数据库"]);
    assert(![[[engine lookup:@"sjuq"] valueForKey:@"text"] containsObject:@"数据库"]);
    assert(![[engine lookup:@"rengzhineng"].firstObject.text isEqual:@"人工智能"]);
    engine.disableCorrections = NO;
}

static void checkCharacters(Session *s) {
    assert(![s key:kVK_Tab characters:@"\t" flags:0]);
    type(s, @"wangxiaoming");
    assert([s key:kVK_Tab characters:@"\t" flags:0]);
    assert([s.syllableLabel isEqual:@"wang  1/3"]);
    type(s, @" ");
    assert([s.preedit isEqual:@"王xiaoming"] && !s.commit);
    assert([s.syllableLabel isEqual:@"xiao  2/3"]);
    type(s, @"1");
    assert([s.preedit isEqual:@"王小ming"] && !s.commit);
    assert([s key:kVK_Delete characters:@"" flags:0]);
    assert([s.preedit isEqual:@"王xiaoming"]);
    NSUInteger xiaoSlot = [[s.items valueForKey:@"text"] indexOfObject:@"晓"];
    assert(xiaoSlot != NSNotFound && xiaoSlot < PageSize);
    type(s, [NSString stringWithFormat:@"%lu1", (unsigned long)(xiaoSlot + 1)]);
    assert([s.commit isEqual:@"王晓明"] && !s.raw.length && !s.syllableLabel);
    type(s, @"xi'an");
    assert([s key:kVK_Tab characters:@"\t" flags:0]);
    assert([s.syllableLabel isEqual:@"xi  1/2"]);
    type(s, @"1");
    assert([s.preedit hasSuffix:@"an"] && s.preedit.length == 3);
    assert([s key:kVK_Tab characters:@"\t" flags:0]);
    assert([s.preedit isEqual:@"xi'an"] && !s.syllableLabel && !s.commit);
    [s clear];
    type(s, @"sijie");
    assert([s key:kVK_Tab characters:@"\t" flags:0]);
    assert(![[s.items valueForKey:@"text"] containsObject:@"是"]);
    for (Candidate *c in s.items) assert(c.text.length == 1);
    type(s, @"1");
    assert([s key:kVK_Escape characters:@"" flags:0]);
    assert(!s.raw.length && !s.preedit.length && !s.commit);
    type(s, @"sijie ");
    assert([s.commit isEqual:@"世界"] && !s.raw.length);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        Engine *engine = [[Engine alloc] initWithPath:@(argv[1])];
        assert(engine);
        uint64_t protectedWords=0;
        NSArray *parts=[engine syllables:@"shurufa" longWords:&protectedWords];
        assert([parts isEqual:(@[@"shu",@"ru",@"fa"])] && protectedWords==7);
        assert([[engine syllables:@"nihao" longWords:&protectedWords] count]==2 && !protectedWords);
        protectedWords=UINT64_MAX;
        assert(![engine syllables:@"!" longWords:&protectedWords].count && !protectedWords);
        NSDictionary *samples = @{
            @"nhsj":@"你好世界", @"nihaosj":@"你好世界", @"nihaoshij":@"你好世界",
            @"woxiangqubj":@"我想去北京", @"ni":@"你", @"nihao":@"你好", @"nihaoshijie":@"你好世界", @"woshi":@"我是",
            @"woshizhongguoren":@"我是中国人", @"nh":@"你好", @"nhao":@"你好", @"shuruf":@"输入法",
            @"zg":@"中国", @"xi'an":@"西安", @"xian":@"先", @"nver":@"女儿",
            @"chongqing":@"重庆", @"yinhang":@"银行", @"lvse":@"绿色", @"pinyinshurufa":@"拼音输入法",
            @"fuchuang":@"浮窗", @"houxuanchuang":@"候选窗", @"buquanci":@"补全词",
            @"jcyx":@"检查一下", @"qbwjcyx":@"请帮我检查一下", @"sjku":@"数据库",
            @"woxiangmaiyifuyouhua":@"我想买一幅油画", @"bangwochachayue":@"帮我查查余额",
            @"chonggou":@"重构", @"chong'gou":@"重构", @"chonggoudaima":@"重构代码",
            @"daimachonggou":@"代码重构", @"qingbangwochonggoudaima":@"请帮我重构代码",
            @"cg":@"成功", @"chongzhi":@"充值", @"danyuanceshi":@"单元测试",
            @"yilaizhuru":@"依赖注入", @"tishici":@"提示词", @"zhinengti":@"智能体",
            @"dengdaishijian":@"等待时间", @"yonghukongjian":@"用户空间",
            @"jindiao":@"尽调", @"touhouguanli":@"投后管理", @"xianjinliu":@"现金流",
            @"huiyijiyao":@"会议纪要", @"qingchashou":@"请查收", @"shoudaoxiexie":@"收到谢谢",
            @"moxingweitiao":@"模型微调", @"bianchengyuyan":@"编程语言", @"yijuliangde":@"一举两得",
            @"jintiantianqihenhao":@"今天天气很好", @"woxiangqubeijing":@"我想去北京"
        };
        for (NSString *input in samples) {
            Candidate *first = [engine lookup:input].firstObject;
            if (![first.text isEqual:samples[input]] || first.consumed != input.length) {
                NSLog(@"%@ → %@, expected %@", input, first.text, samples[input]);
                return 1;
            }
        }
        assert([[[engine lookup:@"cg"] valueForKey:@"text"] indexOfObject:@"重构"]<PageSize);
        assert([[[engine lookup:@"chongzhi"] valueForKey:@"text"] indexOfObject:@"重置"]<PageSize);
        assert(![engine lookup:@""].count);
        assert(![engine lookup:@"'"].count);
        assert(![engine lookup:@"你"].count);
        assert(![engine lookup:@"ni1"].count);
        assert(![engine lookup:[@"" stringByPaddingToLength:64 withString:@"a" startingAtIndex:0]].count);
        assert([engine lookup:[@"" stringByPaddingToLength:63 withString:@"a" startingAtIndex:0]].count);
        Session *s = [[Session alloc] initWithEngine:engine];
        checkCorrections(engine);
        checkExpandedCandidates(engine);
        checkSentencePage(engine);
        checkEverydayWords(engine);
        NSString *resource = [@(argv[1]).stringByDeletingLastPathComponent
                                stringByAppendingPathComponent:@"short.qps"];
        if ([NSFileManager.defaultManager fileExistsAtPath:resource]) checkShortWords(engine);
        checkCharacters(s);
        assert(![s key:0 characters:@" " flags:0]);
        assert(![s key:0 characters:@"1" flags:0]);
        type(s, @"nihao");
        assert(![s key:0 characters:@"a" flags:NSEventModifierFlagCommand]);
        assert(![s key:0 characters:@"a" flags:NSEventModifierFlagControl]);
        assert(![s key:0 characters:@"a" flags:NSEventModifierFlagOption]);
        assert([s.raw isEqual:@"nihao"]);
        type(s, @" ");
        assert([s.commit isEqual:@"你好"] && !s.raw.length);
        type(s, @"shi=");
        assert(s.pageStart == PageSize);
        type(s, @"-");
        assert(!s.pageStart);
        [s key:kVK_RightArrow characters:@"" flags:0];
        NSString *expected = s.items[1].text;
        type(s, @" ");
        assert([s.commit isEqual:expected]);
        type(s, @"shi2");
        assert([s.commit isEqual:expected]);
        type(s, @"ni'hao");
        for (NSUInteger i = 0; i < s.items.count; ++i) {
            if ([s.items[i].text isEqual:@"你"]) {
                assert([s choose:i]);
                break;
            }
        }
        assert([s.commit isEqual:@"你"] && [s.raw isEqual:@"hao"]);
        type(s, @",");
        assert([s.commit isEqual:@"好，"] && !s.raw.length);
        type(s, @"hello");
        [s key:kVK_Delete characters:@"" flags:0];
        assert([s.raw isEqual:@"hell"]);
        [s key:kVK_Return characters:@"" flags:0];
        assert([s.commit isEqual:@"hell"] && !s.raw.length);
        type(s, @"ni");
        [s key:kVK_Escape characters:@"" flags:0];
        assert(!s.commit && !s.raw.length && !s.items.count);
        puts("Session and engine OK");
    }
}
