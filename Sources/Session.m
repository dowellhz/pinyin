#import "Session.h"
#import <Carbon/Carbon.h>

// A match changes only the ordering of single characters in ;xm mode.
// Never put generated full names in the normal pinyin dictionary.
static NSString *namePriorities(NSArray<NSString *> *parts, NSUInteger index) {
    static NSDictionary *surnames, *given;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        surnames=@{@"ouyang":@"欧阳", @"sima":@"司马", @"shangguan":@"上官",
                   @"zhuge":@"诸葛", @"huangfu":@"皇甫", @"murong":@"慕容",
                   @"situ":@"司徒", @"xiahou":@"夏侯",
                   @"dongfang":@"东方", @"linghu":@"令狐", @"nangong":@"南宫",
                   @"yuchi":@"尉迟", @"gongsun":@"公孙", @"zhangsun":@"长孙",
                   @"duanmu":@"端木", @"wenren":@"闻人"};
        given=@{@"xiaoming":@"晓明", @"zihao":@"子豪", @"zihan":@"子涵",
                @"ziyi":@"子怡", @"zixuan":@"梓轩", @"yuxuan":@"宇轩",
                @"yuchen":@"宇辰", @"yutong":@"雨桐", @"haoyu":@"浩宇",
                @"haoran":@"浩然", @"yiran":@"依然", @"yinuo":@"一诺",
                @"siyuan":@"思源", @"sihan":@"思涵", @"xinyi":@"欣怡",
                @"xinyue":@"欣悦", @"jiayi":@"佳怡", @"jiahao":@"嘉豪",
                @"junjie":@"俊杰", @"junhao":@"俊豪", @"ruoxi":@"若曦",
                @"mingyuan":@"明远", @"zhiyuan":@"志远", @"wenbo":@"文博",
                @"wenjing":@"文静", @"xiaoyu":@"小雨", @"yiming":@"一鸣",
                @"yihan":@"艺涵", @"yifan":@"一凡", @"mengyao":@"梦瑶",
                @"yuxin":@"雨欣", @"ziyang":@"子阳", @"jingyi":@"静怡"};
    });
    NSString *compound=nil, *pair=nil;
    if (parts.count>=2) {
        NSString *key=[parts[0] stringByAppendingString:parts[1]];
        compound=surnames[[key stringByReplacingOccurrencesOfString:@"'" withString:@""]];
    }
    NSUInteger family=compound ? 2 : 1;
    NSString *priority=index<family ?
        @"王李张刘陈杨黄赵吴周徐孙马朱胡郭何林高罗郑梁谢宋唐许韩冯邓曹彭曾肖田董潘袁蔡蒋余于杜叶程魏苏吕丁任沈姚卢姜崔钟谭陆汪范金石廖贾夏韦傅方白邹孟熊秦邱江尹薛闫段雷侯龙史陶黎贺顾毛郝龚邵万钱严武戴莫孔向汤常温康施文牛欧阳单解查仇区曲翟覃阮易赖洪包居骆兰齐邢俞安倪庄章鲁殷庞葛伍梅尤柴关苗凌裴季游柳焦左项祝聂童霍盛翁司费甘阎祁路房桂蒲辛缪景蓝连闵席成时吉简宁池应沙穆涂谷邝詹丘劳冷毕卓车利柯邰颜舒屈鲍饶靳隋申滕荣惠华谈乐虞茅诸杭仝符冉古闻印荆厉储边牧岑商容松谌裘栾" :
        @"一子文明晓宇辰泽涵雨嘉欣妍梓轩浩然婷彤萱睿熙琳珊馨思雅雪菲佳伟芳娜敏静丽强磊洋杰涛华军平鹏博俊龙凯晨阳宁安瑞林鑫辉健瑶清云峰琪楠铭媛怡豪桐昊凡依源奕艺悦瑜谦航昱翊言心昕璟恒芷滢朗诺宸诗颖若彬菡婉松荣倩璐茜妤彦逸潇锋萍蓉达亮东志斌丹红燕玲娟慧洁超勇波刚乐远萌小";
    if (index>=family && parts.count==family+2) {
        NSString *key=[parts[family] stringByAppendingString:parts[family+1]];
        pair=given[[key stringByReplacingOccurrencesOfString:@"'" withString:@""]];
    }
    NSString *preferred=index<family ? compound : pair;
    if (preferred) return [[preferred substringWithRange:NSMakeRange(index<family ? index : index-family,1)]
                            stringByAppendingString:priority];
    return priority;
}

