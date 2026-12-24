#import "SmartRanker.h"
#include <dlfcn.h>
#define ORT_API_MANUAL_INIT
#include <onnxruntime_cxx_api.h>
#include <algorithm>
#include <array>
#include <vector>

using Id = int64_t;
using Vec = std::vector<Id>;

namespace {
struct Network {
    Ort::Env env{ORT_LOGGING_LEVEL_ERROR, "QingPin"};
    Ort::Session session{nullptr};
    Ort::MemoryInfo cpu = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);
    std::array<Id,65536> ids;
    explicit Network(NSString *path) {
        env.DisableTelemetryEvents();
        ids.fill(1);
        Ort::SessionOptions options;
        options.SetIntraOpNumThreads(2);
        options.AddConfigEntry("session.intra_op.allow_spinning","0");
        options.DisableCpuMemArena();
        session = Ort::Session(env,path.fileSystemRepresentation,options);
    }

    template<class T>
    Ort::Value tensor(T *data, size_t count, std::initializer_list<Id> shape) {
        return Ort::Value::CreateTensor<T>(cpu,data,count,shape.begin(),shape.size());
    }

    // This graph is specific to MSIME 6x256 v2. Pack the context and the
    // candidate prefix tree in one pass. A branch can see only its ancestors.
    NSArray *predict(NSArray<NSString *> *words, NSString *ctx) {
        Id batch = words.count, width = 0;
        for (NSString *w in words) width = std::max(width,Id(w.length));
        if (!batch || batch>32 || !width || width>24) return @[];
        Vec nodes{2}, parents{-1}, positions{0};
        for (NSUInteger j = ctx.length > 64 ? ctx.length - 64 : 0; j < ctx.length; j++) {
            parents.push_back(nodes.size()-1);
            positions.push_back(nodes.size());
            nodes.push_back(ids[[ctx characterAtIndex:j]]);
        }
        Id start = nodes.size();
        Vec choices(batch*width), steps(batch*width), lengths(batch);
        for (Id i=0; i<batch; i++) {
            NSString *word = words[i];
            Id parent = start - 1;
            lengths[i] = word.length;
            if (!lengths[i]) return @[];
            for (Id j=0; j<lengths[i]; j++) {
                Id token = ids[[word characterAtIndex:j]];
                choices[i*width+j] = token;
                steps[i*width+j] = parent;
                if (j+1 == lengths[i]) break;
                Id k = start;
                while (k < Id(nodes.size()) && (parents[k] != parent || nodes[k] != token)) ++k;
                if (k == Id(nodes.size())) {
                    nodes.push_back(token);
                    parents.push_back(parent);
                    positions.push_back(start+j);
                }
                parent = k;
            }
        }
        if (nodes.size()>192) return @[];
        Id n=nodes.size();
        std::unique_ptr<bool[]> mask(new bool[n*n]());
        for (Id i=0; i<n; i++)
            for (Id j=i; j>=0; j=parents[j]) mask[i*n+j]=true;

        float empty=0;
        const char *names[]={"cache_k","cache_v","cache_h","cache_z","nodes","positions",
                             "visible","candidates","steps","lengths"};
        Ort::Value feed[]={
            tensor(&empty,0,{6,4,0,64}),tensor(&empty,0,{6,4,0,64}),
            tensor(&empty,0,{0,256}),tensor(&empty,0,{0}),
            tensor(nodes.data(),n,{n}),tensor(positions.data(),n,{n}),tensor(mask.get(),n*n,{n,n}),
            tensor(choices.data(),batch*width,{batch,width}),tensor(steps.data(),batch*width,{batch,width}),
            tensor(lengths.data(),batch,{batch})};
        const char *target="scores";
        auto out=session.Run(Ort::RunOptions{nullptr},names,feed,10,&target,1);
        if (out[0].GetTensorTypeAndShapeInfo().GetElementCount() != size_t(batch)) return @[];
        const float *scores=out[0].GetTensorData<float>();
        NSMutableArray *result=[NSMutableArray array];
        for (Id i=0; i<batch; i++) {
            if (!std::isfinite(scores[i])) return @[];
            [result addObject:@(scores[i])];
        }
        return result;
    }
};
}

