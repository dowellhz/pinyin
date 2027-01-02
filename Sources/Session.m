#import "Session.h"
#import "QPCharUtils.h"
#if TARGET_OS_OSX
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

static dispatch_source_t createOneShotMainTimer(NSTimeInterval timeout, dispatch_block_t handler) {
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!timer) return nil;
    int64_t delayNs = (int64_t)(timeout * (double)NSEC_PER_SEC);
    uint64_t leewayNs = delayNs > (int64_t)(200 * NSEC_PER_MSEC) ? 50 * NSEC_PER_MSEC : 2 * NSEC_PER_MSEC;
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, delayNs), DISPATCH_TIME_FOREVER, leewayNs);
    dispatch_source_set_event_handler(timer, handler);
    dispatch_resume(timer);
    return timer;
}

static inline BOOL isPureChineseString(NSString *text) {
    return QPStringIsHan(text, 0);
}

#if TARGET_OS_OSX
enum { SessionRetiredClients = 8 };
#include "Spelling.h"
#include "MacTextTools.h"

@interface QPDirectPhrase : Candidate
@end
@implementation QPDirectPhrase
@end

@interface QPFullReading : Candidate
@end
@implementation QPFullReading
@end

// A parallel full reading has no double-key offsets or learning key.
static NSArray *withFullReading(NSArray<Candidate *> *items, NSString *reading, NSUInteger length) {
    if (!reading.length) return items;
    NSMutableArray *list = items.mutableCopy;
    for (Candidate *c in items) {
        if (![c.text isEqual:reading]) continue;
        if (c.consumed == length || c == items.firstObject) return items;
        [list removeObjectIdenticalTo:c];
        break;
    }
    Candidate *extra = [QPFullReading new];
    extra.text = reading;
    extra.consumed = length;
    [list insertObject:extra atIndex:MIN((NSUInteger)1,list.count)];
    return list;
}

static BOOL asciiLetter(unichar c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
}

static NSString *spacedCommit(NSString *text) {
    if (text.length < 2) return text;
    NSUInteger start = 0;
    BOOL previousHan = NO;
    NSMutableString *result = nil;
    for (NSUInteger i=0; i<text.length; ++i) {
        unichar c = [text characterAtIndex:i];
        BOOL han = c >= 0x4e00 && c <= 0x9fff;
        if (!han && !asciiLetter(c) && !(c >= '0' && c <= '9')) return text;
        if (i && han != previousHan) {
            if (!result) result = [NSMutableString string];
            [result appendString:[text substringWithRange:NSMakeRange(start,i-start)]];
            [result appendString:@" "];
            start = i;
        }
        previousHan = han;
    }
    return result ? [result stringByAppendingString:[text substringFromIndex:start]] : text;
}

static NSArray<Candidate *> *withPhrases(NSArray<Candidate *> *items, NSArray<NSString *> *values, NSUInteger length) {
    if (!values.count) return items;
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:items.count + values.count];
    Candidate *first = items.firstObject;
    if (first) [result addObject:first];
    // Keep the default choice, but give other matches full shortcut semantics and order.
    for (NSString *value in values) {
        if ([first.text isEqual:value]) continue;
        QPDirectPhrase *phrase = [QPDirectPhrase new];
        phrase.text = value;
        phrase.consumed = length;
        [result addObject:phrase];
    }
    for (NSUInteger i = 1; i < items.count; ++i) {
        if (![values containsObject:items[i].text]) [result addObject:items[i]];
    }
    return result;
}

// The dot is a possible spelling of the raw input, not a change of input
// mode. Keep all the normal candidates and their original consumption offsets.
static NSArray<Candidate *> *withAddress(NSArray<Candidate *> *items, NSString *address, NSString *raw, Engine *engine) {
    if (!address) return items;
    static NSSet *suffixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        suffixes = [NSSet setWithArray:[@"com cn org net edu gov io co ai me cc tv dev app tech xyz info biz vip top hk tw uk jp us de fr"
                                        componentsSeparatedByString:@" "]];
    });
    // A suffix can itself be a syllable. A full reading keeps its first choice.
    BOOL preferAddress = [suffixes containsObject:address.pathExtension.lowercaseString] &&
                         [engine fullPathCost:raw.lowercaseString.UTF8String length:(int)raw.length] == INT_MAX;
    NSMutableArray *list = items.mutableCopy;
    for (Candidate *item in items) {
        if ([item.text isEqual:address]) { [list removeObjectIdenticalTo:item]; break; }
    }
    QPDirectPhrase *literal = [QPDirectPhrase new];
    literal.text = address;
    literal.consumed = raw.length;
    [list insertObject:literal atIndex:preferAddress || !list.count ? 0 : 1];
    return list;
}
#endif

@implementation Session {
    Engine *_engine;
    QPRankState *_rankState;
    NSUInteger _rankGeneration;
    BOOL _afterDigit, _tip;
#if TARGET_OS_OSX
    NSString *_pairOpen, *_pairClose;
    unichar _pairKey;
    NSUInteger _insertion;
    NSUInteger _literalTriggerLength;
    BOOL _periodPaged;
    NSString *_address;
    NSArray<NSString *> *_doubleParts;
#endif
    NSString *_chosenKey, *_chosenWord;
    NSMutableArray<NSArray<NSString *> *> *_recent;
    NSMutableArray<NSDictionary *> *_pendingChoices;
    BOOL _pendingJoinBroken;
    NSUInteger _nextLocation, _generation;
    NSTimeInterval _lastChoice;
    BOOL _continued, _shortcut;
    NSString *_context;
    const void *_terminalClient; // Identity only. Never retain or message a client.
#if TARGET_OS_OSX
    const void *_boundClient;    // Identity only. Single source of active client ownership.
    const void *_markedClient;   // Identity only. Client currently holding active markedText.
    const void *_unresolvedMarkClient; // Identity only. Client whose finishIn: ended in Unknown.
    const void *_retiredClients[SessionRetiredClients]; // Identity only. Superseded clients.
    NSUInteger _retiredWriteIndex;
#endif
    NSUInteger _contextEnd, _contextGeneration;
    NSTimeInterval _contextTime;
    NSTimeInterval _contextIdleTimeout;
    uint64_t _contextStamp;
    dispatch_source_t _contextTimer;
#if TARGET_OS_OSX
    NSString *_unresolvedMarkText;
    NSTimeInterval _unresolvedMarkTime;
    uint64_t _unresolvedMarkStamp;
    dispatch_source_t _unresolvedMarkTimer;
#endif
    // In character mode the original input stays intact until the final pick.
    NSArray<NSString *> *_parts;
    NSArray<NSArray<Candidate *> *> *_lists;
    NSMutableArray<NSNumber *> *_picks;
    NSMutableString *_revision;
    NSUInteger _editing;
    NSTimeInterval _predictionTime;
#if TARGET_OS_IOS
    NSArray<NSString *> *_t9Syllables;
    NSString *_t9FilterSyllable;
#endif
}
- (instancetype)initWithEngine:(Engine *)engine {
    if ((self = [super init])) {
        _engine = engine;
#if TARGET_OS_OSX
        _candidateCount = PageSize;
        _candidateFontSize = 16;
        _clientActive = YES;
        _clientGeneration = 1;
        _markedClientLocation = NSNotFound;
        _markedClientFallbackCursor = NSNotFound;
        _markedClientFallbackLen = 0;
        _markedClientRangeSupported = NO;
        _unresolvedMarkLocation = NSNotFound;
        _unresolvedMarkFallbackCursor = NSNotFound;
#endif
        _contextIdleTimeout = 15.0;
        [self clear];
    }
    return self;
}
- (void)dealloc {
    if (_contextTimer) {
        dispatch_source_cancel(_contextTimer);
        _contextTimer = nil;
    }
#if TARGET_OS_OSX
    if (_unresolvedMarkTimer) {
        dispatch_source_cancel(_unresolvedMarkTimer);
        _unresolvedMarkTimer = nil;
    }
#endif
}
- (BOOL)hasActiveComposition {
#if TARGET_OS_OSX
    if (_pairClose || _clientMarked) return YES;
#endif
    return _raw.length > 0 || _inlinePrefix.length > 0;
}

