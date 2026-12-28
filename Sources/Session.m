#import "Session.h"
#if TARGET_OS_OSX
#import "InputModes.h"
#import <Carbon/Carbon.h>
#else
static inline BOOL QPIsTerminal(NSString *bundleIdentifier) { (void)bundleIdentifier; return NO; }
#endif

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

enum { SessionRetiredClients = 8 };

@implementation Session {
    Engine *_engine;
    QPRankState *_rankState;
    NSUInteger _rankGeneration;
    BOOL _afterDigit, _tip;
    NSString *_chosenKey, *_chosenWord;
    NSMutableArray<NSArray<NSString *> *> *_recent;
    NSMutableArray<NSDictionary *> *_pendingChoices;
    BOOL _pendingJoinBroken;
    NSUInteger _nextLocation, _generation;
    NSTimeInterval _lastChoice;
    BOOL _continued, _shortcut;
    NSString *_context;
    const void *_terminalClient; // Identity only. Never retain or message a client.
    const void *_boundClient;    // Identity only. Single source of active client ownership.
    const void *_markedClient;   // Identity only. Client currently holding active markedText.
    const void *_retiredClients[SessionRetiredClients]; // Identity only. Superseded clients.
    NSUInteger _retiredWriteIndex;
    NSUInteger _contextEnd, _contextGeneration;
    NSTimeInterval _contextTime;
    NSTimeInterval _contextIdleTimeout;
    uint64_t _contextStamp;
    dispatch_source_t _contextTimer;
    // In character mode the original input stays intact until the final pick.
    NSArray<NSString *> *_parts;
    NSArray<NSArray<Candidate *> *> *_lists;
    NSMutableArray<NSNumber *> *_picks;
    NSMutableString *_revision;
    NSUInteger _editing;
    NSTimeInterval _predictionTime;
}
- (instancetype)initWithEngine:(Engine *)engine {
    if ((self = [super init])) {
        _engine = engine;
        _clientActive = YES;
        _clientGeneration = 1;
        _contextIdleTimeout = 15.0;
        _markedClientLocation = NSNotFound;
        [self clear];
    }
    return self;
}
- (void)dealloc {
    if (_contextTimer) {
        dispatch_source_cancel(_contextTimer);
        _contextTimer = nil;
    }
}
- (void)rememberRetiredPointer:(const void *)ptr {
    if (!ptr) return;
    for (NSUInteger i = 0; i < SessionRetiredClients; ++i) {
        if (_retiredClients[i] == ptr) return;
    }
    _retiredClients[_retiredWriteIndex % SessionRetiredClients] = ptr;
    ++_retiredWriteIndex;
}
- (void)forgetRetiredPointer:(const void *)ptr {
    if (!ptr) return;
    for (NSUInteger i = 0; i < SessionRetiredClients; ++i) {
        if (_retiredClients[i] == ptr) _retiredClients[i] = NULL;
    }
}
- (BOOL)hasActiveComposition {
    return _raw.length > 0 || _inlinePrefix.length > 0 || _clientMarked;
}
- (void)activateForClient:(id)client {
    const void *ptr = (__bridge const void *)client;
    if (_boundClient && _boundClient != ptr) [self rememberRetiredPointer:_boundClient];
    [self forgetRetiredPointer:ptr];
    _clientActive = YES;
    _boundClient = ptr;
    ++_clientGeneration;
    [self clear];
    [self resetClientState];
}
- (BOOL)isBoundToClient:(id)client {
    return _clientActive && client && _boundClient == (__bridge const void *)client;
}
- (BOOL)matchesBoundClient:(id)client {
    return client && (!_boundClient || _boundClient == (__bridge const void *)client);
}
- (BOOL)isRetiredClient:(id)client {
    const void *ptr = (__bridge const void *)client;
    if (!ptr) return NO;
    for (NSUInteger i = 0; i < SessionRetiredClients; ++i) {
        if (_retiredClients[i] == ptr) return YES;
    }
    return NO;
}
- (void)recordMarkOwner:(id)client {
    _markedClient = (__bridge const void *)client;
}
- (BOOL)ownsMarkInClient:(id)client {
    return client && _clientMarked && _markedClient != NULL && _markedClient == (__bridge const void *)client;
}
- (void)invalidateClientSession {
    if (_boundClient) [self rememberRetiredPointer:_boundClient];
    _clientActive = NO;
    ++_clientGeneration;
}
- (void)setApplication:(NSString *)app {
    if ([_application isEqual:app]) return;
    _application=[app copy];
    _terminal=QPIsTerminal(app);
    [self resetContext];
    [self breakPhrase];
}