// Avoid a hard dependency at process startup. Keep the library loaded for
// the lifetime of the C++ API, but release the session and weights on disable.
static BOOL loadRuntime(NSString *path) {
    static const OrtApi *api;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *handle=dlopen(path.fileSystemRepresentation,RTLD_LOCAL | RTLD_NOW);
        if (!handle) return;
        auto base=reinterpret_cast<decltype(&OrtGetApiBase)>(dlsym(handle,"OrtGetApiBase"));
        if (!base) return;
        api=base()->GetApi(ORT_API_VERSION);
        if (api) Ort::InitApi(api);
    });
    return api!=nullptr;
}

@interface LocalRank : NSObject
@end

@implementation LocalRank {
    std::unique_ptr<Network> _network;
}
- (instancetype)initWithFolder:(NSString *)folder {
    if (!(self=[super init])) return nil;
    NSData *data=[NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:@"vocab.json"]];
    if (!data) return nil;
    id json=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![json isKindOfClass:NSDictionary.class]) return nil;
    NSArray *vocab=json[@"tokens"];
    if (![vocab isKindOfClass:NSArray.class] || vocab.count!=12288) return nil;
    try {
        _network=std::make_unique<Network>([folder stringByAppendingPathComponent:@"lm_step.ort"]);
        for (NSUInteger i=0; i<vocab.count; i++) {
            NSString *token=vocab[i];
            if (![token isKindOfClass:NSString.class]) return nil;
            if (token.length==1) _network->ids[[token characterAtIndex:0]]=i;
        }
    } catch (const std::exception &) { return nil; }
    return self;
}
- (NSArray<NSNumber *> *)scores:(NSArray<NSString *> *)words context:(NSString *)context {
    try { return _network->predict(words,context); }
    catch (const std::exception &) { return @[]; }
}
@end

static BOOL han(NSString *word) {
    if (!word.length || word.length>24) return NO;
    for (NSUInteger i=0; i<word.length; i++) {
        unichar c=[word characterAtIndex:i];
        if (c<0x4e00 || c>0x9fff) return NO;
    }
    return YES;
}

static NSArray *complete(NSArray<Candidate *> *list, NSUInteger length, NSUInteger limit, BOOL initials) {
    NSMutableArray *a=[NSMutableArray array];
    for (Candidate *c in list) {
        // Keep speculative splits available for manual selection, but do not
        // let them displace an exact abbreviation (e.g. 时候回复 vs 稍后回复).
        if (c.corrected || (c.composedInitials && !list.firstObject.composedInitials)) continue;
        if (c.consumed==length && han(c.text) && (!initials || c.text.length==length))
            [a addObject:c.text];
        if (a.count>=limit) break;
    }
    return a;
}

static NSUInteger bestIndex(NSArray<NSNumber *> *scores) {
    NSUInteger best=0;
    for (NSUInteger i=1; i<scores.count; ++i)
        if (scores[i].floatValue>scores[best].floatValue) best=i;
    return best;
}

// Preserve partial selections and later pages when promoting a new reading.
static NSArray<Candidate *> *placeCandidate(NSArray<Candidate *> *list, NSString *text,
                                            NSUInteger consumed, NSUInteger target) {
    Candidate *winner=nil;
    for (Candidate *item in list) {
        if ([item.text isEqual:text]) {
            if (item.consumed!=consumed || item==list[target]) return list;
            winner=item;
            break;
        }
    }
    NSMutableArray *ranked=[list mutableCopy];
    if (winner) [ranked removeObjectIdenticalTo:winner];
    else {
        winner=[Candidate new];
        winner.text=text;
        winner.consumed=consumed;
    }
    [ranked insertObject:winner atIndex:target];
    return ranked;
}