#if TARGET_OS_OSX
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
- (BOOL)isBoundToClientPtr:(const void *)ptr {
    return _clientActive && ptr != NULL && _boundClient == ptr;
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
- (void)cancelUnresolvedMarkTimer {
    ++_unresolvedMarkStamp;
    if (_unresolvedMarkTimer) {
        dispatch_source_cancel(_unresolvedMarkTimer);
        _unresolvedMarkTimer = nil;
    }
}
- (void)scheduleUnresolvedMarkExpiry {
    [self cancelUnresolvedMarkTimer];
    NSTimeInterval timeout = _contextIdleTimeout > 0 ? _contextIdleTimeout : 15.0;
    uint64_t stamp = _unresolvedMarkStamp;
    __weak Session *weakSelf = self;
    _unresolvedMarkTimer = createOneShotMainTimer(timeout, ^{
        Session *s = weakSelf;
        if (s && s->_unresolvedMarkStamp == stamp) {
            [s clearUnresolvedMark];
        }
    });
}
- (BOOL)expireUnresolvedMarkIfNeeded {
    if (!_unresolvedMarkClient && !_unresolvedMarkText) return NO;
    NSTimeInterval limit = _contextIdleTimeout > 0 ? _contextIdleTimeout : 15.0;
    if (_unresolvedMarkTime <= 0 || NSProcessInfo.processInfo.systemUptime - _unresolvedMarkTime > limit) {
        [self clearUnresolvedMark];
        return YES;
    }
    return NO;
}
- (NSString *)unresolvedMarkText {
    [self expireUnresolvedMarkIfNeeded];
    return _unresolvedMarkText;
}
- (void)recordUnresolvedMarkForClient:(id)client
                                 text:(NSString *)text
                             location:(NSUInteger)location
                       fallbackCursor:(NSUInteger)fallbackCursor
                          fallbackLen:(NSUInteger)fallbackLen
                       rangeSupported:(BOOL)rangeSupported {
    const void *ptr = (__bridge const void *)client;
    if (!ptr || !text.length) return;
    _unresolvedMarkClient = ptr;
    _unresolvedMarkText = [text copy];
    _unresolvedMarkLocation = location;
    _unresolvedMarkFallbackCursor = fallbackCursor;
    _unresolvedMarkFallbackLen = fallbackLen;
    _unresolvedMarkRangeSupported = rangeSupported;
    _unresolvedMarkTime = NSProcessInfo.processInfo.systemUptime;
    [self scheduleUnresolvedMarkExpiry];
}
- (BOOL)hasUnresolvedMarkForClient:(id)client {
    [self expireUnresolvedMarkIfNeeded];
    return client && _unresolvedMarkClient != NULL &&
           _unresolvedMarkClient == (__bridge const void *)client && _unresolvedMarkText.length > 0;
}
- (void)clearUnresolvedMark {
    [self cancelUnresolvedMarkTimer];
    _unresolvedMarkClient = NULL;
    _unresolvedMarkText = nil;
    _unresolvedMarkLocation = NSNotFound;
    _unresolvedMarkFallbackCursor = NSNotFound;
    _unresolvedMarkFallbackLen = 0;
    _unresolvedMarkRangeSupported = NO;
    _unresolvedMarkTime = 0;
}
- (void)invalidateClientSession {
    if (_boundClient) [self rememberRetiredPointer:_boundClient];
    _clientActive = NO;
    ++_clientGeneration;
}
#endif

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
    __weak Session *weakSelf = self;
    _contextTimer = createOneShotMainTimer(timeout, ^{
        Session *s = weakSelf;
        if (s && s->_contextStamp == stamp) {
#if TARGET_OS_OSX
            [s clearUnresolvedMark];
#endif
            [s purgeIdleState];
        }
    });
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
#if TARGET_OS_OSX
    _periodPaged = NO;
    _spacingClass = 0;
#endif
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
#if TARGET_OS_OSX
    if (_spacingClass) return YES;
#endif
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
    if (!isPureChineseString(text)) return nil;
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

- (void)clearPhraseJoinChain {
    _recent = nil;
    _continued = NO;
    _nextLocation = NSNotFound;
}

- (void)breakPhrase {
    _chosenKey = nil;
    _chosenWord = nil;
    [self clearPhraseJoinChain];
    if (_pendingChoices.count) _pendingJoinBroken = YES;
}

- (void)discardPendingChoices {
    [_pendingChoices removeAllObjects];
    _pendingJoinBroken = NO;
}

- (void)confirmChoice:(Candidate *)item {
#if TARGET_OS_OSX
    if ([item isKindOfClass:QPFullReading.class]) { [self breakPhrase]; return; }
#endif
    if (!_learning || _learning.paused || item.text.length > 6 ||
        [item.text rangeOfCharacterFromSet:NSCharacterSet.lowercaseLetterCharacterSet].location!=NSNotFound ||
        [item.text rangeOfCharacterFromSet:NSCharacterSet.uppercaseLetterCharacterSet].location!=NSNotFound) {
        [self breakPhrase];
        return;
    }
    _chosenWord = item.text;
    _chosenKey = [_raw substringToIndex:item.consumed];
#if TARGET_OS_OSX
    if (_doubleParts) _chosenKey = [[_doubleParts subarrayWithRange:NSMakeRange(0,item.consumed/2)] componentsJoinedByString:@""];
#endif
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
            [self clearPhraseJoinChain];
            continue;
        }
        if ([entry[@"resetRecent"] boolValue]) {
            [self clearPhraseJoinChain];
        }
        [self recordChoiceKey:entry[@"key"]
                         word:entry[@"word"]
                           at:[entry[@"location"] unsignedIntegerValue]
                    continued:[entry[@"continued"] boolValue]
                 allowPredict:NO];
    }
    if (brokenAfter) {
        [self clearPhraseJoinChain];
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

#if TARGET_OS_OSX
- (void)resetClientState {
    _pairOpen = _pairClose = nil;
    [self discardPendingChoices];
    _clientMarked = NO;
    _markedClient = NULL;
    _inlinePrefix = nil;
    _markedClientText = nil;
    _markedClientSelection = NSMakeRange(0, 0);
    _markedClientLocation = NSNotFound;
    _markedClientFallbackCursor = NSNotFound;
    _markedClientFallbackLen = 0;
    _markedClientRangeSupported = NO;
}
#endif

#if TARGET_OS_IOS
- (void)stageInlineCommitAt:(NSUInteger)location {
    if (!_commit.length || !_raw.length) return;
    [self stageConfirmedAt:location];
    _inlinePrefix = _inlinePrefix.length ? [_inlinePrefix stringByAppendingString:_commit] : [_commit copy];
    // A filter or preference refresh can redeliver the same tail without another key event.
    _commit = nil;
}

- (void)setT9Mode:(BOOL)t9Mode {
    if (_t9Mode == t9Mode) return;
    if (_raw.length) [self clear];
    _t9Mode = t9Mode;
}

- (BOOL)selectT9Syllable:(NSString *)syllable {
    if (!_t9Mode || !_raw.length) return NO;
    NSString *clean = syllable.length ? syllable.lowercaseString : nil;
    if ((clean == nil && _t9FilterSyllable == nil) ||
        (clean && [_t9FilterSyllable isEqualToString:clean])) {
        return YES;
    }
    if (clean.length) {
        if (clean.length > _raw.length) return NO;
        if (![_t9Syllables containsObject:clean]) return NO;
    }
    _t9FilterSyllable = [clean copy];
    [self update:_raw];
    return YES;
}

- (NSString *)t9AsciiFallbackForRaw:(NSString *)raw {
    if (!raw.length) return @"";
    NSMutableString *out = [NSMutableString stringWithCapacity:raw.length];
    for (NSUInteger i = 0; i < raw.length; ++i) {
        unichar c = [raw characterAtIndex:i];
        switch (c) {
            case '2': [out appendString:@"a"]; break;
            case '3': [out appendString:@"d"]; break;
            case '4': [out appendString:@"g"]; break;
            case '5': [out appendString:@"j"]; break;
            case '6': [out appendString:@"m"]; break;
            case '7': [out appendString:@"p"]; break;
            case '8': [out appendString:@"t"]; break;
            case '9': [out appendString:@"w"]; break;
            default: [out appendFormat:@"%C", c]; break;
        }
    }
    return out;
}

static Candidate *cloneCandidateWithConsumed(Candidate *src, NSUInteger consumed) {
    Candidate *dst = [Candidate new];
    dst.text = src.text;
    dst.pinyin = src.pinyin;
    dst.lexicalCost = src.lexicalCost;
    dst.consumed = consumed;
    dst.sentencePrefixLength = src.sentencePrefixLength;
    dst.composedInitials = src.composedInitials;
    dst.corrected = src.corrected;
    dst.personalName = src.personalName;
    dst.shortFullWord = src.shortFullWord;
    dst.customWord = src.customWord;
    dst.customTieCount = src.customTieCount;
    dst.modelName = src.modelName;
    dst.rawLetters = src.rawLetters;
    return dst;
}

static NSArray<Candidate *> *mapT9SyntheticBreak(NSArray<Candidate *> *items, NSUInteger filterLen) {
    if (!items.count) return items;
    NSMutableArray<Candidate *> *mapped = [NSMutableArray arrayWithCapacity:items.count];
    for (Candidate *c in items) {
        NSUInteger adj = (c.consumed > filterLen) ? (c.consumed - 1) : c.consumed;
        [mapped addObject:(adj != c.consumed) ? cloneCandidateWithConsumed(c, adj) : c];
    }
    return mapped;
}

static BOOL t9PinyinMatchesFilter(NSString *py, NSString *filter) {
    if (!filter.length) return YES;
    if (!py.length) return NO;
    if ([py isEqualToString:filter]) return YES;
    return py.length > filter.length && [py hasPrefix:filter] && [py characterAtIndex:filter.length] == ' ';
}

static NSArray<Candidate *> *reconcileT9LearnedCandidates(Engine *engine,
                                                          NSArray<Candidate *> *ranked,
                                                          NSArray<Candidate *> *beforeLearn,
                                                          NSString *raw,
                                                          NSString *filter) {
    if (!ranked.count || ranked == beforeLearn) return ranked;
    NSMutableArray<Candidate *> *matched = [NSMutableArray arrayWithCapacity:ranked.count];
    NSMutableSet<NSString *> *beforeTexts = filter.length ? [NSMutableSet setWithCapacity:beforeLearn.count] : nil;
    if (filter.length) {
        for (Candidate *bc in beforeLearn) {
            if (bc.text.length) [beforeTexts addObject:bc.text];
        }
    }
    for (Candidate *c in ranked) {
        if (!c.pinyin.length && c.consumed > 0 && c.consumed <= raw.length) {
            c.pinyin = [engine t9PinyinForWord:c.text raw:[raw substringToIndex:c.consumed]];
        }
        if (filter.length && ![beforeTexts containsObject:c.text] && !t9PinyinMatchesFilter(c.pinyin, filter)) {
            continue;
        }
        [matched addObject:c];
    }
    return matched;
}

- (void)restoreRaw:(NSString *)raw t9Filter:(NSString *)filter {
    if (raw.length) {
        _t9FilterSyllable = [filter copy];
        [self update:[raw copy]];
        return;
    }
    [self restoreRaw:@""];
}

- (void)restoreItems:(NSArray<Candidate *> *)items {
    _items = items ?: @[];
}
#endif

- (void)resetCompositionBuffers {
#if TARGET_OS_OSX
    _periodPaged = NO;
    _address = nil;
    _literalTriggerLength = 0;
    _insertion = 0;
    _doubleParts = nil;
    _pairOpen = _pairClose = nil;
#endif
    _shortcut = NO;
    _afterDigit = NO;
    _tip = NO;
#if TARGET_OS_IOS
    _t9FilterSyllable = nil;
    _t9Syllables = @[];
#endif
    _raw = @"";
    _items = @[];
    _commit = nil;
    _expanded = NO;
    _selection = 0;
}

- (void)restoreRaw:(NSString *)raw {
    if (raw.length) {
#if TARGET_OS_IOS
        _t9FilterSyllable = nil;
#endif
        [self update:[raw copy]];
        return;
    }
    [self cancelRanking];
    [self endCharacterMode];
    _rankState = nil;
    [self resetCompositionBuffers];
}

- (void)clear {
#if TARGET_OS_IOS
    _inlinePrefix = nil;
#endif
    [self resetContext];
    [self endCharacterMode];
    [self discardPendingChoices];
    [self breakPhrase];
    [self resetCompositionBuffers];
}
#if TARGET_OS_OSX
- (void)setCandidateCount:(NSInteger)count {
    _candidateCount = count == 5 || count == 7 ? count : PageSize;
}
#endif
- (NSInteger)pageCapacity {
#if TARGET_OS_OSX
    return _expanded ? 3 * _candidateCount : _candidateCount;
#else
    return _expanded ? GridSize : PageSize;
#endif
}
- (NSInteger)pageStart {
    NSInteger size = self.pageCapacity;
    return _selection / size * size;
}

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
#if TARGET_OS_OSX
    _periodPaged = NO;
    _address = nil;
    _literalTriggerLength = 0;
    _insertion = raw.length;
    _doubleParts = nil;
#endif
    _expanded = NO;
    _selection = 0;
    _tip = NO;
    if ([raw hasPrefix:@";"]) {
        BOOL name = [raw hasPrefix:@";xm"];
        if (name && [self startCharacterMode]) return;
        NSString *code=[raw substringFromIndex:1];
        NSArray *values=name ? @[] : [_quickText valuesFor:code learning:_learning];
        NSString *toolHint = nil;
#if TARGET_OS_OSX
        if (!name && (!values.count || [code hasPrefix:@":"])) {
            NSString *key = [code hasPrefix:@":"] ? [code substringFromIndex:1] : code;
            values = toolResults(_engine, key, &toolHint) ?: values;
        }
        if (!code.length && values.count == 6)
            values = [values arrayByAddingObjectsFromArray:@[@"符号 fh",@"查字 u",@"计算 v"]];
#endif
        if (!values.count) {
            _tip=YES;
            NSString *tip=name ? @"请输入姓名全拼" : @"继续输入缩写，回车保留原文";
            if ([code isEqual:@"jt"]) tip=_quickText.historyEnabled ? @"暂无剪贴板记录" : @"请在字在菜单开启剪贴板历史";
            values=@[toolHint ?: tip];
        }
        NSMutableArray *items=[NSMutableArray array];
        for (NSString *value in values) {
            Candidate *item=[Candidate new];
            item.text=value;
#if TARGET_OS_OSX
            if (_englishPunctuation && !code.length && !items.count) item.text = @";";
#endif
            item.consumed=raw.length;
            [items addObject:item];
        }
        _items=items;
        return;
    }
    NSString *lookupKey = raw;
#if TARGET_OS_IOS
    BOOL syntheticBreak = NO;
    NSUInteger filterLen = 0;
    if (prefix.length || !raw.length) _t9FilterSyllable = nil;
    if (_t9Mode && raw.length && ![raw hasPrefix:@";"]) {
        _t9Syllables = [_engine t9Syllables:raw];
        if (_t9FilterSyllable.length &&
            (_t9FilterSyllable.length > raw.length || ![_t9Syllables containsObject:_t9FilterSyllable])) {
            _t9FilterSyllable = nil;
        }
    } else {
        _t9FilterSyllable = nil;
        _t9Syllables = @[];
    }
    filterLen = _t9FilterSyllable.length;
    if (_t9Mode && filterLen > 0 && filterLen <= raw.length) {
        if (filterLen == raw.length) {
            lookupKey = _t9FilterSyllable;
        } else if ([raw characterAtIndex:filterLen] == '\'') {
            lookupKey = [_t9FilterSyllable stringByAppendingString:[raw substringFromIndex:filterLen]];
        } else {
            lookupKey = [NSString stringWithFormat:@"%@'%@", _t9FilterSyllable, [raw substringFromIndex:filterLen]];
            syntheticBreak = YES;
        }
    }
    _items = _t9Mode ? [_engine lookupT9:lookupKey] : [_engine lookup:lookupKey];
#else
    _doubleParts = doubleParts(_engine,raw,_spelling);
    if (_doubleParts) lookupKey = [_doubleParts componentsJoinedByString:@""];
    NSString *fullReading = nil;
    if (_doubleParts && (_typingOptions & QPParallelPinyin) && ![raw containsString:@";"]) {
        NSArray *sounds = [_engine syllables:raw];
        if ([[sounds componentsJoinedByString:@""] isEqual:raw])
            fullReading = [_engine literalWordForSounds:sounds];
    }
    _items = [_engine lookup:lookupKey];
    NSArray *phrases = (_typingOptions & QPDirectPhrases) ?
        [_quickText directPhrases:raw] : nil;
#endif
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
    NSString *learningKey = raw;
#if TARGET_OS_OSX
    if (_doubleParts) learningKey = lookupKey;
#endif
    BOOL rankerInCooldown = [_ranker respondsToSelector:@selector(inMemoryCooldown)] && _ranker.inMemoryCooldown;
    if (raw.length && _ranker.enabled && !rankerInCooldown) {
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
        if ([_rankState respondsToSelector:@selector(setLearnedPhrases:)]) {
            BOOL rankerActive = (_ranker && _ranker.enabled && !_ranker.inMemoryCooldown);
#if TARGET_OS_IOS
            BOOL passLearned = (rankerActive && _learning && !_learning.paused && !_t9Mode && raw.length >= 3);
#else
            BOOL passLearned = (rankerActive && _learning && !_learning.paused && raw.length >= 3);
#endif
            _rankState.learnedPhrases = passLearned ? [_learning activePhraseEntries] : nil;
        }
#if TARGET_OS_IOS
        BOOL allowLate = (_ranker.supportsVariants || _t9Mode);
#else
        BOOL allowLate = _ranker.supportsVariants;
#endif
        if (_refreshCandidates && allowLate) {
            __weak Session *weakSelf=self;
            __weak QPRankState *state=_rankState;
            NSUInteger generation=_learning.generation;
#if TARGET_OS_IOS
            NSString *expectedFilter = [_t9FilterSyllable copy];
#endif
            _rankState.lateRanking=^(NSArray<Candidate *> *ranked,BOOL strong) {
                Session *s=weakSelf;
                if (!s || !state || state!=s->_rankState || !s->_refreshCandidates ||
                    !s->_ranker.enabled || s->_rankGeneration!=s->_ranker.generation ||
                    generation!=s->_learning.generation || state.disableCorrections!=s->_engine.disableCorrections ||
                    s->_selection || s->_expanded || s->_parts || s->_predicting ||
                    ![s->_raw isEqual:raw]) return;
#if TARGET_OS_IOS
                if ((expectedFilter != s->_t9FilterSyllable) &&
                    ![expectedFilter isEqualToString:s->_t9FilterSyllable]) return;
                NSArray<Candidate *> *next = syntheticBreak ? mapT9SyntheticBreak(ranked, filterLen) : ranked;
#else
                if (s->_literalTriggerLength || s->_insertion != raw.length) return;
                NSArray<Candidate *> *next = ranked;
#endif
                if (s->_learning) {
                    NSArray<Candidate *> *preLearn = next;
                    next=[s->_learning rank:next input:learningKey application:s->_application previous:previous
                              strongContext:strong];
#if TARGET_OS_IOS
                    if (s->_t9Mode) {
                        next = reconcileT9LearnedCandidates(s->_engine, next, preLearn, raw, expectedFilter);
                    }
#else
                    (void)preLearn;
#endif
                }
#if TARGET_OS_OSX
                next = mapDoubleOffsets(s->_engine,addFuzzySounds(s->_engine,next,lookupKey,s->_fuzzySounds),s->_doubleParts);
#endif
                Candidate *first=next.firstObject,*old=s->_items.firstObject;
                if (!first || ([first.text isEqual:old.text] && first.consumed==old.consumed)) return;
                NSArray *display = QPCandidatesForDisplay(next,raw.length);
#if TARGET_OS_OSX
                display = withPhrases(withFullReading(display,fullReading,raw.length),phrases,raw.length);
                display = withAddress(display,s->_address,raw,s->_engine);
#endif
                [s annotateCandidates:display raw:raw lookupKey:lookupKey];
                s->_refreshCandidates(^{ s->_items=display; });
            };
        }
        _items=[_ranker rank:_items input:lookupKey context:context state:_rankState];
        _rankState.lateRanking=nil;
    }
#if TARGET_OS_IOS
    if (syntheticBreak) {
        _items = mapT9SyntheticBreak(_items, filterLen);
    }
#endif
    if (_learning) {
        NSArray<Candidate *> *preLearn = _items;
        _items=[_learning rank:_items input:learningKey application:_application previous:previous
                 strongContext:_rankState.strongContext];
#if TARGET_OS_IOS
        if (_t9Mode) {
            _items = reconcileT9LearnedCandidates(_engine, _items, preLearn, raw, _t9FilterSyllable);
        }
#else
        (void)preLearn;
#endif
    }
#if TARGET_OS_OSX
    _items = mapDoubleOffsets(_engine,addFuzzySounds(_engine,_items,lookupKey,_fuzzySounds),_doubleParts);
#endif
    _items = QPCandidatesForDisplay(_items, raw.length);
#if TARGET_OS_OSX
    _items = withPhrases(withFullReading(_items,fullReading,raw.length),phrases,raw.length);
#endif
    [self annotateCandidates:_items raw:raw lookupKey:lookupKey];
}