@implementation Session {
    Engine *_engine;
    BOOL _afterDigit, _tip;
    NSString *_chosenKey, *_chosenWord;
    NSMutableArray<NSArray<NSString *> *> *_recent;
    NSUInteger _nextLocation, _generation;
    NSTimeInterval _lastChoice;
    BOOL _continued;
    // In character mode the original input stays intact until the final pick.
    NSArray<NSString *> *_parts;
    NSArray<NSArray<Candidate *> *> *_lists;
    NSMutableArray<NSNumber *> *_picks;
}
- (instancetype)initWithEngine:(Engine *)engine {
    if ((self = [super init])) {
        _engine = engine;
        [self clear];
    }
    return self;
}
- (void)breakPhrase {
    _chosenKey = nil;
    _chosenWord = nil;
    _recent = nil;
    _continued = NO;
    _nextLocation = NSNotFound;
}

- (void)confirmChoice:(Candidate *)item {
    if (!_learning || _learning.paused || item.text.length > 6 ||
        [item.text rangeOfCharacterFromSet:NSCharacterSet.lowercaseLetterCharacterSet].location!=NSNotFound ||
        [item.text rangeOfCharacterFromSet:NSCharacterSet.uppercaseLetterCharacterSet].location!=NSNotFound) {
        [self breakPhrase];
        return;
    }
    _chosenWord = item.text;
    _chosenKey = [_raw substringToIndex:item.consumed];
    if ([_chosenKey hasPrefix:@";xm"]) _chosenKey = [_chosenKey substringFromIndex:3];
    if ([_chosenKey hasSuffix:@"'"]) _chosenKey = [_chosenKey substringToIndex:_chosenKey.length-1];
}

// Only record committed candidates. Never infer phrases by reading a document.
- (void)confirmedAt:(NSUInteger)location {
    if (!_chosenWord || !_chosenKey.length || _learning.paused) { [self breakPhrase]; return; }
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    BOOL adjacent = location != NSNotFound && location == _nextLocation;
    if ((!adjacent && !_continued) || now-_lastChoice > 8 || _generation != _learning.generation)
        _recent = nil;
    NSString *key = _chosenKey, *word = _chosenWord;
    NSMutableDictionary *records = [NSMutableDictionary dictionaryWithObject:word forKey:key];
    for (NSArray<NSString *> *piece in _recent.reverseObjectEnumerator) {
        if (piece[1].length + word.length > 6) break;
        key = [piece[0] stringByAppendingString:key];
        word = [piece[1] stringByAppendingString:word];
        records[key] = word;
    }
    [_learning record:records];
    if (![_commit isEqual:_chosenWord]) { [self breakPhrase]; return; }
    if (!_recent) _recent = [NSMutableArray array];
    [_recent addObject:@[_chosenKey,_chosenWord]];
    if (_recent.count > 2) [_recent removeObjectAtIndex:0];
    _nextLocation = location == NSNotFound ? NSNotFound : location+_chosenWord.length;
    _lastChoice = now;
    _generation = _learning.generation;
    _continued = _raw.length > 0;
    _chosenKey = nil;
    _chosenWord = nil;
}

- (void)endCharacterMode {
    _parts = nil;
    _lists = nil;
    _picks = nil;
}

- (void)clear {
    [self endCharacterMode];
    [self breakPhrase];
    _afterDigit = NO;
    _tip = NO;
    _englishComposition = NO;
    _raw = @"";
    _items = @[];
    _commit = nil;
    _expanded = NO;
    _selection = 0;
}
- (NSInteger)pageStart { NSInteger size = _expanded ? GridSize : PageSize; return _selection / size * size; }