// Use the decoder's word boundary, not the longest common string: e.g. two
// homophones might also share the first character of the ambiguous word.
static NSArray<Candidate *> *rankTails(LocalRank *model, NSString *context,
                                       NSArray<Candidate *> *list) {
    Candidate *first=list.firstObject;
    NSUInteger cut=first.sentencePrefixLength;
    if (cut>=first.text.length) return list;
    NSString *prefix=[first.text substringToIndex:cut];
    NSMutableArray<Candidate *> *choices=[NSMutableArray array];
    NSMutableArray<NSString *> *tails=[NSMutableArray array];
    for (Candidate *item in list) {
        if (item.sentencePrefixLength!=cut || item.consumed!=first.consumed ||
            ![item.text hasPrefix:prefix] || item.text.length!=first.text.length) continue;
        NSString *tail=[item.text substringFromIndex:cut];
        if (!han(tail)) continue;
        [choices addObject:item];
        [tails addObject:tail];
    }
    if (choices.count<2 || choices.firstObject!=first) return list;
    NSArray<NSNumber *> *scores=[model scores:tails context:[context stringByAppendingString:prefix]];
    if (scores.count!=choices.count) return list;
    NSUInteger best=bestIndex(scores);
    if (!best || scores[best].doubleValue-scores[0].doubleValue<0.2) return list;
    NSMutableArray *ranked=[list mutableCopy];
    [ranked removeObjectIdenticalTo:choices[best]];
    [ranked insertObject:choices[best] atIndex:0];
    return ranked;
}

// Compare complete readings in one batch, including alternatives that
// change earlier words or cross the last boundary of the cheapest path.
static NSArray<Candidate *> *rankSentences(Engine *engine, LocalRank *model, NSString *context,
                                           NSString *key, NSArray<Candidate *> *list) {
    Candidate *first=list.firstObject;
    NSUInteger length=first.text.length;
    if (length<3) return rankTails(model,context,list);
    NSMutableOrderedSet<NSString *> *pool=[NSMutableOrderedSet orderedSetWithObject:first.text];
    for (Candidate *c in list) {
        if (c.sentencePrefixLength==first.sentencePrefixLength && c.consumed==key.length &&
            c.text.length==length && han(c.text)) [pool addObject:c.text];
    }
    NSUInteger tailCount=pool.count;
    NSUInteger budget=191-MIN(context.length,64u);
    NSMutableDictionary<NSString *,NSNumber *> *costs=[NSMutableDictionary dictionary];
    for (NSString *s in [engine sentenceAlternatives:key excessCosts:costs]) {
        if (pool.count>=MIN(24u,budget/(length-1))) break;
        if (s.length==length && han(s)) [pool addObject:s];
    }
    if (pool.count==tailCount) return rankTails(model,context,list);
    NSArray<NSNumber *> *scores=[model scores:pool.array context:context];
    if (scores.count!=pool.count) return list;
    NSUInteger best=bestIndex(scores);
    double lead=(scores[best].doubleValue-scores[0].doubleValue)*length;
    // A text-only model can replace a reliable phrase with unrelated
    // homophones. Charge the winning path for losing dictionary evidence.
    double margin=best<tailCount ? 0.2*(length-first.sentencePrefixLength) : 0.8;
    if (best>=tailCount && !context.length) {
        double excess=costs[pool[best]].doubleValue;
        if (excess>180) margin+=MIN(3.0,excess*0.010);
    }
    if (best<tailCount && length-first.sentencePrefixLength==1 &&
        [@"吗呢吧啊嘛" containsString:[first.text substringFromIndex:length-1]])
        margin=2.0;
    BOOL promote=best && lead>=margin;
    if (promote) list=placeCandidate(list,pool[best],key.length,0);

    // Surface up to two other segmentations from the same inference.
    // Preserve both the promoted result and the original first choice.
    NSUInteger slot=promote ? 2 : 1;
    NSUInteger next=NSNotFound, runnerUp=NSNotFound;
    for (NSUInteger i=tailCount; i<pool.count; ++i) {
        if ((promote && i==best) || (scores[best].doubleValue-scores[i].doubleValue)*length>5.0) continue;
        BOOL shown=NO;
        for (Candidate *item in list) {
            if ([item.text isEqual:pool[i]]) { shown=YES; break; }
        }
        if (shown) continue;
        if (next==NSNotFound || scores[i].doubleValue>scores[next].doubleValue) {
            runnerUp=next;
            next=i;
        } else if (runnerUp==NSNotFound || scores[i].doubleValue>scores[runnerUp].doubleValue) {
            runnerUp=i;
        }
    }
    if (next==NSNotFound) return list;
    NSMutableArray *ranked=[list mutableCopy];
    for (NSUInteger index : {next,runnerUp}) {
        if (index==NSNotFound) break;
        Candidate *item=[Candidate new];
        item.text=pool[index];
        item.consumed=key.length;
        [ranked insertObject:item atIndex:MIN(slot,ranked.count)];
        ++slot;
    }
    return ranked;
}