- (void)annotateCandidates:(NSArray<Candidate *> *)items raw:(NSString *)raw lookupKey:(NSString *)lookupKey {
    if (!raw.length || _predicting || [raw hasPrefix:@";"]) return;
    NSUInteger limit = MIN(items.count, (NSUInteger)24);
    for (NSUInteger i = 0; i < limit; ++i) {
        Candidate *c = items[i];
        if (c.rawLetters || c.customWord || !c.consumed || c.consumed > raw.length) {
            c.annotatedText = nil;
            continue;
        }
        NSString *candKey = nil;
#if TARGET_OS_IOS
        if (_t9Mode) {
            candKey = c.pinyin.length ? c.pinyin : [_engine t9PinyinForWord:c.text raw:[raw substringToIndex:c.consumed]];
        } else {
            candKey = [raw substringToIndex:c.consumed];
        }
#else
        if (_doubleParts) {
            if (c.consumed == raw.length) {
                candKey = lookupKey;
            } else if ((c.consumed % 2) == 0 && (c.consumed / 2) <= _doubleParts.count) {
                candKey = [[_doubleParts subarrayWithRange:NSMakeRange(0, c.consumed / 2)] componentsJoinedByString:@""];
            }
        } else {
            candKey = [raw substringToIndex:c.consumed];
        }
#endif
        c.annotatedText = candKey.length ? [_engine annotatedTextForWord:c.text input:candKey] : nil;
    }
}

