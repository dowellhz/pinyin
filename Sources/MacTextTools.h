#pragma once

// Small, offline lookup tables. Keep tool commands separate from the user's
// short codes and from the normal phonetic decoder.
static NSArray<NSString *> *toolSymbols(NSString *query) {
    static NSArray *groups;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        groups = @[
            @[@"jiantou fangxiang you zuo shang xia jt arrow",@"→←↑↓↔↕↗↘↖↙⇒⇔"],
            @[@"shuxue dengyu cheng chu jia jian math sx",@"±×÷≈≠≤≥∞∑√π∫∴∵≡"],
            @[@"danwei wendu mi pingfang she shi dw unit",@"℃℉°㎡㎥㎜㎝㎞㎏㎎‰μΩ"],
            @[@"huobi qian money rmb",@"¥￥$€£₩¢₽"],
            @[@"dui gou cuo cha xuanze check",@"✓✔☑✗✘☐☒"],
            @[@"biaodian shenglue yin hao bd",@"…—·「」『』《》【】〔〕〖〗～"],
            @[@"xing yuan fang tu xing xx",@"★☆●○◎■□◆◇▲△▼▽♥♡"],
            @[@"shuzi xuhao num sz",@"①②③④⑤⑥⑦⑧⑨⑩⑪⑫⑬⑭⑮⑯⑰⑱⑲⑳"],
            @[@"jianpan anjian mac key",@"⌘⌥⇧⌃⎋⏎⌫⌦⇥␣"],
            @[@"xila greek",@"αβγδεζηθικλμνξοπρστυφχψωΔΣΩ"],
            @[@"biaoqing kaixin xiao emoji bq",@"😀😊😂🤣🙂😉😍🥳😅😭👍👏🙏🎉🔥💡"]
        ];
    });
    NSMutableOrderedSet *values = [NSMutableOrderedSet orderedSet];
    for (NSArray *row in groups) {
        if (query.length && ![row[0] containsString:query]) continue;
        [row[1] enumerateSubstringsInRange:NSMakeRange(0,[row[1] length])
            options:NSStringEnumerationByComposedCharacterSequences
            usingBlock:^(NSString *s, NSRange r, NSRange outer, BOOL *stop) {
                (void)r; (void)outer; (void)stop;
                [values addObject:s];
            }];
    }
    return values.array;
}

static NSArray<NSString *> *toolCharacters(Engine *engine, NSString *query) {
    if (!query.length) return @[];
    static NSArray *components;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        components = [@"gongchang张 riyue明 nvzi好 muzi李 kouma吗 nvma妈 renmu休 renyan信 "
            "renren从 renrenren众 mumu林 mumumu森 riri昌 ririri晶 koukou吕 koukoukou品 "
            "kouniao鸣 huohuo炎 huohuohuo焱 shuishui沝 shuishuishui淼 tutu圭 tututu垚 "
            "jinjinjin鑫 niuniuniu犇 mamama骉 chongchongchong蟲 yuyuyu鱻 shanshan出 "
            "ritian昊 menri间 menkou问 menma闯 menxin闷 mener闻 kouyu国 koumu困 koucai团 "
            "tianxin思 qiuxin愁 zixiao孙 yanqing请 shuiqing清 riqing晴 muqing睛 xinqing情 "
            "miqing精 chongqing蜻 shuike河 shuigong江 shuimu沐 shuihu湖 shuimei海 shuiyang洋 "
            "shuiyou油 shuichi池 shuifa法 shuiyu渔 shuizhu注 shuilin淋 huoshan灿 hehuo秋 "
            "hekou和 mukou杏 muji机 mufeng枫 mugong松 mugan杆 muma杩 muyang杨 muyang样 mukun棍 "
            "risheng星 yuesheng胜 yueyue朋 guyue胡 heitu墨 caotian苗 caohua花 caoqing菁 caozao草 "
            "zhuhe答 zhujian简 zhumao笔 yongli勇 yongxin恿 erhuo耿 xiangxin想 mumu相 "
            "wangma玛 wangbai珀 wangli理 wangling玲 wangwang玨 yansi诗 yanji计 yanzhe诸 yanding订 "
            "yanwu误 shouba把 shouding打 shouyang扬 jinzhong钟 jinshi针 jingen银 jinyu钰 "
            "kouba吧 kougu咕 kouhe呵 koujia咖 koufei啡 renshan仙 renhe何 rener仁 renben体 "
            "renyun会 renwang全 renzhu住 rengui佳 renmen们 rener你 nvsheng姓 baogainv安 "
            "baogaiyu宇 baogaizi字 baogaiding宁 buzheng歪 buyong甭 shangxia卡 xiaotu尘 shaoli劣 "
            "dali夯 xiaoda尖 tuye地 tucheng城 shangxin忐 xiaxin忑 liri音 gongli功 likou加 daokou召 "
            "renfen份 badao分 basi公 shikou古 koushi叶 shikou吉"
            componentsSeparatedByString:@" "];
    });
    NSMutableOrderedSet *matches = [NSMutableOrderedSet orderedSet];
    for (NSString *entry in components) {
        if (entry.length <= query.length || ![entry hasPrefix:query]) continue;
        NSString *word = [entry substringFromIndex:entry.length-1];
        if (entry.length == query.length+1) [matches insertObject:word atIndex:0];
        else [matches addObject:word];
    }
    NSArray *strokes = [engine charactersForStrokes:query];
    if (strokes.count) return strokes;
    return matches.array;
}

