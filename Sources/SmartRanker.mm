#import "SmartRanker.h"
#include "CandidateTree.hpp"
#ifdef QP_NATIVE_ONLY
#import "NativeRanker.hpp"
@compatibility_alias LocalRank QPNativeRank;
#else
#include <dlfcn.h>
#define ORT_API_MANUAL_INIT
#include <onnxruntime_cxx_api.h>
#include <algorithm>
#include <array>
#include <vector>
#include <cmath>

using Id = int64_t;
using Vec = std::vector<Id>;

namespace {
struct Network {
    Ort::Env env{ORT_LOGGING_LEVEL_ERROR, "QingPin"};
    Ort::Session session{nullptr};
    Ort::MemoryInfo cpu = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);
    std::array<Id,65536> ids;
    const bool independent;
    explicit Network(NSString *path, bool standalone=false) : independent(standalone) {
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

    // Both graphs score the context and candidate tree in one pass.
    // Each branch can see its ancestors but never a sibling's text.
    NSArray *predict(NSArray<NSString *> *words, NSString *ctx) {
        CandidateTree tree;
        if (!tree.pack(words,ctx,independent ? 20 : 64,ids)) return @[];
        auto &[nodes,parents,positions,choices,steps,lengths,batch,width]=tree;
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
        // Only the older graph has cache inputs. The standalone model is stateless.
        size_t offset=independent ? 4 : 0;
        auto out=session.Run(Ort::RunOptions{nullptr},names+offset,feed+offset,10-offset,&target,1);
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
#include "CompactRanker.hpp"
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
- (instancetype)initWithFolder:(NSString *)folder compact:(NSString *)compact;
@property(nonatomic, readonly) BOOL hasCompact;
@end

@implementation LocalRank {
    std::unique_ptr<Network> _network;
    std::unique_ptr<CompactRanker> _compact;
}
- (instancetype)initWithFolder:(NSString *)folder {
    return [self initWithFolder:folder compact:[folder stringByAppendingPathComponent:@"Compact"]];
}
- (BOOL)hasCompact { return _compact!=nullptr; }
- (instancetype)initWithFolder:(NSString *)folder compact:(NSString *)compact {
    if (!(self=[super init])) return nil;
    NSData *data=[NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:@"vocab.json"]];
    if (!data) return nil;
    id json=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![json isKindOfClass:NSDictionary.class]) return nil;
    NSArray *vocab=json[@"tokens"];
    if (![vocab isKindOfClass:NSArray.class] || vocab.count!=12288) return nil;
    NSData *metadata=[NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:@"model.json"]];
    id config=metadata ? [NSJSONSerialization JSONObjectWithData:metadata options:0 error:nil] : nil;
    if (metadata && ![config isKindOfClass:NSDictionary.class]) return nil;
    BOOL standalone=[config[@"format"] isEqual:@"qingpin-causal-v1"];
    if (config[@"format"] && !standalone) return nil;
    if (standalone && (![config[@"context_chars"] isEqual:@20] ||
                       ![config[@"version"] isEqual:@1] || ![vocab[2] isEqual:@"<bos>"])) return nil;
    NSString *graph=standalone ? @"lm.onnx" : @"lm_step.ort";
    try {
        _network=std::make_unique<Network>([folder stringByAppendingPathComponent:graph],standalone);
        if (_network->session.GetInputCount()!=(standalone ? 6u : 10u) || !_network->session.GetOutputCount()) return nil;
        for (NSUInteger i=0; i<vocab.count; i++) {
            NSString *token=vocab[i];
            if (![token isKindOfClass:NSString.class]) return nil;
            if (token.length==1) _network->ids[[token characterAtIndex:0]]=i;
        }
    } catch (const std::exception &) { return nil; }
    if (!standalone && compact && [[NSFileManager defaultManager] fileExistsAtPath:[compact stringByAppendingPathComponent:@"small.json"]]) {
        try { _compact=std::make_unique<CompactRanker>(compact); }
        catch (const std::exception &) { _compact.reset(); }
    }
    return self;
}
- (NSArray<NSNumber *> *)scores:(NSArray<NSString *> *)words context:(NSString *)context {
    try { return _compact ? _compact->combined(_network.get(),words,context) : _network->predict(words,context); }
    catch (const std::exception &) { return @[]; }
}
@end