#if TARGET_OS_OSX
// Keep only the boundary type and expected caret, never the Latin text.
- (NSInteger)spacingForText:(NSString *)text {
    if (!(_typingOptions & QPAutoSpace) || _terminal || _shortcut || !text.length) return 0;
    if (isPureChineseString(text)) return 1;
    for (NSUInteger i = 0; i < text.length; ++i) {
        unichar c = [text characterAtIndex:i];
        if (!asciiLetter(c) && (c < '0' || c > '9')) return 0;
    }
    return 2;
}
- (void)recordSpacing:(NSInteger)kind endingAt:(NSUInteger)end {
    _spacingClass = end == NSNotFound ? 0 : kind;
    if (_spacingClass) {
        _contextEnd = end;
        [self scheduleContextExpiry];
    }
}
- (BOOL)vertical { return (_typingOptions & QPVertical) != 0; }

- (BOOL)canSaveCandidate:(NSInteger)index {
    if (_literalTriggerLength || _parts || !_raw.length || [_raw hasPrefix:@";"] ||
        index < 0 || index >= (NSInteger)_items.count) return NO;
    Candidate *item = _items[index];
    return ![item isKindOfClass:QPDirectPhrase.class] && ![item isKindOfClass:QPFullReading.class] && isPureChineseString(item.text);
}
#endif
- (BOOL)canManage:(NSInteger)index {
#if TARGET_OS_OSX
    if (![self canSaveCandidate:index]) return NO;
#endif
    if (!_learning || _learning.paused || _parts || !_raw.length || [_raw hasPrefix:@";"] ||
        index<0 || index>=(NSInteger)_items.count) return NO;
    Candidate *c=_items[index];
    if (c.consumed!=_raw.length || c.text.length>6 || ![_raw isEqual:_raw.lowercaseString]) return NO;
    return isPureChineseString(c.text);
}
- (BOOL)manage:(NSInteger)index action:(WordPreference)action {
    NSString *code = _raw;
#if TARGET_OS_OSX
    if (_doubleParts) code = [_doubleParts componentsJoinedByString:@""];
#endif
    if (![self canManage:index] ||
        ![_learning setPreference:action code:code word:_items[index].text]) return NO;
    [self breakPhrase];
    [self update:_raw];
    return YES;
}