- (void)update:(NSString *)raw {
    [self endCharacterMode];
    _raw = raw;
    _expanded = NO;
    _selection = 0;
    _tip = NO;
    if ([raw hasPrefix:@";"]) {
        BOOL name = [raw hasPrefix:@";xm"];
        if (name && [self startCharacterMode]) return;
        NSString *code=[raw substringFromIndex:1];
        NSArray *values=name ? @[] : [_quickText valuesFor:code learning:_learning];
        if (!values.count) {
            _tip=YES;
            NSString *tip=name ? @"请输入姓名全拼" : @"继续输入缩写，回车保留原文";
            if ([code isEqual:@"jt"]) tip=_quickText.historyEnabled ? @"暂无剪贴板记录" : @"请在轻拼菜单开启剪贴板历史";
            values=@[tip];
        }
        NSMutableArray *items=[NSMutableArray array];
        for (NSString *value in values) {
            Candidate *item=[Candidate new];
            item.text=value;
            item.consumed=raw.length;
            [items addObject:item];
        }
        _items=items;
        return;
    }
    _items = [_engine lookup:raw];
    if (_learning) _items = [_learning rank:_items input:raw];
}

- (BOOL)startCharacterMode {
    BOOL name=[_raw hasPrefix:@";xm"];
    NSArray *parts = [_engine syllables:(name ? [_raw substringFromIndex:3] : _raw.lowercaseString)];
    if (parts.count < (name ? 1u : 2u)) return NO;
    NSMutableArray *lists = [NSMutableArray array];
    for (NSString *part in parts) {
        NSString *sound = [part stringByReplacingOccurrencesOfString:@"'" withString:@""];
        NSArray *characters = [_engine characters:sound];
        if (!characters.count) return NO;
        if (name) {
            NSString *priority=namePriorities(parts, lists.count);
            characters=[characters sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(Candidate *a,Candidate *b) {
                NSUInteger x=[priority rangeOfString:a.text].location, y=[priority rangeOfString:b.text].location;
                return x<y ? NSOrderedAscending : x>y ? NSOrderedDescending : NSOrderedSame;
            }];
        }
        [lists addObject:characters];
    }
    _parts = parts;
    _lists = lists;
    _picks = [NSMutableArray array];
    _items = _lists[0];
    _expanded = NO;
    _selection = 0;
    return YES;
}

- (NSString *)syllableLabel {
    if (_englishComposition) return @"英 ⇥";
    if (!_parts) return [_raw hasPrefix:@";"] ? @"快捷" : nil;
    NSString *sound = [_parts[_picks.count] stringByReplacingOccurrencesOfString:@"'" withString:@""];
    return [NSString stringWithFormat:@"%@%@  %lu/%lu", [_raw hasPrefix:@";xm"] ? @"姓名 " : @"", sound,
            (unsigned long)_picks.count+1, (unsigned long)_parts.count];
}

- (Candidate *)pickedPrefix {
    Candidate *prefix = [Candidate new];
    if ([_raw hasPrefix:@";xm"]) prefix.consumed=3;
    NSMutableString *text = [NSMutableString string];
    for (NSUInteger i = 0; i < _picks.count; ++i) {
        [text appendString:_lists[i][_picks[i].unsignedIntegerValue].text];
        prefix.consumed += _parts[i].length;
    }
    prefix.text = text;
    return prefix;
}

- (NSString *)preedit {
    if (!_picks.count) return [_raw hasPrefix:@";xm"] && _raw.length>3 ? [_raw substringFromIndex:3] : _raw;
    Candidate *prefix = self.pickedPrefix;
    return [prefix.text stringByAppendingString:[_raw substringFromIndex:prefix.consumed]];
}

- (BOOL)choose:(NSInteger)index {
    _commit = nil;
    if (index < 0 || index >= (NSInteger)_items.count) return NO;
    Candidate *item = _items[index];
    if (_englishComposition) {
        [self clear];
        _commit = item.text;
        return YES;
    }
    if (!_parts && [_raw hasPrefix:@";"]) {
        if (_tip) return YES;
        if ([_raw isEqual:@";"] && index>0) {
            [self update:@[@";",@";xm",@";dy",@";jt",@";rq",@";sj"][index]];
            return YES;
        }
        [self breakPhrase];
        _commit=item.text;
        [self update:@""];
        return YES;
    }
    if (_parts) {
        [_picks addObject:@(index)];
        if (_picks.count < _parts.count) {
            _items = _lists[_picks.count];
            _expanded = NO;
            _selection = 0;
            return YES;
        }
        item = self.pickedPrefix;
    }
    [self confirmChoice:item];
    _commit = item.text;
    [self update:[_raw substringFromIndex:item.consumed]];
    return YES;
}