- (void)dismissPrediction {
    if (!_predicting) return;
    _predicting=NO;
    _items=@[];
    _selection=0;
}

- (void)cancelContextTimer {
    ++_contextStamp;
    if (_contextTimer) {
        dispatch_source_cancel(_contextTimer);
        _contextTimer = nil;
    }
}

- (void)scheduleContextExpiry {
    [self cancelContextTimer];
    NSTimeInterval timeout = _contextIdleTimeout > 0 ? _contextIdleTimeout : 15.0;
    uint64_t stamp = _contextStamp;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!timer) return;
    _contextTimer = timer;
    int64_t delayNs = (int64_t)(timeout * (double)NSEC_PER_SEC);
    uint64_t leewayNs = delayNs > (int64_t)(200 * NSEC_PER_MSEC) ? 50 * NSEC_PER_MSEC : 2 * NSEC_PER_MSEC;
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, delayNs), DISPATCH_TIME_FOREVER, leewayNs);
    __weak Session *weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        Session *s = weakSelf;
        if (s && s->_contextStamp == stamp) [s purgeIdleState];
    });
    dispatch_resume(timer);
}

- (void)purgeIdleState {
    [self resetContext];
    _commit = nil;
    if (!self.hasActiveComposition) {
        [self breakPhrase];
    }
}

- (void)forgetOutput {
    [self cancelContextTimer];
    [self cancelRanking];
    _rankState=nil;
    _context=nil;
    _terminalClient=NULL;
    _contextEnd=NSNotFound;
}
- (void)resetContext {
    [self forgetOutput];
    [self dismissPrediction];
}
- (void)scheduleIdleCleanupIfNeeded {
    if ((_commit.length || _recent.count || _context.length) && !_contextTimer) {
        [self scheduleContextExpiry];
    }
}
- (NSString *)context {
    NSTimeInterval limit = _contextIdleTimeout > 0 ? _contextIdleTimeout : 15.0;
    if (_context.length && (!_ranker.enabled || _ranker.generation!=_contextGeneration ||
        NSProcessInfo.processInfo.systemUptime-_contextTime>limit)) [self resetContext];
    return _context ?: @"";
}
- (BOOL)needsCursorCheckIn:(id)client {
    if (_raw.length) return NO;
    if (_terminalClient && _terminalClient!=(__bridge const void *)client) {
        [self resetContext];
        [self breakPhrase];
    }
    return _predicting || _recent.count || self.context.length;
}
- (void)checkCursor:(NSUInteger)cursor {
    BOOL unknown=cursor==NSNotFound || _contextEnd==NSNotFound;
    if (unknown ? !_terminal : cursor!=_contextEnd) [self forgetOutput];
    if (cursor==NSNotFound || cursor!=_nextLocation || _generation!=_learning.generation) {
        [self dismissPrediction];
        _recent=nil;
    }
}
- (void)recordCommit:(NSString *)text at:(NSUInteger)location {
    if (location>=NSNotFound-text.length) { [self resetContext]; return; }
    if (location!=_contextEnd) [self resetContext];
    [self recordOutput:text endingAt:location+text.length client:nil];
}

static NSString *appendingOutput(NSString *context, NSString *text) {
    if (!text.length) return nil;
    for (NSUInteger i=0; i<text.length; ++i) {
        unichar c=[text characterAtIndex:i];
        if (c<0x4e00 || c>0x9fff) return nil;
    }
    NSString *combined=[context stringByAppendingString:text];
    return combined.length>64 ? [combined substringFromIndex:combined.length-64] : combined;
}