- (BOOL)beginRevision {
    if (_parts || !_items.count || [_raw hasPrefix:@";"]) return NO;
    Candidate *source=_items[_selection];
#if TARGET_OS_OSX
    if ([source isKindOfClass:QPFullReading.class] || [source isKindOfClass:QPDirectPhrase.class]) return NO;
#endif
    if (source.consumed!=_raw.length) return NO;
    NSArray *parts = [self compositionSounds];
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
#if TARGET_OS_OSX
    if (!_parts && !_address && !_literalTriggerLength && ![_raw hasPrefix:@";"] && (_typingOptions & QPEditPinyin))
        return NSMakeRange(_pairOpen.length + _insertion,0);
    if (_pairClose) return _revision ? NSMakeRange(_pairOpen.length + _editing, 1)
                                     : NSMakeRange(self.preedit.length - _pairClose.length, 0);
#endif
    return _revision ? NSMakeRange(_editing,1) : NSMakeRange(self.preedit.length,0);
}

- (NSArray *)compositionSounds {
#if TARGET_OS_OSX
    if (_doubleParts) return _doubleParts.count*2 == _raw.length ? _doubleParts : nil;
#endif
    return [_engine syllables:([_raw hasPrefix:@";xm"] ? [_raw substringFromIndex:3] : _raw.lowercaseString)];
}

- (BOOL)startCharacterMode {
    BOOL name=[_raw hasPrefix:@";xm"];
    NSArray *parts = [self compositionSounds];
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
#if TARGET_OS_OSX
    _address = nil;
#endif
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
#if TARGET_OS_OSX
    if (!_parts && _doubleParts) {
        NSArray *suffix = _doubleParts.count > 3 ?
            [_doubleParts subarrayWithRange:NSMakeRange(_doubleParts.count-3,3)] : _doubleParts;
        NSString *spelled = [[suffix componentsJoinedByString:@" "] stringByReplacingOccurrencesOfString:@"'" withString:@""];
        if (suffix != _doubleParts) spelled = [@"…" stringByAppendingString:spelled];
        return _raw.length%2 ? [spelled stringByAppendingFormat:@" %@",[_raw substringFromIndex:_raw.length-1]] : spelled;
    }
#endif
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
#if TARGET_OS_OSX
        if (_doubleParts) { prefix.consumed += 2; continue; }
#endif
        prefix.consumed += _parts[i].length;
    }
    prefix.text = text;
    return prefix;
}

- (NSString *)preedit {
#if TARGET_OS_OSX
    if (_address) return _address;
    if (_pairClose) return [NSString stringWithFormat:@"%@%@%@", _pairOpen, self.innerPreedit, _pairClose];
#endif
    return self.innerPreedit;
}