- (BOOL)turnPage:(NSInteger)direction {
    _commit = nil;
    NSInteger size = _expanded ? GridSize : PageSize;
    NSInteger next = self.pageStart + (direction > 0 ? size : -size);
    if (next >= 0 && next < (NSInteger)_items.count) _selection = next;
    return YES;
}

// An unhandled key ends the English composition. The controller commits the
// literal spelling first and then lets the application handle the original key.
- (BOOL)englishKey:(NSUInteger)key characters:(NSString *)characters flags:(NSEventModifierFlags)flags {
    _commit=nil;
    if (_engine.disableEnglish || flags & (NSEventModifierFlagCommand|NSEventModifierFlagControl|
                                         NSEventModifierFlagOption|NSEventModifierFlagCapsLock)) return NO;
    unichar c=characters.length==1 ? [characters characterAtIndex:0] : 0;
    if ((c>='a' && c<='z') || (c>='A' && c<='Z')) {
        if (!_raw.length) [self clear];
        if (_raw.length==MaxInput) {
            _commit=_raw;
            _raw=@"";
        }
        _raw=[_raw stringByAppendingString:characters];
    } else if (_englishComposition && !(flags & NSEventModifierFlagShift)) {
        // Only numbered choices consume a digit. A keypad always types numbers.
        if (c>='1' && c<='0'+PageSize && !(flags & NSEventModifierFlagNumericPad))
            return [self choose:self.pageStart+c-'1'];
        if (key==kVK_Escape) {
            NSString *literal=_raw;
            [self clear];
            _commit=literal;
            return YES;
        }
        if (key==kVK_Delete) {
            _raw=[_raw substringToIndex:_raw.length-1];
        } else if (_items.count && key==kVK_Tab) {
            return [self choose:_selection];
        } else if (_items.count && (key==kVK_UpArrow || key==kVK_DownArrow)) {
            NSInteger count=(NSInteger)_items.count;
            _selection=(_selection+count+(key==kVK_DownArrow ? 1 : -1))%count;
            return YES;
        } else if (_items.count>PageSize && (key==kVK_PageUp || key==kVK_PageDown)) {
            return [self turnPage:key==kVK_PageDown ? 1 : -1];
        } else return NO;
    } else return NO;
    _englishComposition=_raw.length>0;
    _items=[_engine englishCompletions:_raw];
    _selection=0;
    return YES;
}