static BOOL containsChineseText(NSString *text) {
    for (NSUInteger i = 0; i < text.length; ++i) {
        unichar c = [text characterAtIndex:i];
        if (c >= 0x4e00 && c <= 0x9fff) return YES;
    }
    return NO;
}

- (void)recordOutput:(NSString *)text endingAt:(NSUInteger)cursor client:(id)client {
    _rankState=nil;
    if (!_ranker.enabled || _shortcut || (!_terminal && cursor==NSNotFound)) { [self resetContext]; return; }
    NSString *next=appendingOutput(self.context,text);
    if (!next) { [self resetContext]; return; }
    _context=next;
    _terminalClient=_terminal ? (__bridge const void *)client : NULL;
    _contextEnd=cursor;
    _contextTime=NSProcessInfo.processInfo.systemUptime;
    _contextGeneration=_ranker.generation;
    [self scheduleContextExpiry];
}

- (void)breakPhrase {
    _chosenKey = nil;
    _chosenWord = nil;
    _recent = nil;
    _continued = NO;
    _nextLocation = NSNotFound;
    if (_pendingChoices.count) _pendingJoinBroken = YES;
}

- (void)discardPendingChoices {
    [_pendingChoices removeAllObjects];
    _pendingJoinBroken = NO;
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
// `_continued` marks that the PREVIOUS segment left remaining pinyin in the same
// inline composition, allowing the next segment to join even when markedRange is
// unavailable; `hasMore` marks whether THIS segment leaves remaining pinyin.
- (void)recordChoiceKey:(NSString *)chosenKey word:(NSString *)chosenWord
                     at:(NSUInteger)location continued:(BOOL)hasMore allowPredict:(BOOL)allowPredict {
    if (!chosenWord || !chosenKey.length || _learning.paused) { [self breakPhrase]; return; }
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    BOOL adjacent = location != NSNotFound && location == _nextLocation;
    if ((!adjacent && !_continued) || now-_lastChoice > 8 || _generation != _learning.generation)
        _recent = nil;
    NSString *key = chosenKey, *word = chosenWord;
    NSMutableDictionary *records = [NSMutableDictionary dictionaryWithObject:word forKey:key];
    for (NSArray<NSString *> *piece in _recent.reverseObjectEnumerator) {
        if (piece[1].length + word.length > 6) break;
        key = [piece[0] stringByAppendingString:key];
        word = [piece[1] stringByAppendingString:word];
        records[key] = word;
    }
    [_learning record:records code:chosenKey application:_application previous:_recent.lastObject.lastObject];
    if (!allowPredict && !hasMore) { [self breakPhrase]; return; }
    if (!_recent) _recent = [NSMutableArray array];
    [_recent addObject:@[chosenKey,chosenWord]];
    if (_recent.count > 2) [_recent removeObjectAtIndex:0];
    _nextLocation = location>=NSNotFound-chosenWord.length ? NSNotFound : location+chosenWord.length;
    _lastChoice = now;
    _generation = _learning.generation;
    _continued = hasMore;
    if (!_contextTimer) [self scheduleContextExpiry];
    if (allowPredict && _predictionsEnabled && !hasMore && !_shortcut && _nextLocation!=NSNotFound && chosenWord.length>=2) {
        NSString *next=[_learning predictionAfter:chosenWord application:_application];
        if (!next) {
            static NSDictionary *phrases;
            static dispatch_once_t once;
            dispatch_once(&once,^{
                phrases=@{@"麻烦你":@"帮我看一下", @"请帮我":@"检查一下", @"收到":@"谢谢",
                          @"辛苦":@"了", @"稍等":@"一下", @"感谢":@"您的支持",
                          @"会议":@"纪要", @"有问题":@"随时联系", @"明天":@"上午",
                          @"代码":@"审查", @"单元":@"测试", @"稍后":@"回复"};
            });
            next=phrases[chosenWord];
        }
        if (next) {
            Candidate *item=[Candidate new];
            item.text=next;
            _items=@[item];
            _predicting=YES;
            _predictionTime=now;
        }
    }
}

- (void)stageConfirmedAt:(NSUInteger)location {
    if (!_chosenWord || !_chosenKey.length || _learning.paused || ![_commit isEqual:_chosenWord]) {
        [self breakPhrase];
        return;
    }
    if (!_pendingChoices) _pendingChoices = [NSMutableArray array];
    [_pendingChoices addObject:@{
        @"key": _chosenKey,
        @"word": _chosenWord,
        @"location": @(location),
        @"continued": @(_raw.length > 0),
        @"resetRecent": @(_pendingJoinBroken),
        @"epoch": @(_learning.epoch)
    }];
    _pendingJoinBroken = NO;
    _chosenKey = nil;
    _chosenWord = nil;
}

- (BOOL)hasPendingLearningForCommit:(BOOL)includeCurrent {
    if (!_learning || _learning.paused) return NO;
    if (_pendingChoices.count > 0) return YES;
    return includeCurrent && _chosenWord.length > 0 && _chosenKey.length > 0;
}

- (void)flushPendingChoices {
    if (!_pendingChoices.count) { _pendingJoinBroken = NO; return; }
    if (!_learning || _learning.paused) { [self discardPendingChoices]; return; }
    NSArray<NSDictionary *> *staged = [_pendingChoices copy];
    BOOL brokenAfter = _pendingJoinBroken;
    [_pendingChoices removeAllObjects];
    _pendingJoinBroken = NO;
    NSUInteger currentEpoch = _learning.epoch;
    for (NSDictionary *entry in staged) {
        if ([entry[@"epoch"] unsignedIntegerValue] != currentEpoch) {
            _recent = nil;
            _continued = NO;
            _nextLocation = NSNotFound;
            continue;
        }
        if ([entry[@"resetRecent"] boolValue]) {
            _recent = nil;
            _continued = NO;
            _nextLocation = NSNotFound;
        }
        [self recordChoiceKey:entry[@"key"]
                         word:entry[@"word"]
                           at:[entry[@"location"] unsignedIntegerValue]
                    continued:[entry[@"continued"] boolValue]
                 allowPredict:NO];
    }
    if (brokenAfter) {
        _recent = nil;
        _continued = NO;
        _nextLocation = NSNotFound;
    }
}

- (void)confirmedAt:(NSUInteger)location {
    if (!_chosenWord || !_chosenKey.length || _learning.paused) { [self breakPhrase]; return; }
    NSString *key = _chosenKey, *word = _chosenWord;
    BOOL exactCommit = [_commit isEqual:word];
    BOOL continued = exactCommit && _raw.length > 0;
    _chosenKey = nil;
    _chosenWord = nil;
    [self recordChoiceKey:key word:word at:location continued:continued allowPredict:exactCommit];
}

- (void)endCharacterMode {
    _revision=nil;
    _parts = nil;
    _lists = nil;
    _picks = nil;
}

- (void)resetClientState {
    [self discardPendingChoices];
    _clientMarked = NO;
    _markedClient = NULL;
    _inlinePrefix = nil;
    _markedClientText = nil;
    _markedClientSelection = NSMakeRange(0, 0);
    _markedClientLocation = NSNotFound;
}

- (void)restoreRaw:(NSString *)raw {
    if (raw.length) {
        [self update:[raw copy]];
        return;
    }
    [self cancelRanking];
    [self endCharacterMode];
    _rankState = nil;
    _shortcut = NO;
    _afterDigit = NO;
    _tip = NO;
    _raw = @"";
    _items = @[];
    _commit = nil;
    _expanded = NO;
    _selection = 0;
}

- (void)clear {
    [self resetContext];
    _shortcut=NO;
    [self endCharacterMode];
    [self discardPendingChoices];
    [self breakPhrase];
    _afterDigit = NO;
    _tip = NO;
    _raw = @"";
    _items = @[];
    _commit = nil;
    _expanded = NO;
    _selection = 0;
}
- (NSInteger)pageStart { NSInteger size = _expanded ? GridSize : PageSize; return _selection / size * size; }

- (void)update:(NSString *)raw {
    [self update:raw committing:nil];
}

- (void)cancelRanking {
    [_rankState cancelPending];
}

- (void)update:(NSString *)raw committing:(NSString *)prefix {
    [self cancelRanking];
    [self endCharacterMode];
    if (prefix.length || !raw.length || [raw hasPrefix:@";"] || !_ranker.enabled) _rankState=nil;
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
    NSString *previous=nil;
    if (_learning) {
        NSDictionary *lastStaged = _pendingChoices.lastObject;
        if (lastStaged && !_pendingJoinBroken && !_learning.paused &&
            [lastStaged[@"epoch"] unsignedIntegerValue] == _learning.epoch) {
            previous = lastStaged[@"word"];
        } else {
            previous=_generation==_learning.generation &&
                NSProcessInfo.processInfo.systemUptime-_lastChoice<=8 ? _recent.lastObject.lastObject : nil;
        }
        if (prefix.length) previous=_shortcut ? nil : _chosenWord;
    }
    if (raw.length && _ranker.enabled) {
        NSString *context=self.context; // Only committed pure-Chinese history; expires on idle.
        // Uncommitted partial-pick prefixes participate in ranking the remainder of this
        // composition, without mutating committed session context before final insertText:.
        NSString *uncommitted = _inlinePrefix.length
            ? (prefix.length ? [_inlinePrefix stringByAppendingString:prefix] : _inlinePrefix)
            : prefix;
        if (uncommitted.length) {
            if (_shortcut) {
                context = @"";
            } else {
                NSString *merged = appendingOutput(context, uncommitted);
                context = merged ?: (appendingOutput(@"", uncommitted) ?: @"");
            }
        }
        if (!_rankState || _rankGeneration!=_ranker.generation) {
            _rankState=[_ranker newCompositionState];
            _rankGeneration=_ranker.generation;
        }
        _rankState.disableCorrections=_engine.disableCorrections;
        if (_refreshCandidates && _ranker.supportsVariants) {
            __weak Session *weakSelf=self;
            __weak QPRankState *state=_rankState;
            NSUInteger generation=_learning.generation;
            _rankState.lateRanking=^(NSArray<Candidate *> *ranked,BOOL strong) {
                Session *s=weakSelf;
                if (!s || !state || state!=s->_rankState || !s->_refreshCandidates ||
                    !s->_ranker.enabled || s->_rankGeneration!=s->_ranker.generation ||
                    generation!=s->_learning.generation || state.disableCorrections!=s->_engine.disableCorrections ||
                    s->_selection || s->_expanded || s->_parts || s->_predicting ||
                    ![s->_raw isEqual:raw]) return;
                NSArray<Candidate *> *next=ranked;
                if (s->_learning)
                    next=[s->_learning rank:next input:raw application:s->_application previous:previous
                              strongContext:strong];
                Candidate *first=next.firstObject,*old=s->_items.firstObject;
                if (!first || ([first.text isEqual:old.text] && first.consumed==old.consumed)) return;
                s->_refreshCandidates(^{ s->_items=QPCandidatesForDisplay(next,raw.length); });
            };
        }
        _items=[_ranker rank:_items input:raw context:context state:_rankState];
        _rankState.lateRanking=nil;
    }
    if (_learning) {
        _items=[_learning rank:_items input:raw application:_application previous:previous
                 strongContext:_rankState.strongContext];
    }
    _items = QPCandidatesForDisplay(_items, raw.length);
}

- (BOOL)canManage:(NSInteger)index {
    if (!_learning || _learning.paused || _parts || !_raw.length || [_raw hasPrefix:@";"] ||
        index<0 || index>=(NSInteger)_items.count) return NO;
    Candidate *c=_items[index];
    if (c.consumed!=_raw.length || c.text.length>6 || ![_raw isEqual:_raw.lowercaseString]) return NO;
    for (NSUInteger i=0;i<c.text.length;i++) {
        unichar ch=[c.text characterAtIndex:i];
        if (ch<0x4e00 || ch>0x9fff) return NO;
    }
    return YES;
}
- (BOOL)manage:(NSInteger)index action:(WordPreference)action {
    if (![self canManage:index] ||
        ![_learning setPreference:action code:_raw word:_items[index].text]) return NO;
    [self breakPhrase];
    [self update:_raw];
    return YES;
}

- (BOOL)beginRevision {
    if (_parts || !_items.count || [_raw hasPrefix:@";"]) return NO;
    Candidate *source=_items[_selection];
    if (source.consumed!=_raw.length) return NO;
    NSArray *parts=[_engine syllables:_raw];
    if (!parts.count || source.text.length!=parts.count) return NO;
    if (![self startCharacterMode]) return NO;
    for (NSUInteger i=0;i<_parts.count;i++) {
        NSString *ch=[source.text substringWithRange:NSMakeRange(i,1)];
        if (![[_lists[i] valueForKey:@"text"] containsObject:ch]) {
            [self update:_raw];
            return NO;
        }
    }
    _revision=[source.text mutableCopy];
    _editing=_parts.count-1;
    _items=_lists[_editing];
    return YES;
}

- (void)finishRevision:(NSString *)suffix {
    Candidate *result=[Candidate new];
    result.text=_revision;
    result.consumed=_raw.length;
    [self confirmChoice:result];
    _commit=[result.text stringByAppendingString:suffix];
    [self update:@""];
}

- (NSRange)preeditSelection {
    return _revision ? NSMakeRange(_editing,1) : NSMakeRange(self.preedit.length,0);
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
    if (_predicting) return @"联想";
    if (_revision) return [NSString stringWithFormat:@"改字 %@  %lu/%lu",
        [_parts[_editing] stringByReplacingOccurrencesOfString:@"'" withString:@""],
        (unsigned long)_editing+1,(unsigned long)_parts.count];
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
    if (_revision) return _revision.copy;
    if (!_picks.count) return [_raw hasPrefix:@";xm"] && _raw.length>3 ? [_raw substringFromIndex:3] : _raw;
    Candidate *prefix = self.pickedPrefix;
    return [prefix.text stringByAppendingString:[_raw substringFromIndex:prefix.consumed]];
}

- (BOOL)choose:(NSInteger)index {
    [self cancelRanking];
    _commit = nil;
    _shortcut=[_raw hasPrefix:@";"];
    if (index < 0 || index >= (NSInteger)_items.count) return NO;
    Candidate *item = _items[index];
    if (_predicting) {
        [self dismissPrediction];
        if (!_predictionsEnabled || _learning.paused || _generation!=_learning.generation ||
            NSProcessInfo.processInfo.systemUptime-_predictionTime>3) return NO;
        _commit=item.text;
        [self breakPhrase];
        return YES;
    }
    if (_revision) {
        [_revision replaceCharactersInRange:NSMakeRange(_editing,1) withString:item.text];
        _selection=index;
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
    [self update:[_raw substringFromIndex:item.consumed] committing:_commit];
    return YES;
}

- (BOOL)turnPage:(NSInteger)direction {
    [self cancelRanking];
    _commit = nil;
    NSInteger size = _expanded ? GridSize : PageSize;
    NSInteger next = self.pageStart + (direction > 0 ? size : -size);
    if (next >= 0 && next < (NSInteger)_items.count) _selection = next;
    return YES;
}

- (BOOL)key:(NSUInteger)key characters:(NSString *)characters flags:(NSEventModifierFlags)flags {
    [self cancelRanking];
    _commit = nil;
    _shortcut=[_raw hasPrefix:@";"];
    if (_predicting) {
        if (!(flags & NSEventModifierFlagDeviceIndependentFlagsMask) &&
            key==kVK_Tab) return [self choose:0];
        [self dismissPrediction];
        if (key==kVK_Escape) return YES;
    }
    BOOL numeric = _afterDigit;
    _afterDigit = NO;
    if (flags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                 NSEventModifierFlagControl | NSEventModifierFlagCapsLock)) { [self breakPhrase]; return NO; }
    unichar c = characters.length == 1 ? [characters characterAtIndex:0] : 0;
    if (key==kVK_Tab && (flags & NSEventModifierFlagShift) && _raw.length) {
        if (_revision) [self update:_raw];
        else if (![self beginRevision]) {
#if TARGET_OS_OSX
            NSBeep();
#endif
        }
        return YES;
    }
    if (_revision) {
        if (key==kVK_LeftArrow || key==kVK_RightArrow) {
            if (key==kVK_LeftArrow && _editing) --_editing;
            if (key==kVK_RightArrow && _editing+1<_parts.count) ++_editing;
            _items=_lists[_editing];
            _selection=0;
            _expanded=NO;
            return YES;
        }
        if (key==kVK_Escape || key==kVK_Delete || key==kVK_Tab) {
            [self update:_raw];
            return YES;
        }
        if (key==kVK_Return || key==kVK_ANSI_KeypadEnter || c==' ') {
            [self finishRevision:@""];
            return YES;
        }
        if (c>='a' && c<='z') {
            [self finishRevision:@""];
            [self update:characters committing:_commit];
            return YES;
        }
        if (c=='\'' || (c>='A' && c<='Z')) return YES;
    }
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
        [self resetContext];
        [self update:@";"];
        return YES;
    }
    if (c == ';' && [_raw isEqual:@";"]) return [self choose:0];
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z' && _raw.length && !_engine.disableEnglish && ![_raw hasPrefix:@";"]) || (c == '\'' && _raw.length)) {
        NSString *rest=_raw;
        if (_picks.count) {
            if (_inlinePrefix.length >= MaxInlinePrefix) {
                if (_onLimitReached) _onLimitReached();
                return YES;
            }
            // Continue typing after an explicit prefix without losing it.
            Candidate *prefix = self.pickedPrefix;
            [self confirmChoice:prefix];
            _commit = prefix.text;
            rest=[_raw substringFromIndex:prefix.consumed];
        }
        NSUInteger effPrefixLen = _inlinePrefix.length + _commit.length;
        if (rest.length == MaxInput) {
            Candidate *item = _items.firstObject;
            BOOL fullPinyin = ![_raw hasPrefix:@";"] && item && item.consumed == _raw.length;
            NSString *seg = [_raw hasPrefix:@";"] ? self.preedit : (fullPinyin ? item.text : _raw);
            BOOL chineseSeg = fullPinyin && containsChineseText(seg);
            if (effPrefixLen + seg.length > MaxInlinePrefix) {
                if (!chineseSeg || c == '\'') {
                    // Flush raw/non-Chinese run (plus current key) in one insertText: with empty pending,
                    // preserving 100% of characters while keeping at most 1 host mutation per keystroke.
                    NSString *tail = c == '\'' ? @"" : characters;
                    _commit = _commit.length ? [[_commit stringByAppendingString:seg] stringByAppendingString:tail]
                                             : [seg stringByAppendingString:tail];
                    [self update:@"" committing:_commit];
                } else {
                    if (_onLimitReached) _onLimitReached();
                }
                return YES;
            }
            _commit = _commit.length ? [_commit stringByAppendingString:seg] : seg;
            [self update:c == '\'' ? @"" : characters committing:_commit];
        } else if (!(c == '\'' && [rest hasSuffix:@"'"])) {
            if (effPrefixLen + rest.length >= MaxInlinePrefix + MaxInput) {
                if (_onLimitReached) _onLimitReached();
                return YES;
            }
            [self update:[rest stringByAppendingString:characters] committing:_commit];
        } else if (_commit.length) {
            [self update:rest committing:_commit];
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
        if (_revision) { [self finishRevision:mark]; return YES; }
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
        if (!_contextTimer) [self scheduleContextExpiry];
        return YES;
    }
    [self breakPhrase];
    return NO;
}
@end