- (NSString *)innerPreedit {
    if (_revision) return _revision.copy;
#if TARGET_OS_IOS
    if (_t9Mode && _raw.length && ![_raw hasPrefix:@";"]) {
        Candidate *first = _items.firstObject;
        NSString *py = first.pinyin;
        if (!py.length && first && first.consumed > 0 && first.consumed <= _raw.length) {
            py = [_engine t9PinyinForWord:first.text raw:[_raw substringToIndex:first.consumed]];
        }
        if (py.length) {
            if (first.consumed >= _raw.length) return py;
            NSString *tail = [self t9AsciiFallbackForRaw:[_raw substringFromIndex:first.consumed]];
            return [NSString stringWithFormat:@"%@ %@", py, tail];
        }
        return [self t9AsciiFallbackForRaw:_raw];
    }
#endif
    if (!_picks.count) return [_raw hasPrefix:@";xm"] && _raw.length>3 ? [_raw substringFromIndex:3] : _raw;
    Candidate *prefix = self.pickedPrefix;
    return [prefix.text stringByAppendingString:[_raw substringFromIndex:prefix.consumed]];
}

#if TARGET_OS_OSX
- (NSString *)outputText:(NSString *)text {
    if (!text.length || _terminal) return text;
    if (_typingOptions & QPTraditional)
        text = [text stringByApplyingTransform:@"Simplified-Traditional" reverse:NO] ?: text;
    if (_typingOptions & QPWideASCII) {
        NSMutableString *wide = text.mutableCopy;
        for (NSUInteger i = 0; i < wide.length; ++i) {
            unichar c = [wide characterAtIndex:i];
            if (c >= 32 && c <= 126)
                [wide replaceCharactersInRange:NSMakeRange(i,1) withString:
                    [NSString stringWithFormat:@"%C",(unichar)(c == 32 ? 0x3000 : c + 0xfee0)]];
        }
        return wide;
    }
    return text;
}

- (NSString *)displayTextForCandidate:(Candidate *)item {
    if (([_raw hasPrefix:@";"] && !_parts) || [item isKindOfClass:QPDirectPhrase.class]) return item.text;
    if (item.annotatedText.length) {
        if (!_terminal && (_typingOptions & QPTraditional)) {
            return [item.annotatedText stringByApplyingTransform:@"Simplified-Traditional" reverse:NO] ?: item.annotatedText;
        }
        return item.annotatedText;
    }
    return [self outputText:item.text];
}

// Keep a pair inside the marked range, without querying the document or sending arrow keys.
- (void)wrapPairCommit {
    if (!_shortcut && _commit.length) _commit = [self outputText:_commit];
    if (!_pairClose || !_commit.length) return;
    _commit = [_pairOpen stringByAppendingString:_commit];
    if (_raw.length) {
        _pairOpen = @""; // The opening mark now belongs to the staged prefix.
    } else {
        _commit = [_commit stringByAppendingString:_pairClose];
        _pairOpen = _pairClose = nil;
    }
}
#endif

- (BOOL)choose:(NSInteger)index {
    BOOL handled = [self chooseCandidate:index];
#if TARGET_OS_OSX
    if (handled) [self wrapPairCommit];
#endif
    return handled;
}