- (BOOL)key:(NSUInteger)key characters:(NSString *)characters flags:(NSEventModifierFlags)flags {
    _commit = nil;
    BOOL numeric = _afterDigit;
    _afterDigit = NO;
    if (flags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                 NSEventModifierFlagControl | NSEventModifierFlagCapsLock)) { [self breakPhrase]; return NO; }
    unichar c = characters.length == 1 ? [characters characterAtIndex:0] : 0;
    if (!_raw.length) {
        if (c >= '0' && c <= '9') {
            [self breakPhrase];
            _afterDigit = YES;
            return NO;
        }
        if (numeric && (c == '.' || c == ':')) return NO;
    }
    if (c == ';' && !_raw.length && _quickText) {
        [self breakPhrase];
        [self update:@";"];
        return YES;
    }
    if (c == ';' && [_raw isEqual:@";"]) return [self choose:0];
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z' && _raw.length && !_engine.disableEnglish && ![_raw hasPrefix:@";"]) || (c == '\'' && _raw.length)) {
        if (_picks.count) {
            // Continue typing after an explicit prefix without losing it.
            Candidate *prefix = self.pickedPrefix;
            [self confirmChoice:prefix];
            _commit = prefix.text;
            [self update:[_raw substringFromIndex:prefix.consumed]];
        }
        if (_raw.length == MaxInput) {
            // Do not silently discard keystrokes on long input.
            Candidate *item = _items.firstObject;
            _commit = [_raw hasPrefix:@";"] ? self.preedit : item.consumed == _raw.length ? item.text : _raw;
            [self update:c == '\'' ? @"" : characters];
        } else if (!(c == '\'' && [_raw hasSuffix:@"'"])) {
            [self update:[_raw stringByAppendingString:characters]];
        }
        return YES;
    }
    if (_raw.length) {
        if (key == kVK_Escape && _expanded) { _expanded = NO; return YES; }
        if (key == kVK_DownArrow && !_expanded && _items.count > PageSize) {
            _expanded = YES;
            return YES;
        }
        if (_expanded && (key == kVK_UpArrow || key == kVK_DownArrow)) {
            if (key == kVK_UpArrow) {
                if (_selection < self.pageStart+PageSize) _expanded = NO;
                else _selection -= PageSize;
            } else if ((_selection/PageSize+1)*PageSize < (NSInteger)_items.count) {
                _selection = MIN(_selection+PageSize,(NSInteger)_items.count-1);
            }
            return YES;
        }
        if (key == kVK_Tab && !(flags & NSEventModifierFlagShift)) {
            if ([_raw hasPrefix:@";xm"]) {
                [self update:[_raw substringFromIndex:3]];
                return YES;
            }
            if ([_raw hasPrefix:@";"]) return YES;
            if (!_parts) return [self startCharacterMode];
            [self update:_raw];
            return YES;
        }
        if (key == kVK_Delete && _parts) {
            if (!_picks.count) {
                [self update:[_raw hasPrefix:@";xm"] ? [_raw substringToIndex:_raw.length-1] : _raw];
            } else {
                _expanded = NO;
                _selection = _picks.lastObject.integerValue;
                [_picks removeLastObject];
                _items = _lists[_picks.count];
            }
            return YES;
        }
        if (key == kVK_Delete) {
            [self breakPhrase];
            [self update:[_raw substringToIndex:_raw.length-1]];
            return YES;
        }
        if (key == kVK_Escape) {
            [self clear];
            return YES;
        }
        if (key == kVK_Return || key == kVK_ANSI_KeypadEnter || (c == ' ' && !_items.count)) {
            _commit = [_raw hasPrefix:@";xm"] ? [_raw substringFromIndex:3] : _raw;
            [self update:@""];
            return YES;
        }
        if (c == ' ') return [self choose:_selection];
        if (c >= '1' && c <= '0'+PageSize) {
            [self choose:_selection/PageSize*PageSize + c - '1'];
            return YES;
        }
        if (key == kVK_LeftArrow || key == kVK_UpArrow) {
            if (_selection > 0) --_selection;
            return YES;
        }
        if (key == kVK_RightArrow || key == kVK_DownArrow) {
            if (_selection+1 < (NSInteger)_items.count) ++_selection;
            return YES;
        }
        if (key == kVK_PageDown || c == '=') return [self turnPage:1];
        if (key == kVK_PageUp || c == '-') return [self turnPage:-1];
    }
    static NSDictionary *punctuation;
    if (!punctuation) punctuation = @{
        @",":@"，", @".":@"。", @"?":@"？", @"!":@"！", @":":@"：", @";":@"；",
        @"(": @"（", @")":@"）", @"[":@"【", @"]":@"】", @"<":@"《", @">":@"》",
        @"\\":@"、"
    };
    NSString *mark = c ? punctuation[characters] : nil;
    if (mark) {
        if (_parts) {
            if (_picks.count+1 == _parts.count) [self choose:_selection];
            else {
                _commit = self.preedit;
                [self update:@""];
            }
            _commit = [_commit stringByAppendingString:mark];
            return YES;
        }
        if ([_raw hasPrefix:@";"]) {
            _commit=[_raw stringByAppendingString:mark];
            [self update:@""];
            return YES;
        }
        Candidate *selected = _items.count ? _items[_selection] : nil;
        NSString *text = selected && selected.consumed == _raw.length ? selected.text : _raw;
        if (selected && selected.consumed == _raw.length) [self confirmChoice:selected];
        _commit = [text stringByAppendingString:mark];
        [self update:@""];
        return YES;
    }
    [self breakPhrase];
    return NO;
}
@end