static NSArray<Candidate *> *rerank(Engine *engine, LocalRank *model, NSString *context,
                                    NSString *key, NSArray<Candidate *> *list) {
    // In context, compare a two-character compound as a whole. Ranking
    // only its second character locks in a possibly incorrect first one.
    if (list.firstObject.sentencePrefixLength && !(context.length && list.firstObject.text.length==2))
        return rankSentences(engine,model,context,key,list);
    NSString *first=list.firstObject.text;
    NSMutableOrderedSet<NSString *> *pool=[NSMutableOrderedSet orderedSetWithArray:complete(list,key.length,16,NO)];
    if (pool.count<2 || ![pool.firstObject isEqual:first]) return list;
    // Existing segmentation only offers alternatives at the last segment.
    // On short initials also try different words for the earlier segment.
    BOOL sameHead = pool.count>=2 && first.length==key.length && key.length>=4 && key.length<=8;
    if (sameHead) {
        NSString *head=[first substringToIndex:2];
        for (NSString *word in pool)
            if (word.length!=key.length || ![word hasPrefix:head]) { sameHead=NO; break; }
    }
    if (sameHead && (context.length || list.firstObject.composedInitials) &&
        [key rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"aeiou"]].location==NSNotFound) {
        // Reuse a strong leading phrase when exploring the final four initials.
        if (key.length>=6) {
            NSUInteger cut=key.length-4;
            NSString *prefix=[first substringToIndex:cut];
            NSArray *heads=complete([engine lookup:[key substringToIndex:cut]],cut,3,YES);
            if ([heads containsObject:prefix]) {
                NSArray *mid=complete([engine lookup:[key substringWithRange:NSMakeRange(cut,2)]],2,5,YES);
                NSArray *tail=complete([engine lookup:[key substringFromIndex:cut+2]],2,2,YES);
                for (NSString *m in mid) for (NSString *t in tail)
                    [pool addObject:[NSString stringWithFormat:@"%@%@%@",prefix,m,t]];
            }
        }
        for (NSUInteger i=2; i<=key.length-2 && pool.count<32; i++) {
            NSArray *lhs=complete([engine lookup:[key substringToIndex:i]],i,5,YES);
            if (!lhs.count) continue;
            NSArray *rhs=complete([engine lookup:[key substringFromIndex:i]],key.length-i,3,YES);
            for (NSString *l in lhs) for (NSString *r in rhs)
                if (pool.count<32) [pool addObject:[l stringByAppendingString:r]];
        }
    }
    if (!context.length && !sameHead) return list;
    NSArray<NSNumber *> *scores=[model scores:pool.array context:context];
    if (scores.count!=pool.count) return list;
    NSUInteger best=bestIndex(scores);
    if (!best) return list;

    double lead=scores[best].doubleValue-scores[0].doubleValue;
    BOOL promote=context.length ? lead>=0.2 : (list.firstObject.composedInitials && lead>=0.6);
    NSUInteger target=promote ? 0 : 1;
    return placeCandidate(list,pool[best],key.length,target);
}

@interface SmartRanker ()
@property(atomic, readwrite) BOOL ready;
@end