// Parse a bounded decimal expression without evaluating user-supplied code.
// Multiplication and division bind more tightly than addition and subtraction.
static NSDecimalNumber *toolCalculation(NSString *text) {
    if (!text.length || text.length > 48) return nil;
    NSDecimalNumber *sum = NSDecimalNumber.zero, *term = NSDecimalNumber.zero;
    NSDecimalNumberHandler *math = [NSDecimalNumberHandler decimalNumberHandlerWithRoundingMode:NSRoundPlain
        scale:12 raiseOnExactness:NO raiseOnOverflow:NO raiseOnUnderflow:NO raiseOnDivideByZero:NO];
    unichar op = '+';
    NSUInteger pos = 0;
    if ([text hasPrefix:@"-"]) { op = '-'; ++pos; }
    while (pos < text.length) {
        NSUInteger start = pos, dot = NSNotFound;
        for (; pos < text.length; ++pos) {
            unichar c = [text characterAtIndex:pos];
            if (c == '.' && dot == NSNotFound) dot = pos;
            else if (c < '0' || c > '9') break;
        }
        if (pos == start || pos-start > 18 || (dot != NSNotFound && (pos-dot > 13 || pos == dot+1))) return nil;
        NSDecimalNumber *value = [NSDecimalNumber decimalNumberWithString:[text substringWithRange:NSMakeRange(start,pos-start)]
                                                                   locale:@{NSLocaleDecimalSeparator:@"."}];
        if (op == '*') term = [term decimalNumberByMultiplyingBy:value withBehavior:math];
        else if (op == '/') {
            if ([value isEqual:NSDecimalNumber.zero]) return nil;
            term = [term decimalNumberByDividingBy:value withBehavior:math];
        } else {
            sum = [sum decimalNumberByAdding:term withBehavior:math];
            term = op == '-' ? [NSDecimalNumber.zero decimalNumberBySubtracting:value withBehavior:math] : value;
        }
        if ([term isEqual:NSDecimalNumber.notANumber] || [sum isEqual:NSDecimalNumber.notANumber] ||
            fabs(term.doubleValue) > 1e18 || fabs(sum.doubleValue) > 1e18) return nil;
        if (pos == text.length) return [sum decimalNumberByAdding:term withBehavior:math];
        op = [text characterAtIndex:pos++];
        if (op != '+' && op != '-' && op != '*' && op != '/') return nil;
    }
    return nil;
}

static NSString *capitalAmount(NSDecimalNumber *value) {
    if (value.doubleValue < 0 || value.doubleValue >= 1e12) return nil;
    NSDecimalNumber *scaled = [value decimalNumberByMultiplyingByPowerOf10:2];
    long long cents = scaled.longLongValue;
    if (![scaled isEqual:@(cents)]) return nil;
    NSString *digits = @"零壹贰叁肆伍陆柒捌玖";
    NSString *yuan = @(cents/100).stringValue;
    NSMutableString *out = [NSMutableString string];
    BOOL zero = NO, group = NO;
    for (NSUInteger i = 0; i < yuan.length; ++i) {
        int n = [yuan characterAtIndex:i]-'0';
        NSUInteger place = yuan.length-i-1;
        if (n) {
            if (zero) [out appendString:@"零"];
            [out appendFormat:@"%C%@",[digits characterAtIndex:n],@[@"",@"拾",@"佰",@"仟"][place%4]];
            group = YES;
        }
        zero = !n && out.length;
        if (place%4 == 0) {
            if (group) [out appendString:@[@"",@"万",@"亿"][place/4]];
            group = NO;
        }
    }
    [out appendString:out.length ? @"元" : @"零元"];
    if (!(cents%100)) [out appendString:@"整"];
    if (cents/10%10) [out appendFormat:@"%C角",[digits characterAtIndex:cents/10%10]];
    else if (cents%10 && cents>=100) [out appendString:@"零"];
    if (cents%10) [out appendFormat:@"%C分",[digits characterAtIndex:cents%10]];
    return out;
}

static NSArray<NSString *> *toolResults(Engine *engine, NSString *code, NSString **hint) {
    if ([code hasPrefix:@"fh"]) {
        *hint = @"输入符号拼音，如 jiantou、shuxue、dui";
        return toolSymbols([code substringFromIndex:2]);
    }
    if ([code hasPrefix:@"u"]) {
        *hint = @"部件拼音或笔画 h s p n z（横竖撇捺折）";
        return toolCharacters(engine,[code substringFromIndex:1]);
    }
    if (![code hasPrefix:@"v"]) return nil;
    NSString *expr = [code substringFromIndex:1];
    *hint = expr.length ? @"请检查算式，不能除以零" : @"输入金额或算式，空格选结果，等号选大写";
    NSDecimalNumber *answer = toolCalculation(expr);
    if (!answer) return @[];
    NSString *capital = capitalAmount(answer);
    return capital ? @[answer.stringValue,capital] : @[answer.stringValue];
}