- (BOOL)chooseCandidate:(NSInteger)index {
#if TARGET_OS_OSX
    _periodPaged = NO;
#endif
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
#if TARGET_OS_OSX
    if ([item isKindOfClass:QPDirectPhrase.class]) {
        [self breakPhrase];
        _shortcut = YES;
        _commit = item.text;
        [self update:@""];
        return YES;
    }
#endif
    if (!_parts && [_raw hasPrefix:@";"]) {
        if (_tip) return YES;
        if ([_raw isEqual:@";"] && index>0) {
            NSArray *commands = @[@";",@";xm",@";dy",@";jt",@";rq",@";sj",@";:fh",@";:u",@";:v"];
            if (index < (NSInteger)commands.count) [self update:commands[index]];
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
#if TARGET_OS_OSX
    if (_shortcut && _parts) _commit = [self outputText:_commit];
#endif
#if TARGET_OS_OSX
    if ((_typingOptions & QPAutoSpace) && !_terminal) _commit = spacedCommit(_commit);
#endif
    [self update:[_raw substringFromIndex:item.consumed] committing:_commit];
    return YES;
}

- (BOOL)turnPage:(NSInteger)direction {
#if TARGET_OS_OSX
    _periodPaged = NO;
#endif
    [self cancelRanking];
    _commit = nil;
    NSInteger size = self.pageCapacity;
    NSInteger next = self.pageStart + (direction > 0 ? size : -size);
    if (next >= 0 && next < (NSInteger)_items.count) _selection = next;
    return YES;
}

- (BOOL)key:(NSUInteger)key characters:(NSString *)characters flags:(NSEventModifierFlags)flags {
    BOOL handled = [self handleKey:key characters:characters flags:flags];
#if TARGET_OS_OSX
    if (handled) [self wrapPairCommit];
#endif
    return handled;
}

#if TARGET_OS_OSX
- (void)updateAddress:(NSString *)text {
    // Only the candidate and marked text contain dots. Engine offsets always
    // refer to the same letters as an ordinary Pinyin composition.
    [self update:[text stringByReplacingOccurrencesOfString:@"." withString:@""]];
    if (text.length == _raw.length) return;
    _address = text;
    _items = withAddress(_items,text,_raw,_engine);
}

// Keep the literal entirely in the marked range. No lookup, learning, or
// access to the surrounding field. A leading grave accent is an explicit escape.
- (BOOL)literalKey:(NSUInteger)key character:(unichar)c text:(NSString *)text {
    if (key == kVK_Escape || (key == kVK_Delete && _raw.length == 1)) {
        [self clear];
    } else if (key == kVK_Delete) {
        _raw = [_raw substringToIndex:_raw.length-1];
        if (_raw.length < _literalTriggerLength) [self updateAddress:_raw];
    } else if (key == kVK_Return || key == kVK_ANSI_KeypadEnter || c == ' ') {
        if (_commitPaused) return YES;
        _commit = [_raw hasPrefix:@"`"] && _raw.length > 1 ? [_raw substringFromIndex:1] : _raw;
        _shortcut = YES;
        [self update:@""];
    } else if (c >= 33 && c <= 126) {
        if (_raw.length >= 512) { if (_onLimitReached) _onLimitReached(); return YES; }
        if (!_literalTriggerLength) {
            [self breakPhrase];
            if (_address) { _raw = _address; _address = nil; }
            _rankState = nil;
            _items = @[];
            _expanded = NO;
            _selection = 0;
            _doubleParts = nil;
            _literalTriggerLength = _raw.length + text.length;
        }
        _raw = [_raw stringByAppendingString:text];
    } else return NO;
    return YES;
}
#endif

- (BOOL)handleKey:(NSUInteger)key characters:(NSString *)characters flags:(NSEventModifierFlags)flags {
#if TARGET_OS_OSX
    BOOL afterPeriod = _periodPaged;
    _periodPaged = NO;
#endif
    [self cancelRanking];
    _commit = nil;
    _shortcut=[_raw hasPrefix:@";"];
    if (_predicting) {
        if (!(flags & NSEventModifierFlagDeviceIndependentFlagsMask) &&
            key==kVK_Tab) return [self chooseCandidate:0];
        [self dismissPrediction];
        if (key==kVK_Escape) return YES;
    }
    BOOL numeric = _afterDigit;
    _afterDigit = NO;
    if (flags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                 NSEventModifierFlagControl | NSEventModifierFlagCapsLock)) { [self breakPhrase]; return NO; }
    unichar c = characters.length == 1 ? [characters characterAtIndex:0] : 0;
    BOOL directRows = NO;
#if TARGET_OS_OSX
    if (_shortcut && !_parts) {
        BOOL calc = [_raw hasPrefix:@";:v"] || ([_raw hasPrefix:@";v"] &&
            (_raw.length == 2 ? _tip : !asciiLetter([_raw characterAtIndex:2])));
        if ((calc && c && [@"0123456789.+-*/" containsString:characters]) ||
            ([_raw isEqual:@";"] && c == ':')) {
            if (_raw.length < MaxInput) [self update:[_raw stringByAppendingString:characters]];
            return YES;
        }
        if (calc && c == '=' && !_tip)
            return _commitPaused || [self chooseCandidate:_items.count == 2 ? 1 : 0];
    }
    BOOL plain = !_parts && !_shortcut && !_pairClose && !_inlinePrefix.length && !_terminal;
    BOOL smartDot = plain && (_typingOptions & QPSmartASCII) && (_pagingKeys & QPPageCommaPeriod) &&
                    _spelling == QPFullPinyin && _insertion == _raw.length && !_commitPaused;
    if (smartDot && afterPeriod && asciiLetter(c) && !(flags & NSEventModifierFlagDeviceIndependentFlagsMask)) {
        NSString *head = _address ?: _raw;
        [self updateAddress:[NSString stringWithFormat:@"%@.%@",head,characters]];
        return YES;
    }
    if (_address) {
        if (key == kVK_Delete) {
            [self updateAddress:[_address substringToIndex:_address.length-1]];
            return YES;
        }
        if (key == kVK_Return || key == kVK_ANSI_KeypadEnter) {
            if (_commitPaused) return YES;
            _shortcut = YES;
            _commit = _address;
            [self update:@""];
            return YES;
        }
        if (asciiLetter(c) || (c == '.' && (NSInteger)_items.count <= _candidateCount && ![_address hasSuffix:@"."])) {
            if (_raw.length >= MaxInput) return [self literalKey:key character:c text:characters];
            [self updateAddress:[_address stringByAppendingString:characters]];
            return YES;
        }
        if (c == ':' || (c == '/' && !_quickPick))
            return [self literalKey:key character:c text:characters];
        if ((_typingOptions & QPEditPinyin) && (key == kVK_LeftArrow || key == kVK_Home))
            [self update:_raw];
    }
    if (_literalTriggerLength || (plain && (_typingOptions & QPSmartASCII) && _insertion == _raw.length &&
        ((!_raw.length && c == 96) || (c == '@' && _raw.length) ||
         (c == '.' && [_raw.lowercaseString isEqual:@"www"]) ||
         (c == ':' && [@[@"http",@"https",@"ftp"] containsObject:_raw.lowercaseString]))))
        return [self literalKey:key character:c text:characters];
    if ((_typingOptions & QPEditPinyin) && !_parts && !_shortcut && _raw.length &&
        (!(flags & NSEventModifierFlagShift) || asciiLetter(c))) {
        if (key == kVK_LeftArrow || key == kVK_RightArrow || key == kVK_Home || key == kVK_End) {
            if (key == kVK_LeftArrow && _insertion) --_insertion;
            if (key == kVK_RightArrow && _insertion < _raw.length) ++_insertion;
            if (key == kVK_Home) _insertion = 0;
            if (key == kVK_End) _insertion = _raw.length;
            return YES;
        }
        BOOL back = key == kVK_Delete, forward = key == kVK_ForwardDelete;
        if (back || forward || (_insertion < _raw.length && (asciiLetter(c) || c == 39))) {
            if ((back && !_insertion) || (forward && _insertion == _raw.length)) return YES;
            if (!back && !forward && _raw.length >= MaxInput) {
                if (_onLimitReached) _onLimitReached();
                return YES;
            }
            NSUInteger pos = _insertion - (back ? 1 : 0);
            NSString *replacement = back || forward ? @"" : characters;
            if (c == 39 && (!pos || [_raw characterAtIndex:pos-1] == 39 || [_raw characterAtIndex:pos] == 39)) return YES;
            NSString *changed = [_raw stringByReplacingCharactersInRange:NSMakeRange(pos,back || forward ? 1 : 0)
                                                             withString:replacement];
            [self breakPhrase];
            [self update:changed];
            _insertion = pos + replacement.length;
            return YES;
        }
    }
    if (_pairClose) {
        if (!_raw.length && (key == kVK_Delete || key == kVK_Escape)) {
            [self clear];
            return YES;
        }
        if (!_raw.length && (c == _pairKey || key == kVK_Return || key == kVK_ANSI_KeypadEnter ||
                             key == kVK_RightArrow || c == ' ')) {
            _commit = [_pairOpen stringByAppendingString:_pairClose];
            _pairOpen = _pairClose = nil;
            return YES;
        }
        if (_raw.length && c == _pairKey && c != '\'') c = ' ';
        if (!_raw.length && c >= '0' && c <= '9') {
            _commit = characters;
            return YES;
        }
    } else if ((_pairPunctuation || ((_typingOptions & QPCornerQuotes) && (c == '"' || c == 39))) &&
               !_englishPunctuation && !_raw.length && !_inlinePrefix.length && !_terminal) {
        NSString *pair = nil;
        switch (c) {
            case '"': pair = (_typingOptions & QPCornerQuotes) ? @"「」" : @"“”"; _pairKey = '"'; break;
            case '\'': pair = (_typingOptions & QPCornerQuotes) ? @"『』" : @"‘’"; _pairKey = '\''; break;
            case '(': pair = @"（）"; _pairKey = ')'; break;
            case '[': pair = @"【】"; _pairKey = ']'; break;
            case '<': pair = @"《》"; _pairKey = '>'; break;
        }
        if (pair) {
            [self breakPhrase];
            [self resetContext];
            _pairOpen = [pair substringToIndex:1];
            _pairClose = [pair substringFromIndex:1];
            return YES;
        }
    }
    NSInteger columns = _candidateCount;
    if (_spelling == QPMSPinyin && c == ';' && !_parts && !_shortcut && _raw.length%2 &&
        _raw.length < MaxInput && _insertion == _raw.length) {
        NSString *expanded = [_raw stringByAppendingString:@";"];
        if (doubleParts(_engine,expanded,_spelling)) { [self update:expanded]; return YES; }
    }
    if (_quickPick && _raw.length && !_shortcut && !_parts && !_revision &&
        !(flags & NSEventModifierFlagShift) && c) {
        BOOL brackets = (_typingOptions & QPBracketPick) != 0;
        unichar second = brackets ? '[' : ';';
        unichar third = brackets ? ']' : (_typingOptions & QPQuotePick) ? 39 : '/';
        if (c == second || c == third) {
            NSInteger pick = _selection/columns*columns + (c == second ? 1 : 2);
            if (pick < (NSInteger)_items.count) return _commitPaused || [self chooseCandidate:pick];
        }
    }
    // Keep punctuation and editing keys available for a single row and special modes.
    if (_pagingKeys && _raw.length && !_shortcut && !_parts && !_revision && (NSInteger)_items.count > columns) {
        BOOL shift = (flags & NSEventModifierFlagShift) != 0;
        if (key == kVK_Tab && (_pagingKeys & QPPageTab))
            return _commitPaused || [self turnPage:shift ? -1 : 1];
        if (!shift && (_pagingKeys & QPPageCommaPeriod)) {
            if (c == ',' && _commitPaused) return YES;
            if (c == ',' && self.pageStart > 0) return [self turnPage:-1];
            if (c == '.') {
                if (_commitPaused) return YES;
                BOOL first = smartDot && !_expanded && !self.pageStart && _raw.length < MaxInput &&
                             ![_raw containsString:@"'"] && ![_address hasSuffix:@"."];
                [self turnPage:1];
                _periodPaged = first && self.pageStart > 0;
                return YES;
            }
        }
        if (!shift && (_pagingKeys & QPPageBrackets) && (c == '[' || c == ']'))
            return _commitPaused || [self turnPage:c == '[' ? -1 : 1];
        directRows = !shift && (_pagingKeys & QPPageArrows);
    }
#else
    const NSInteger columns = PageSize;
#endif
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
#if TARGET_OS_IOS
    BOOL activeT9 = _t9Mode;
#else
    BOOL activeT9 = NO;
#endif
#if TARGET_OS_OSX
    if (!_raw.length && !_terminal && (_typingOptions & QPWideASCII) && c >= 32 && c <= 126 &&
        !(c >= 'a' && c <= 'z') && c != ';' && !_pairClose &&
        (_englishPunctuation || ![@",.?!:()[]<>\\" containsString:characters])) {
        [self breakPhrase];
        _commit = characters;
        return YES;
    }
#endif
    if (!_raw.length) {
        if (c >= '0' && c <= '9' && !(activeT9 && c >= '2' && c <= '9')) {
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
    if (c == ';' && [_raw isEqual:@";"]) return [self chooseCandidate:0];
    BOOL isCompositionInput = activeT9
        ? ((c >= '2' && c <= '9' && ![_raw hasPrefix:@";"]) || (c >= 'a' && c <= 'z' && [_raw hasPrefix:@";"]) || (c == '\'' && _raw.length && ![_raw hasPrefix:@";"]))
        : ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z' && _raw.length && !_engine.disableEnglish && ![_raw hasPrefix:@";"]) || (c == '\'' && _raw.length));
    if (isCompositionInput) {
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
#if TARGET_OS_IOS
            if (activeT9 && ![_raw hasPrefix:@";"] && item && item.consumed > 0 &&
                item.consumed < _raw.length && containsChineseText(item.text)) {
                if (effPrefixLen + item.text.length > MaxInlinePrefix) {
                    if (_onLimitReached) _onLimitReached();
                    return YES;
                }
                _commit = _commit.length ? [_commit stringByAppendingString:item.text] : item.text;
                NSString *rem = [rest substringFromIndex:item.consumed];
                NSString *nextRaw = (c == '\'' && (!rem.length || [rem hasSuffix:@"'"]))
                                  ? rem
                                  : [rem stringByAppendingString:characters];
                [self update:nextRaw committing:_commit];
                return YES;
            }
#endif
            BOOL fullPinyin = ![_raw hasPrefix:@";"] && item && item.consumed == _raw.length;
            NSString *fallbackRaw = _raw;
            NSString *tail = c == '\'' ? @"" : characters;
#if TARGET_OS_IOS
            if (activeT9 && ![_raw hasPrefix:@";"]) {
                fallbackRaw = [self.innerPreedit stringByReplacingOccurrencesOfString:@" " withString:@""];
                tail = c == '\'' ? @"" : [self t9AsciiFallbackForRaw:characters];
            }
#endif
            NSString *seg = [_raw hasPrefix:@";"] ? self.innerPreedit : (fullPinyin ? item.text : fallbackRaw);
            BOOL chineseSeg = fullPinyin && containsChineseText(seg);
            if (effPrefixLen + seg.length > MaxInlinePrefix) {
                if (!_commitPaused && (!chineseSeg || c == '\'')) {
                    // Flush raw/non-Chinese run (plus current key) in one insertText: with empty pending,
                    // preserving 100% of characters while keeping at most 1 host mutation per keystroke.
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
#if TARGET_OS_OSX
        if (self.vertical && (key == kVK_UpArrow || key == kVK_DownArrow)) {
            if (_commitPaused) return YES;
            if (directRows) return [self turnPage:key == kVK_UpArrow ? -1 : 1];
            if (key == kVK_UpArrow && _selection) --_selection;
            if (key == kVK_DownArrow && _selection+1 < (NSInteger)_items.count) ++_selection;
            return YES;
        }
#endif
        if ((key == kVK_UpArrow || key == kVK_DownArrow) &&
            (_expanded || directRows || (key == kVK_DownArrow && (NSInteger)_items.count > columns))) {
            if (directRows && _commitPaused) return YES;
            if (key == kVK_UpArrow) {
                NSInteger firstRow = directRows ? 0 : self.pageStart;
                if (_selection < firstRow + columns) _expanded = NO;
                else _selection -= columns;
            } else {
                BOOL move = _expanded || directRows;
                _expanded = YES;
                if (move && (_selection/columns+1)*columns < (NSInteger)_items.count)
                    _selection = MIN(_selection+columns,(NSInteger)_items.count-1);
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
#if TARGET_OS_OSX
            if (_typingOptions & QPWideASCII) _shortcut = YES;
#endif
            if (activeT9 && ![_raw hasPrefix:@";"]) {
                _commit = [self.innerPreedit stringByReplacingOccurrencesOfString:@" " withString:@""];
            } else {
                _commit = [_raw hasPrefix:@";xm"] ? [_raw substringFromIndex:3] : _raw;
            }
            [self update:@""];
            return YES;
        }
        if (c == ' ') return [self chooseCandidate:_selection];
        if (!activeT9 && c >= '1' && c <= '0'+PageSize) {
            if (c <= '0'+columns) [self chooseCandidate:_selection/columns*columns + c - '1'];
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
#if TARGET_OS_OSX
    if (mark && _englishPunctuation) {
        // Let the editor handle native punctuation unless we must finish a composition first.
        if (!_raw.length && !_inlinePrefix.length) { [self breakPhrase]; return NO; }
        mark = characters;
    }
#endif
    if (mark) {
        if (_revision) { [self finishRevision:mark]; return YES; }
        if (_parts) {
            if (_picks.count+1 == _parts.count) [self chooseCandidate:_selection];
            else {
                _commit = self.innerPreedit;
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
        NSString *fallback = (activeT9 && ![_raw hasPrefix:@";"])
            ? [self.innerPreedit stringByReplacingOccurrencesOfString:@" " withString:@""]
            : _raw;
        NSString *text = selected && selected.consumed == _raw.length ? selected.text : fallback;
        if (selected && selected.consumed == _raw.length) {
#if TARGET_OS_OSX
            if ([selected isKindOfClass:QPDirectPhrase.class]) {
                _shortcut = YES;
                [self breakPhrase];
            } else
#endif
            {
                [self confirmChoice:selected];
#if TARGET_OS_OSX
                if ((_typingOptions & QPAutoSpace) && !_terminal) text = spacedCommit(text);
#endif
            }
        }
        _commit = [text stringByAppendingString:mark];
        [self update:@""];
        if (!_contextTimer) [self scheduleContextExpiry];
        return YES;
    }
    [self breakPhrase];
    return NO;
}
@end