@implementation SmartRanker {
    NSString *_resources, *_runtime;
    dispatch_queue_t _queue;
    dispatch_semaphore_t _gate;
    BOOL _started;
    dispatch_source_t _idle;
    // Worker queue only, including teardown.
    LocalRank *_model;
    Engine *_fragments;
}
- (instancetype)initWithContents:(NSString *)contents {
    if (!(self=[super init])) return nil;
    if (@available(macOS 13.4,*)) {
        _runtime=[contents stringByAppendingPathComponent:@"Frameworks/libonnxruntime.dylib"];
        _resources=[contents stringByAppendingPathComponent:@"Resources"];
        if (![NSFileManager.defaultManager fileExistsAtPath:_runtime]) return nil;
        _queue=dispatch_queue_create("local.inputmethod.QingPin.rank",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_USER_INITIATED,0));
        _gate=dispatch_semaphore_create(1);
        return self;
    }
    return nil;
}
- (void)setEnabled:(BOOL)enabled {
    if (_enabled==enabled) return;
    _enabled=enabled;
    _generation++;
    if (!enabled) [self unload];
}
- (void)unload {
    if (!_started) return;
    _started=NO;
    self.ready=NO;
    dispatch_source_cancel(_idle);
    _idle=nil;
    dispatch_async(_queue,^{
        self->_model=nil;
        self->_fragments=nil;
        self.ready=NO;
    });
}
- (void)resetIdleTimer {
    dispatch_source_set_timer(_idle,dispatch_time(DISPATCH_TIME_NOW,90*NSEC_PER_SEC),
                              DISPATCH_TIME_FOREVER,NSEC_PER_SEC);
}
- (void)warmUp {
    if (!_enabled || _started) return;
    _started=YES;
    _idle=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,dispatch_get_main_queue());
    __weak SmartRanker *weakSelf=self;
    dispatch_source_set_event_handler(_idle,^{ [weakSelf unload]; });
    [self resetIdleTimer];
    dispatch_resume(_idle);
    dispatch_async(_queue,^{ @autoreleasepool {
        if (!loadRuntime(self->_runtime)) return;
        NSString *folder=[self->_resources stringByAppendingPathComponent:@"Smart"];
        self->_model=[[LocalRank alloc] initWithFolder:folder];
        if (!self->_model) return;
        self->_fragments=[[Engine alloc] initWithPath:[self->_resources stringByAppendingPathComponent:@"words.bin"]];
        self->_fragments.disableEnglish=YES;
        self->_fragments.disableCorrections=YES;
        self.ready=YES;
    }});
}
- (dispatch_time_t)rankingDeadline {
    return dispatch_time(DISPATCH_TIME_NOW,6*NSEC_PER_MSEC);
}
- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items input:(NSString *)key context:(NSString *)context {
    if (!_enabled || !key.length) return items;
    if (_started) [self resetIdleTimer];
    else [self warmUp];
    if (!items.firstObject.sentencePrefixLength) {
        if (key.length>24 || (!context.length && (key.length<4 || key.length>8))) return items;
    }
    if (!self.ready || items.count<2 || key.length>MaxInput ||
        items.firstObject.consumed!=key.length || !han(items.firstObject.text) ||
        [key rangeOfCharacterFromSet:NSCharacterSet.lowercaseLetterCharacterSet.invertedSet].location!=NSNotFound)
        return items;
    // Only one outstanding lookup, even when an earlier one missed its deadline.
    if (dispatch_semaphore_wait(_gate,DISPATCH_TIME_NOW)) return items;
    dispatch_time_t deadline=[self rankingDeadline];
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    __block NSArray *result=nil;
    dispatch_async(_queue,^{ @autoreleasepool {
        result=rerank(self->_fragments,self->_model,context,key,items);
        dispatch_semaphore_signal(self->_gate);
        dispatch_semaphore_signal(done);
    }});
    if (dispatch_semaphore_wait(done,deadline)) return items;
    return result ?: items;
}
@end