#endif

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
    if (target>list.count) return list;
    Candidate *winner=nil;
    for (Candidate *item in list) {
        if ([item.text isEqual:text]) {
            if (item.consumed!=consumed || target>=list.count || item==list[target]) return list;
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

struct ExtraReading {
    NSString *text=nil;
    bool promote=false;
    NSArray<Candidate *> *apply(NSArray<Candidate *> *list, NSUInteger consumed) const {
        Candidate *first=list.firstObject;
        if (!text || !first || first.personalName || first.corrected || first.customWord ||
            [first.text isEqual:text]) return list;
        NSUInteger slot=promote ? 0 : 1;
        while (slot<list.count && list[slot].personalName) ++slot;
        return placeCandidate(list,text,consumed,slot);
    }
};

#ifdef QP_NATIVE_ONLY
#include "ReadingSearch.hpp"
#include "VariantRanker.hpp"
#endif

static NSArray<NSNumber *> *scoreReadings(Engine *engine, LocalRank *model, NSString *context,
                                          NSString *key, Candidate *first, NSArray<NSString *> *words,
                                          ExtraReading &extra) {
#ifdef QP_NATIVE_ONLY
    try {
        NSArray *scores=qp_readings::extend(engine,model,context,key,first,words,extra);
        if (scores) return scores;
    } catch (const std::exception &) { return @[]; }
    if (words.count>1 && model.network && model.network->joint) {
        BOOL hasVowel=[key rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"aeiouv"]].location!=NSNotFound;
        if (hasVowel) {
            NSArray<NSNumber *> *raw=[model scores:words context:context key:key includeEos:YES];
            if (raw.count!=words.count) return @[];
            NSMutableArray<NSNumber *> *normed=[NSMutableArray arrayWithCapacity:raw.count];
            for (NSUInteger i=0; i<raw.count; ++i) {
                NSUInteger wl=MAX((NSUInteger)1, words[i].length);
                double seqSum=raw[i].doubleValue*std::pow(double(wl+1), qp_native::eosLengthAlpha);
                [normed addObject:@(seqSum/double(wl))];
            }
            return normed;
        }
    }
    if (words.count>1 && model.network && !model.network->joint && qp_native::v1EosBeta() > 0.0)
        return [model scores:words context:context key:nil includeEos:YES];
#else
    (void)engine; (void)key; (void)first; (void)extra;
#endif
    return words.count>1 ? [model scores:words context:context] : @[];
}

// Use the decoder's word boundary, not the longest common string: e.g. two
// homophones might also share the first character of the ambiguous word.
static NSArray<Candidate *> *rankTails(LocalRank *model, NSString *context,
                                       NSString *key, NSArray<Candidate *> *list) {
    Candidate *first=list.firstObject;
    NSUInteger cut=first.sentencePrefixLength;
    if (cut>=first.text.length) return list;
    if (!context.length && cut==1 && first.text.length==2) {
        for (Candidate *item in list) {
            if (item.sentencePrefixLength || item.consumed!=first.consumed ||
                item.corrected || item.personalName || item.composedInitials ||
                item.text.length!=2 || !han(item.text)) continue;
            cut=0;
            break;
        }
    }
    NSString *prefix=[first.text substringToIndex:cut];
    NSMutableArray<Candidate *> *choices=[NSMutableArray array];
    NSMutableArray<NSString *> *tails=[NSMutableArray array];
    NSMutableArray<NSString *> *fullWords=[NSMutableArray array];
    for (Candidate *item in list) {
        if (cut && (item.sentencePrefixLength!=cut || ![item.text hasPrefix:prefix])) continue;
        if (!cut && (item.corrected || item.personalName || item.composedInitials)) continue;
        if (item.consumed!=first.consumed || item.text.length!=first.text.length) continue;
        NSString *tail=[item.text substringFromIndex:cut];
        if (!han(tail)) continue;
        [choices addObject:item];
        [tails addObject:tail];
        [fullWords addObject:item.text];
        if (choices.count>=16) break;
    }
    if (choices.count<2 || choices.firstObject!=first) return list;
#ifdef QP_NATIVE_ONLY
    if (model.network && model.network->joint && (context.length > 0 || first.text.length >= 7)) {
        NSArray<NSNumber *> *scores=[model scores:fullWords context:context key:key includeEos:YES];
        if (scores.count!=choices.count) return list;
        NSUInteger best=bestIndex(scores);
        double lead=(scores[best].doubleValue-scores[0].doubleValue)*std::pow(double(first.text.length+1),0.15);
        if (!best || lead<0.30) return list;
        NSMutableArray *ranked=[list mutableCopy];
        [ranked removeObjectIdenticalTo:choices[best]];
        [ranked insertObject:choices[best] atIndex:0];
        return ranked;
    }
#endif
    (void)key;
#ifdef QP_NATIVE_ONLY
    const BOOL v1UseEos = model.network && !model.network->joint && qp_native::v1EosBeta() > 0.0 &&
                          (context.length > 0 || first.text.length >= 7);
    NSArray<NSNumber *> *scores=[model scores:tails context:[context stringByAppendingString:prefix] key:nil includeEos:v1UseEos];
#else
    NSArray<NSNumber *> *scores=[model scores:tails context:[context stringByAppendingString:prefix]];
#endif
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
    if (length<3) return rankTails(model,context,key,list);
    BOOL isJoint=NO;
#ifdef QP_NATIVE_ONLY
    isJoint=model.network && model.network->joint;
#endif
    NSMutableOrderedSet<NSString *> *pool=[NSMutableOrderedSet orderedSetWithObject:first.text];
    // Bound attention work on long sentences even when the graph can fit more.
    const NSUInteger maxPool = 28;
    const NSUInteger baseBudget = 144;
    NSUInteger budget=(baseBudget-MIN(context.length,64u)/2)-MIN(length-1, baseBudget/2);
    // The network only stores a shared prefix once. Charge each additional
    // branch for new nodes, excluding the last token, which is only scored.
    auto addReading = [&](NSString *s, NSUInteger shared, BOOL allowOneShorter) {
        if (pool.count>=maxPool || !han(s) || [pool containsObject:s]) return;
        if (s.length!=length && !(allowOneShorter && length>=5 && s.length+1==length)) return;
        for (NSString *prior in pool) {
            NSUInteger lim=MIN(s.length, prior.length);
            if (shared+1>=lim) break;
            NSUInteger i=0;
            while (i+1<lim && [s characterAtIndex:i]==[prior characterAtIndex:i]) ++i;
            shared=MAX(shared,i);
        }
        NSUInteger extra=(s.length>shared+1) ? (s.length-1-shared) : 0;
        if (extra>budget) return;
        budget-=extra;
        [pool addObject:s];
    };
    for (Candidate *c in list)
        if (c.sentencePrefixLength==first.sentencePrefixLength && c.consumed==key.length)
            addReading(c.text,first.sentencePrefixLength,NO);
    NSUInteger tailCount=pool.count;
    NSMutableDictionary<NSString *,NSNumber *> *costs=[NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *shortWholeSet=[NSMutableSet set];
    // Compare newly available whole words in the same bounded scoring pass.
    for (Candidate *c in list) {
        if ((c.personalName || c.shortFullWord || !c.sentencePrefixLength) && !c.corrected &&
            c.consumed==key.length && length>=3) {
            if (c.shortFullWord || !c.sentencePrefixLength) [shortWholeSet addObject:c.text];
            if (c.personalName || c.shortFullWord || !first.sentencePrefixLength)
                addReading(c.text,0,!context.length && c.shortFullWord && length>=5);
        }
    }
    for (NSString *s in [engine sentenceAlternatives:key excessCosts:costs])
        addReading(s,0,!context.length && length>=5);
    if (pool.count<=tailCount && (!model.pairs || length<=4)) return rankTails(model,context,key,list);
    ExtraReading extra;
    NSArray<NSNumber *> *scores=scoreReadings(engine,model,context,key,first,pool.array,extra);
    if (scores.count!=pool.count) return pool.count<=tailCount ? rankTails(model,context,key,list) : list;
    NSUInteger best=bestIndex(scores);
    double lead=(scores[best].doubleValue-scores[0].doubleValue)*length;
    // A text-only model can replace a reliable phrase with unrelated
    // homophones. Charge the winning path for losing dictionary evidence.
    double margin=best<tailCount ? 0.2*(length-first.sentencePrefixLength) : 1.0;
    if (!context.length && length<=4) {
        if (!first.sentencePrefixLength) {
            margin = 0.85;
        } else if (best>=tailCount && [shortWholeSet containsObject:pool[best]]) {
            margin = 0.20;
        }
    }
    if (best>=tailCount && !context.length) {
        double excess=costs[pool[best]].doubleValue;
        if (excess>180) margin+=MIN(3.0,excess*0.010);
    }
    if (length-first.sentencePrefixLength==1 && pool[best].length>0 &&
        [@"吗呢吧啊嘛" containsString:[first.text substringFromIndex:length-1]] &&
        [first.text characterAtIndex:length-1]!=[pool[best] characterAtIndex:pool[best].length-1])
        margin=MAX(margin,2.0);
    BOOL promote=best && lead>=margin;
    // Preserve the final dictionary compound when an unfamiliar phrase
    // would change only its last character to a speculative split.
    const BOOL usedJointSentence = isJoint && (context.length > 0 || length >= 7);
    if (promote && !context.length && best>=tailCount && length-first.sentencePrefixLength>=2 &&
        pool[best].length==length &&
        scores[best].doubleValue < (usedJointSentence ? -2.2 : -6.0) &&
        [pool[best] hasPrefix:[first.text substringToIndex:length-1]]) {
        BOOL known=NO;
        for (Candidate *item in list) {
            if (!item.corrected && item.consumed==key.length && [item.text isEqual:pool[best]]) {
                known=YES;
                break;
            }
        }
        if (!known) {
            double rivals=0.;
            for (NSUInteger i=0; i<scores.count; ++i) {
                if (i==best) continue;
                rivals+=std::exp((scores[i].doubleValue-scores[best].doubleValue)*length);
                if (rivals>0.5) { promote=NO; break; }
            }
        }
    }
    if (promote && !context.length && best<tailCount && length-first.sentencePrefixLength>=2 &&
        scores[best].doubleValue < -6.8) {
        double rivals=0.;
        for (NSUInteger i=0; i<scores.count; ++i) {
            if (i==best) continue;
            rivals+=std::exp((scores[i].doubleValue-scores[best].doubleValue)*length);
            if (rivals>0.5) { promote=NO; break; }
        }
    }
    if (promote) list=placeCandidate(list,pool[best],key.length,0);

    // Surface up to three other segmentations from the same inference.
    // Preserve both the promoted result and the original first choice.
    NSUInteger slot=promote ? 2 : 1;
    while (slot<list.count && list[slot].personalName) ++slot;
    NSMutableArray *ranked=[list mutableCopy];
    for (int added=0; added<3; ++added) {
        NSUInteger index=NSNotFound;
        for (NSUInteger i=tailCount; i<pool.count; ++i) {
            if ((scores[best].doubleValue-scores[i].doubleValue)*length>6.0 ||
                (index!=NSNotFound && scores[i].doubleValue<=scores[index].doubleValue)) continue;
            BOOL shown=NO;
            for (Candidate *item in ranked) {
                if ([item.text isEqual:pool[i]]) { shown=YES; break; }
            }
            if (!shown) index=i;
        }
        if (index==NSNotFound) break;
        Candidate *item=[Candidate new];
        item.text=pool[index];
        item.consumed=key.length;
        [ranked insertObject:item atIndex:MIN(slot,ranked.count)];
        ++slot;
    }
    return extra.apply(ranked,key.length);
}

#ifdef QP_NATIVE_ONLY
static int phoneticTwoCharEditCount(const qp_variant::Channel *channel, NSString *key, NSString *word) {
    if (!channel || !key || !word || word.length != 2) return 0;
    const std::string raw = key.UTF8String;
    const size_t n = raw.size();
    if (n < 3 || n > 12) return 0;
    const auto &index = channel->index;
    std::vector<std::string> oneEdits;
    oneEdits.reserve(12);
    auto addIfValid = [&](const std::string &cand, bool collect) {
        if (cand.size() < 2 || cand.size() > 14 || cand == raw) return false;
        if (index.canParse(cand.c_str(), cand.size()) && index.matches(word, cand, false)) return true;
        if (collect) oneEdits.push_back(cand);
        return false;
    };
    for (size_t i = 0; i < n; ++i) {
        if (qp_variant::isPhoneticInsertOrDelete(raw.c_str(), n, i, raw[i], false)) {
            if (addIfValid(raw.substr(0, i) + raw.substr(i + 1), true)) return 1;
        }
        char alt = 0;
        if (raw[i] == 'n') alt = 'l';
        else if (raw[i] == 'l') alt = 'n';
        else if (raw[i] == 'f') alt = 'h';
        else if (raw[i] == 'h') alt = 'f';
        else if (raw[i] == 'r') alt = 'l';
        if (alt) {
            std::string s = raw;
            s[i] = alt;
            if (addIfValid(s, true)) return 1;
            if (raw[i] == 'l') { s[i] = 'r'; if (addIfValid(s, true)) return 1; }
        }
    }
    for (size_t i = 0; i <= n; ++i) {
        for (char c : {'h', 'g'}) {
            if (qp_variant::isPhoneticInsertOrDelete(raw.c_str(), n, i, c, true)) {
                if (addIfValid(raw.substr(0, i) + c + raw.substr(i), true)) return 1;
            }
        }
    }
    for (const auto &s1 : oneEdits) {
        const size_t m = s1.size();
        for (size_t i = 0; i < m; ++i) {
            if (qp_variant::isPhoneticInsertOrDelete(s1.c_str(), m, i, s1[i], false)) {
                if (addIfValid(s1.substr(0, i) + s1.substr(i + 1), false)) return 2;
            }
        }
        for (size_t i = 0; i <= m; ++i) {
            for (char c : {'h', 'g'}) {
                if (qp_variant::isPhoneticInsertOrDelete(s1.c_str(), m, i, c, true)) {
                    if (addIfValid(s1.substr(0, i) + c + s1.substr(i), false)) return 2;
                }
            }
        }
    }
    return 0;
}
#endif

static NSArray<Candidate *> *rankTwoCharUncontextualized(Engine *engine, LocalRank *model,
                                                          NSString *key, NSArray<Candidate *> *list
#ifdef QP_NATIVE_ONLY
                                                          , const qp_variant::Channel *channel
#endif
                                                          ) {
#ifdef QP_NATIVE_ONLY
    if (!engine || !model.network || !model.network->modern || key.length < 3 || key.length > 12) return list;
    Candidate *first = list.firstObject;
    if (!first || first.consumed != key.length || first.text.length != 2 ||
        first.personalName || first.composedInitials || first.customWord || first.modelName || !han(first.text))
        return list;

    NSMutableDictionary<NSString *, NSNumber *> *costMap = [NSMutableDictionary dictionaryWithCapacity:12];
    const int viterbiCost = [engine twoCharDirectCosts:key into:costMap];
    if (viterbiCost == INT_MAX) return list;

    NSMutableArray<Candidate *> *litChoices = [NSMutableArray arrayWithCapacity:10];
    NSMutableArray<NSString *> *words = [NSMutableArray arrayWithCapacity:11];
    if (first.corrected) [words addObject:first.text];
    for (Candidate *item in list) {
        if (item.corrected || item.personalName || item.composedInitials || item.customWord ||
            item.consumed != key.length || item.text.length != 2 || !han(item.text))
            continue;
        if ([words containsObject:item.text]) continue;
        [litChoices addObject:item];
        [words addObject:item.text];
        if (litChoices.count >= 8) break;
    }
    if (!litChoices.count) return list;

    const BOOL firstModalTail = !first.corrected &&
        [@"吗呢吧啊嘛啦呀哇哦噢呗耶了的着过么咯" containsString:[first.text substringFromIndex:1]];
    auto candLexCost = [&](NSString *w, NSUInteger litRank) -> float {
        NSNumber *dc = costMap[w];
        if (dc) return (litRank == 0 && firstModalTail) ? std::min(dc.floatValue, float(viterbiCost)) : dc.floatValue;
        if (litRank == 0 && firstModalTail) return float(viterbiCost);
        return std::max(1060.f, float(viterbiCost)) + 35.f * float(litRank);
    };

    if (!first.corrected) {
        if (litChoices.count < 2 || litChoices.firstObject != first) return list;
        const float c0 = candLexCost(first.text, 0);
        float minOther = 1e9f;
        for (NSUInteger j = 1; j < litChoices.count; ++j)
            minOther = std::min(minOther, candLexCost(litChoices[j].text, j));
        if (!first.sentencePrefixLength && c0 <= 620.f && minOther >= c0 + 165.f) return list;
    }

    qp_native::Floats vComb, vCAvg, vEos;
    if (!model.network->scoresWithParts(words, @"", true, vComb, vCAvg, vEos) || vComb.size() != words.count)
        return list;

    const size_t litOffset = first.corrected ? 1 : 0;
    NSUInteger bestLit = 0;
    float bestFused = -1e9f, firstFused = -1e9f;
    for (NSUInteger j = 0; j < litChoices.count; ++j) {
        const size_t si = litOffset + j;
        const float cj = candLexCost(litChoices[j].text, j);
        const float fused = 0.50f * vCAvg[si] + 0.50f * vComb[si] - 0.19f * (cj / 100.0f) - 0.035f * float(j);
        if (j == 0) firstFused = fused;
        if (fused > bestFused) {
            bestFused = fused;
            bestLit = j;
        }
    }

    if (first.corrected) {
        const float corrScore = 0.50f * vCAvg[0] + 0.50f * vComb[0];
        const size_t bsi = litOffset + bestLit;
        const float litScore = 0.50f * vCAvg[bsi] + 0.50f * vComb[bsi];
        const BOOL attestedLit = costMap[litChoices[bestLit].text] != nil;
        const int phonEdits = phoneticTwoCharEditCount(channel, key, first.text);
        if (phonEdits > 0) {
            const float litMargin = (phonEdits >= 2) ? 1.85f : 0.35f;
            const float litFloor = (phonEdits >= 2) ? -6.15f : -5.65f;
            if ((attestedLit && litScore >= litFloor && litScore >= corrScore - litMargin) ||
                (litScore >= -5.00f && litScore >= corrScore + 0.05f)) {
                Candidate *winner = litChoices[bestLit];
                if (attestedLit) winner.sentencePrefixLength = 0;
                NSMutableArray *ranked = [list mutableCopy];
                [ranked removeObjectIdenticalTo:winner];
                [ranked insertObject:winner atIndex:0];
                return ranked;
            }
            return list;
        }
        NSString *litWord = litChoices[bestLit].text;
        NSArray<NSNumber *> *c1Arr = [model scores:@[[litWord substringToIndex:1]] context:@"" key:nil includeEos:NO];
        const float c1Sc = c1Arr.count ? c1Arr.firstObject.floatValue : -7.5f;
        const float c2GivenC1 = 2.0f * vCAvg[bsi] - c1Sc;
        if ((attestedLit && litScore >= -6.95f && litScore >= corrScore - 3.30f) ||
            (c2GivenC1 >= -7.85f && litScore >= corrScore - 1.55f) ||
            (litScore >= -5.40f && litScore >= corrScore - 0.95f)) {
            Candidate *winner = litChoices[bestLit];
            if (attestedLit) winner.sentencePrefixLength = 0;
            NSMutableArray *ranked = [list mutableCopy];
            [ranked removeObjectIdenticalTo:winner];
            [ranked insertObject:winner atIndex:0];
            return ranked;
        }
        return list;
    }

    const float c0 = candLexCost(first.text, 0);
    float minLead = (!first.sentencePrefixLength && c0 < 780.f) ? 0.24f : 0.18f;
    if (bestLit > 0 && [@"吗呢吧啊嘛啦呀哇哦噢呗耶么咯" containsString:[first.text substringFromIndex:1]] &&
        [litChoices[bestLit].text characterAtIndex:1] != [first.text characterAtIndex:1]) {
        minLead = std::max(minLead, 0.60f);
    }
    if (bestLit > 0 && bestFused - firstFused >= minLead) {
        Candidate *winner = litChoices[bestLit];
        if (costMap[winner.text] != nil) winner.sentencePrefixLength = 0;
        NSMutableArray *ranked = [list mutableCopy];
        [ranked removeObjectIdenticalTo:winner];
        [ranked insertObject:winner atIndex:0];
        return ranked;
    }
#else
    (void)engine; (void)model; (void)key;
#endif
    return list;
}

#if TARGET_OS_IOS
static BOOL isT9Key(NSString *key) {
    if (!key.length || key.length > MaxInput * 2) return NO;
    BOOL hasDigit = NO;
    NSUInteger count = 0;
    for (NSUInteger i = 0; i < key.length; ++i) {
        unichar ch = [key characterAtIndex:i];
        if (ch >= '2' && ch <= '9') {
            hasDigit = YES;
            if (++count > MaxInput) return NO;
        } else if (ch >= 'a' && ch <= 'z') {
            if (++count > MaxInput) return NO;
        } else if (ch != '\'') {
            return NO;
        }
    }
    return hasDigit;
}

static NSArray<Candidate *> *rerankT9(LocalRank *model, NSString *context,
                                      NSString *key, NSArray<Candidate *> *list, BOOL *strong) {
    if (strong) *strong = NO;
    if (list.count < 2) return list;
    const BOOL topIsExact = !list.firstObject.composedInitials;
    NSMutableArray<Candidate *> *pooled = [NSMutableArray arrayWithCapacity:14];
    NSMutableArray<NSString *> *words = [NSMutableArray arrayWithCapacity:14];
    NSUInteger budget = 112 - MIN(context.length, 64u) / 2;
    for (Candidate *c in list) {
        if (pooled.count >= 14) break;
        if (c.consumed != key.length || !han(c.text) || c.text.length < 1 || c.text.length > 24) continue;
        if (topIsExact && c.composedInitials) continue;
        NSUInteger shared = 0;
        for (NSString *prior in words) {
            NSUInteger lim = MIN(c.text.length, prior.length);
            NSUInteger i = 0;
            while (i + 1 < lim && [c.text characterAtIndex:i] == [prior characterAtIndex:i]) ++i;
            shared = MAX(shared, i);
        }
        NSUInteger extra = (c.text.length > shared + 1) ? (c.text.length - 1 - shared) : 0;
        if (pooled.count > 0 && extra > budget) continue;
        if (pooled.count > 0) budget -= extra;
        [pooled addObject:c];
        [words addObject:c.text];
    }
    if (pooled.count < 2) return list;

    NSArray<NSNumber *> *scores = nil;
#ifdef QP_NATIVE_ONLY
    const BOOL useEos = model.network && !model.network->joint && qp_native::v1EosBeta() > 0.0 &&
                        (context.length > 0 || pooled[0].text.length >= 2);
    scores = [model scores:words context:context key:nil includeEos:useEos];
#else
    scores = [model scores:words context:context];
#endif
    if (scores.count != pooled.count) return list;

    const double effLen = std::clamp<double>(pooled[0].text.length, 2.0, 10.0);
    const int baseCost = pooled[0].lexicalCost;
    const double lexWeight = context.length > 0 ? 0.0004 : 0.0085;
    const BOOL protectShortTop = (!context.length && pooled[0].text.length <= 2 && !pooled[0].composedInitials);

    std::vector<std::pair<double, NSUInteger>> order;
    order.reserve(pooled.count);
    double top0Score = 0.0;
    for (NSUInteger i = 0; i < pooled.count; ++i) {
        double lexExcess = std::max(0.0, (double)(pooled[i].lexicalCost - baseCost));
        double abbrPen = (pooled[i].composedInitials && !pooled[0].composedInitials) ? 1.35 : 0.0;
        double val = scores[i].doubleValue * effLen - lexExcess * lexWeight - abbrPen;
        if (i == 0) {
            if (protectShortTop) val += (baseCost <= 760 ? 0.90 : 0.48);
            top0Score = val;
        }
        order.push_back({val, i});
    }
    std::stable_sort(order.begin(), order.end(), [](const auto &a, const auto &b) {
        return a.first > b.first;
    });
    if (order[0].second == 0 && order[1].second == 1) {
        // Still apply full neural ordering to slots 1..K for the candidate bar & expanded panel.
    }
    if (strong && context.length > 0 && order[0].second != 0 && (order[0].first - top0Score) >= 1.1) {
        *strong = YES;
    }

    NSMutableSet<Candidate *> *pooledSet = [NSMutableSet setWithArray:pooled];
    NSMutableArray<Candidate *> *result = [NSMutableArray arrayWithCapacity:list.count];
    for (const auto &entry : order) {
        [result addObject:pooled[entry.second]];
    }
    for (Candidate *c in list) {
        if (![pooledSet containsObject:c]) [result addObject:c];
    }
    return result;
}
#endif

static NSArray<Candidate *> *rerank(Engine *engine, LocalRank *model, NSString *context,
                                    NSString *key, NSArray<Candidate *> *list, BOOL *strongContext
#ifdef QP_NATIVE_ONLY
                                    , const qp_variant::Channel *channel = nullptr
#endif
                                    ) {
    if (list.firstObject.customWord || list.firstObject.modelName) return list;
#ifdef QP_NATIVE_ONLY
    if (!context.length && model.network && model.network->modern &&
        list.firstObject.text.length == 2 && list.firstObject.consumed == key.length &&
        (list.firstObject.corrected || list.firstObject.sentencePrefixLength > 0) &&
        !list.firstObject.personalName && !list.firstObject.composedInitials &&
        key.length >= 3 && key.length <= 12) {
        return rankTwoCharUncontextualized(engine, model, key, list, channel);
    }
#endif
    // Use only the same recent, contiguous context as the local model.
    // Never generate a name from initials, a repair, or a partial match.
    if (context.length && !list.firstObject.corrected) {
        for (NSString *cue in @[@"我叫",@"名叫",@"名字是",@"姓名是",@"联系人是",@"收件人是",@"负责人是"]) {
            if (![context hasSuffix:cue]) continue;
            for (Candidate *item in list)
                if (item.personalName && !item.corrected && item.consumed==key.length)
                    return placeCandidate(list,item.text,key.length,0);
            break;
        }
        for (NSString *cue in @[@"前往",@"飞往",@"开往",@"住在",@"来自",@"出差到",@"目的地是",@"抵达",@"搬到",@"定居在"]) {
            if (![context hasSuffix:cue]) continue;
            NSString *place=[engine placeForInput:key];
            if (place) return placeCandidate(list,place,key.length,0);
            break;
        }
    }
    if (context.length && !list.firstObject.personalName) {
        // A continuation from a known phrase must still have a
        // complete literal match in the current composition.
        NSString *continuation=[engine continuationForInput:key context:context];
        if (continuation) for (Candidate *item in list) {
            if (!item.corrected && item.consumed==key.length && [item.text isEqual:continuation])
                return placeCandidate(list,continuation,key.length,0);
        }
    }
    if (!context.length && list.firstObject.personalName && list.firstObject.text.length>=3) return list;
    // In context, compare a two-character compound as a whole. Ranking
    // only its second character locks in a possibly incorrect first one.
    if (list.firstObject.sentencePrefixLength && !(context.length && list.firstObject.text.length==2))
        return rankSentences(engine,model,context,key,list);
    if (!context.length && !list.firstObject.corrected && !list.firstObject.composedInitials &&
        (list.firstObject.text.length==3 || list.firstObject.text.length==4) &&
        [key rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"aeiouv"]].location!=NSNotFound) {
        BOOL hasHomophone=NO;
        for (NSUInteger i=1; i<list.count; ++i) {
            Candidate *c=list[i];
            if (!c.corrected && !c.personalName && !c.composedInitials && c.consumed==key.length &&
                c.text.length==list.firstObject.text.length && (!c.sentencePrefixLength || c.shortFullWord)) {
                hasHomophone=YES;
                break;
            }
        }
        if (hasHomophone) {
            NSArray<NSString *> *syls=[engine syllables:key];
            BOOL fullSyls=(syls.count>=list.firstObject.text.length);
            for (NSString *sy in syls) {
                if (sy.length==1 && ![sy isEqual:@"a"] && ![sy isEqual:@"e"] && ![sy isEqual:@"o"]) {
                    fullSyls=NO;
                    break;
                }
            }
            if (fullSyls) return rankSentences(engine,model,context,key,list);
        }
    }
    NSString *first=list.firstObject.text;
    NSMutableOrderedSet<NSString *> *pool=[NSMutableOrderedSet orderedSetWithArray:complete(list,key.length,16,NO)];
    if (![pool.firstObject isEqual:first] || (pool.count<2 && (!context.length || first.length!=2))) return list;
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
    ExtraReading extra;
    NSArray<NSNumber *> *scores=scoreReadings(engine,model,context,key,list.firstObject,pool.array,extra);
    if (scores.count!=pool.count) return list;
    NSUInteger best=bestIndex(scores);
    // Only protect a clear choice among comparable whole words. The normal
    // promotion threshold is much lower and still allows frequency to win.
    if (context.length && scores.count>1 && !extra.promote && first.length>=2 && first.length<=6) {
        double gap=INFINITY;
        for (NSUInteger i=0; i<scores.count; ++i) {
            if (pool[i].length!=first.length) { gap=0; break; }
            if (i!=best) gap=MIN(gap,scores[best].doubleValue-scores[i].doubleValue);
        }
        *strongContext=gap>=1.0;
    }
    if (!best) return extra.apply(list,key.length);

    double lead=scores[best].doubleValue-scores[0].doubleValue;
    BOOL promote=context.length ? lead>=0.2 : (list.firstObject.composedInitials && lead>=0.6);
    NSUInteger target=promote ? 0 : 1;
    return extra.apply(placeCandidate(list,pool[best],key.length,target),key.length);
}

@interface QPRankState () {
@public
#ifdef QP_NATIVE_ONLY
    qp_native::Prefix prefix;
    std::atomic_uint64_t request;
    std::unique_ptr<qp_variant::SearchState> search;
    __weak LocalRank *owner;
#endif
}
@property(nonatomic,readwrite) BOOL strongContext;
@end
@implementation QPRankState
- (instancetype)init {
    if (!(self=[super init])) return nil;
#ifdef QP_NATIVE_ONLY
    std::atomic_init(&request,uint64_t(0));
#endif
    return self;
}
- (void)cancelPending {
#ifdef QP_NATIVE_ONLY
    ++request;
    prefix.abandoned.store(true,std::memory_order_relaxed);
#endif
}
@end

@interface SmartRanker ()
@property(atomic, readwrite) BOOL ready;
@property(atomic, readwrite) BOOL supportsVariants;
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
#ifdef QP_NATIVE_ONLY
    std::unique_ptr<qp_variant::Channel> _channel;
#endif
}
- (instancetype)initWithContents:(NSString *)contents {
    if (!(self=[super init])) return nil;
    if (@available(macOS 13.4, iOS 16.4, *)) {
        NSString *sub=[contents stringByAppendingPathComponent:@"Resources"];
        _resources=[NSFileManager.defaultManager fileExistsAtPath:[sub stringByAppendingPathComponent:@"Smart/lm.qpc"]] ? sub : contents;
#ifdef QP_NATIVE_ONLY
        if (![NSFileManager.defaultManager fileExistsAtPath:[_resources stringByAppendingPathComponent:@"Smart/lm.qpc"]]) return nil;
#else
        _runtime=[contents stringByAppendingPathComponent:@"Frameworks/libonnxruntime.dylib"];
        if (![NSFileManager.defaultManager fileExistsAtPath:_runtime]) return nil;
#endif
        _queue=dispatch_queue_create("local.inputmethod.QingPin.rank",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_USER_INTERACTIVE,0));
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
    self.supportsVariants=NO;
    dispatch_source_cancel(_idle);
    _idle=nil;
    dispatch_async(_queue,^{
#ifdef QP_NATIVE_ONLY
        self->_channel.reset();
#endif
        self->_model=nil;
        self->_fragments=nil;
        self.supportsVariants=NO;
        self.ready=NO;
    });
}
- (void)shutdown {
    self.enabled=NO;
    // A previous disable or idle timeout may already have queued teardown.
    // Finish it before C++ runtime finalizers run. The worker never waits on main.
    if (_queue) dispatch_sync(_queue, ^{});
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
#ifndef QP_NATIVE_ONLY
        if (!loadRuntime(self->_runtime)) return;
#endif
        NSString *folder=[self->_resources stringByAppendingPathComponent:@"Smart"];
        self->_model=[[LocalRank alloc] initWithFolder:folder];
        if (!self->_model) return;
        self->_fragments=[[Engine alloc] initWithPath:[self->_resources stringByAppendingPathComponent:@"words.bin"]];
        self->_fragments.disableEnglish=YES;
        self->_fragments.disableCorrections=YES;
#ifdef QP_NATIVE_ONLY
        self->_channel=qp_variant::load(folder,*self->_model.network);
        self.supportsVariants=self->_channel!=nullptr && self->_fragments!=nil;
#endif
        self.ready=YES;
    }});
}
- (dispatch_time_t)rankingDeadline {
    return dispatch_time(DISPATCH_TIME_NOW,6*NSEC_PER_MSEC);
}
- (QPRankState *)newCompositionState {
    return [QPRankState new];
}
- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items input:(NSString *)key context:(NSString *)context {
    return [self rank:items input:key context:context state:nil];
}
- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items input:(NSString *)key
                       context:(NSString *)context state:(QPRankState *)state {
    [state cancelPending];
    state.strongContext=NO;
    if (!_enabled || !key.length || items.firstObject.modelName || items.firstObject.customWord) return items;
    if (_started) [self resetIdleTimer];
    else [self warmUp];
    BOOL t9 = NO;
#if TARGET_OS_IOS
    t9 = isT9Key(key);
#endif
    BOOL ordinary = NO;
    BOOL variants = NO;
#if TARGET_OS_IOS
    if (t9) {
        ordinary = items.count >= 2 && items.firstObject.consumed == key.length &&
                   han(items.firstObject.text) && (context.length > 0 || key.length >= 3);
    } else
#endif
    {
        ordinary=items.count>=2 && items.firstObject.consumed==key.length && han(items.firstObject.text);
        if (!items.firstObject.sentencePrefixLength) {
            BOOL twoCharCorrectedModern = NO;
            BOOL threeFourHomophoneModern = NO;
#ifdef QP_NATIVE_ONLY
            twoCharCorrectedModern = !context.length && items.firstObject.corrected &&
                                     items.firstObject.text.length == 2 &&
                                     !items.firstObject.personalName && !items.firstObject.composedInitials &&
                                     key.length >= 3 && key.length <= 12;
            if (!context.length && !items.firstObject.corrected && !items.firstObject.personalName &&
                !items.firstObject.composedInitials &&
                (items.firstObject.text.length == 3 || items.firstObject.text.length == 4) &&
                key.length >= 5 && key.length <= 24) {
                for (NSUInteger i = 1; i < items.count; ++i) {
                    Candidate *c = items[i];
                    if (!c.corrected && !c.personalName && !c.composedInitials && c.consumed == key.length &&
                        c.text.length == items.firstObject.text.length && (!c.sentencePrefixLength || c.shortFullWord)) {
                        threeFourHomophoneModern = YES;
                        break;
                    }
                }
            }
#endif
            // With no context, only equal-length initial sequences (or a corrected 2-char / 3-4 char homophone check)
            // reach the scorer below. A single uncontested direct word already has its lexical rank.
            if (key.length>(context.length ? 32u : 24u) || (!context.length && !twoCharCorrectedModern && !threeFourHomophoneModern &&
                (key.length<4 || key.length>8 || items.firstObject.text.length!=key.length ||
                 items.firstObject.personalName))) ordinary=NO;
        }
        BOOL interiorShortAscii = NO;
        BOOL hasCorrected16 = NO;
#ifdef QP_NATIVE_ONLY
        interiorShortAscii = items.firstObject.consumed==key.length && !items.firstObject.rawLetters &&
                             qp_variant::hasAccidentalInteriorAscii(items.firstObject.text);
        if (items.firstObject.consumed != key.length ||
            (items.firstObject.text.length > 10 && items.firstObject.text.length <= 16 && han(items.firstObject.text))) {
            for (Candidate *c in items) {
                if (c.corrected && !c.personalName && c.consumed == key.length &&
                    c.text.length > 10 && c.text.length <= 16 && han(c.text)) {
                    hasCorrected16 = YES;
                    break;
                }
            }
        }
#endif
        variants=self.supportsVariants && key.length>=3 && key.length<=(hasCorrected16 ? 48u : 42u) &&
            !items.firstObject.personalName && (items.firstObject.consumed!=key.length ||
            items.firstObject.rawLetters || interiorShortAscii ||
            ((items.firstObject.text.length<=10 || hasCorrected16) && han(items.firstObject.text)));
    }
    if (!self.ready || (!ordinary && !variants) || (!t9 && key.length>MaxInput) ||
        (!t9 && [key rangeOfCharacterFromSet:NSCharacterSet.lowercaseLetterCharacterSet.invertedSet].location!=NSNotFound))
        return items;
    // One synchronous waiter. The live panel may request the latest spelling
    // behind a cancelled lookup. All work still runs on a single serial queue.
    BOOL acquired=!dispatch_semaphore_wait(_gate,DISPATCH_TIME_NOW);
    BOOL late=(variants || t9) && state!=nil && state.lateRanking!=nil;
    if (!acquired && !late) return items;
    dispatch_time_t deadline=[self rankingDeadline];
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    struct RankResultSlot {
        NSArray<Candidate *> *baseline=nil;
        BOOL baselineStrong=NO;
        NSArray<Candidate *> *finalItems=nil;
        BOOL finalStrong=NO;
    };
    auto slot=std::make_shared<RankResultSlot>();
#ifdef QP_NATIVE_ONLY
    BOOL allowEdits=!state || !state.disableCorrections;
    void (^publish)(NSArray<Candidate *> *, BOOL) = nil;
    if (state) publish = state.lateRanking;
    const uint64_t ticket=state ? state->request.load() : 0;
    const auto expires=qp_native::Decode::Clock::now()+std::chrono::milliseconds(60);
    dispatch_semaphore_t ranked=ordinary && variants ? dispatch_semaphore_create(0) : nullptr;
#endif
    dispatch_async(_queue,^{ @autoreleasepool {
        BOOL run=ordinary;
        BOOL localStrong=NO;
#ifdef QP_NATIVE_ONLY
        auto net=self->_model.network;
        if (net && state) {
            state->prefix.abandoned.store(false,std::memory_order_relaxed);
            if (ticket!=state->request.load() || (late && qp_native::Decode::Clock::now()>expires)) {
                if (acquired) dispatch_semaphore_signal(self->_gate);
                dispatch_semaphore_signal(done);
                return;
            }
            if (state->owner!=self->_model) {
                state->owner=self->_model;
                state->prefix.count=0;
                state->search.reset();
            }
            net->prefix=&state->prefix;
            if (state->prefix.abandoned.load(std::memory_order_relaxed)) run=NO;
        }
#endif
#ifdef QP_NATIVE_ONLY
#if TARGET_OS_IOS
        NSArray<Candidate *> *localResult = !run ? items
            : (t9 ? rerankT9(self->_model,context,key,items,&localStrong)
                  : rerank(self->_fragments,self->_model,context,key,items,&localStrong,self->_channel.get()));
#else
        NSArray<Candidate *> *localResult = !run ? items
            : rerank(self->_fragments,self->_model,context,key,items,&localStrong,self->_channel.get());
#endif
#else
#if TARGET_OS_IOS
        NSArray<Candidate *> *localResult = !run ? items
            : (t9 ? rerankT9(self->_model,context,key,items,&localStrong)
                  : rerank(self->_fragments,self->_model,context,key,items,&localStrong));
#else
        NSArray<Candidate *> *localResult = !run ? items
            : rerank(self->_fragments,self->_model,context,key,items,&localStrong);
#endif
#endif
#ifdef QP_NATIVE_ONLY
        if (ranked) {
            slot->baseline=localResult;
            slot->baselineStrong=localStrong;
            dispatch_semaphore_signal(ranked);
        }
        // Contextual promotions and the spelling switch retain priority.
        if (net && variants && self->_channel && !localStrong &&
            (!context.length || localResult.firstObject==items.firstObject)) {
            try {
                localResult=qp_variant::rank(*self->_channel,*net,self->_model,self->_fragments,context,key,items,localResult,
                                             allowEdits,state ? &state->search : nullptr);
            } catch (const std::exception &) { /* Keep the completed lexical ranking. */ }
        }
        if (net) net->prefix=nullptr;
        if (late && state && publish && localResult!=items && ticket==state->request.load()) {
            dispatch_async(dispatch_get_main_queue(),^{
                // The main thread invalidates ticket on a synchronous success,
                // a new key, selection, cancellation, or client change.
                if (ticket==state->request.load() && qp_native::Decode::Clock::now()<=expires)
                    publish(localResult,localStrong);
            });
        }
#endif
        slot->finalItems=localResult;
        slot->finalStrong=localStrong;
        if (acquired) dispatch_semaphore_signal(self->_gate);
        dispatch_semaphore_signal(done);
    }});
    if (!acquired || dispatch_semaphore_wait(done,deadline)) {
#ifdef QP_NATIVE_ONLY
        if (!late) [state cancelPending];
        if (ranked && !dispatch_semaphore_wait(ranked,DISPATCH_TIME_NOW)) {
            state.strongContext=slot->baselineStrong;
            return slot->baseline ?: items;
        }
#endif
        return items;
    }
    if (late) [state cancelPending];
    state.strongContext=slot->finalStrong;
    return slot->finalItems ?: items;
}
@end
