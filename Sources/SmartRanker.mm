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

static NSUInteger bestIndex(NSArray<NSNumber *> *scores, NSUInteger limit = NSUIntegerMax) {
    NSUInteger best=0;
    const NSUInteger count = MIN(scores.count, limit);
    for (NSUInteger i=1; i<count; ++i)
        if (scores[i].floatValue>scores[best].floatValue) best=i;
    return best;
}

// Preserve partial selections and later pages when promoting a new reading.
static NSArray<Candidate *> *placeCandidate(NSArray<Candidate *> *list, NSString *text,
                                            NSUInteger consumed, NSUInteger target, BOOL composed = NO) {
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
        winner.composedInitials=composed;
    }
    [ranked insertObject:winner atIndex:target];
    return ranked;
}

struct ExtraReading {
    NSString *text=nil;
    bool promote=false;
    bool allowPersonalOverride=false;
    NSArray<Candidate *> *apply(NSArray<Candidate *> *list, NSUInteger consumed) const {
        Candidate *first=list.firstObject;
        if (!text || !first || (first.personalName && !allowPersonalOverride) || first.corrected || first.customWord ||
            [first.text isEqual:text]) return list;
        NSUInteger slot=promote ? 0 : 1;
        if (!allowPersonalOverride) {
            while (slot<list.count && list[slot].personalName) ++slot;
        }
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
#ifdef QP_NATIVE_ONLY
static NSArray<NSString *> *runNeuralWordLatticeBeam(Engine *engine, LocalRank *model, NSString *context,
                                                     NSString *key, NSUInteger length,
                                                     const qp_variant::Channel *channel,
                                                     NSMutableOrderedSet<NSString *> *existingPool,
                                                     uint64_t *outLongMask, uint64_t *outCompMask,
                                                     size_t beamWidth = 9,
                                                     NSDictionary<NSString *, NSArray *> *learnedPhrases = nil);
#endif
static NSArray<Candidate *> *rankSentences(Engine *engine, LocalRank *model, NSString *context,
                                           NSString *key, NSArray<Candidate *> *list
#ifdef QP_NATIVE_ONLY
                                           , const qp_variant::Channel *channel = nullptr,
                                           NSDictionary<NSString *, NSArray *> *learnedPhrases = nil,
                                           BOOL *strongContext = nullptr
#endif
                                           ) {
    Candidate *first=list.firstObject;
    NSUInteger length=first.text.length;
    if (length<3) return rankTails(model,context,key,list);
    BOOL isJoint=NO;
#ifdef QP_NATIVE_ONLY
    isJoint=model.network && model.network->joint;
#endif
    NSMutableOrderedSet<NSString *> *pool=[NSMutableOrderedSet orderedSetWithObject:first.text];
    // Bound attention work on long sentences even when the graph can fit more.
    const NSUInteger maxPool = (length >= 5) ? 32 : 28;
    const NSUInteger baseBudget = (length >= 5) ? 200 : 144;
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
#ifdef QP_NATIVE_ONLY
    NSData *pairsForLattice = model ? model.pairs : nil;
#else
    NSData *pairsForLattice = nil;
#endif
    for (NSString *s in [engine sentenceAlternatives:key excessCosts:costs pairs:pairsForLattice])
        addReading(s,0,!context.length && length>=5);
#ifdef QP_NATIVE_ONLY
    struct LearnedSpanMatch { NSUInteger start; NSUInteger len; NSString *word; int cost; };
    std::vector<LearnedSpanMatch> learnedMatches;
    if (learnedPhrases.count > 0 && length >= 3 && length <= 16) {
        NSArray<NSString *> *sylList = [engine syllables:key];
        if (sylList.count == length) {
            NSArray<NSString *> *seedPool = [pool.array subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)3, pool.count))];
            for (NSUInteger s = 0; s + 2 <= length; ++s) {
                const NSUInteger maxE = MIN(length, s + 6);
                for (NSUInteger e = s + 2; e <= maxE; ++e) {
                    if (s == 0 && e == length) continue;
                    NSString *subCode = [[sylList subarrayWithRange:NSMakeRange(s, e - s)] componentsJoinedByString:@""];
                    NSArray *entry = learnedPhrases[subCode];
                    if (!entry || entry.count < 2) continue;
                    NSString *lw = entry[0];
                    if (lw.length != e - s || !han(lw)) continue;
                    int lcost = [entry[1] intValue];
                    learnedMatches.push_back({s, e - s, lw, lcost});
                    for (NSString *baseStr in seedPool) {
                        if (baseStr.length != length) continue;
                        NSString *spliced = [baseStr stringByReplacingCharactersInRange:NSMakeRange(s, e - s) withString:lw];
                        if (pool.count < maxPool + 4 && han(spliced) && ![pool containsObject:spliced]) {
                            [pool addObject:spliced];
                        }
                    }
                }
            }
        }
    }
#endif
    if (pool.count<=tailCount && (!model.pairs || length<=4)
#ifdef QP_NATIVE_ONLY
        && learnedMatches.empty()
#endif
        ) return rankTails(model,context,key,list);
    ExtraReading extra;
#ifdef QP_NATIVE_ONLY
    extra.allowPersonalOverride = !learnedMatches.empty();
    auto learnedPerCharBonus = [](int lcost) -> double {
        if (lcost <= 160) return 3.60;
        return 2.60 + 0.003 * double(std::clamp(400 - lcost, 0, 200));
    };
    auto matchLearnedBonus = [&](NSString *cand) -> double {
        if (cand.length != length || learnedMatches.empty()) return 0.0;
        double bonus = 0.0;
        for (const auto &lm : learnedMatches) {
            if ([[cand substringWithRange:NSMakeRange(lm.start, lm.len)] isEqualToString:lm.word]) {
                bonus += (learnedPerCharBonus(lm.cost) * double(lm.len)) / double(length);
            }
        }
        return bonus;
    };
#endif
    NSArray<NSNumber *> *scores=scoreReadings(engine,model,context,key,first,pool.array,extra);
    if (scores.count!=pool.count) return pool.count<=tailCount ? rankTails(model,context,key,list) : list;
#ifdef QP_NATIVE_ONLY
    if (!learnedMatches.empty()) {
        NSMutableArray<NSNumber *> *adjScores = [scores mutableCopy];
        for (NSUInteger pi = 0; pi < pool.count; ++pi) {
            const double bonus = matchLearnedBonus(pool[pi]);
            if (bonus > 0.0) adjScores[pi] = @(adjScores[pi].doubleValue + bonus);
        }
        scores = adjScores;
    }
#endif
    NSUInteger best=bestIndex(scores);
#ifdef QP_NATIVE_ONLY
    BOOL novelHasLearned = NO;
    NSMutableArray<NSString *> *latticeAlts = nil;
    const double latticeFloor = (length >= 8) ? (context.length ? -4.05 : -3.82)
                                              : (context.length ? -4.75 : -4.25);
    if (length >= 6 && length <= 16 && channel && model.network && !model.network->joint &&
        scores[best].doubleValue < latticeFloor &&
        (!model.network->prefix || !model.network->prefix->abandoned.load(std::memory_order_relaxed))) {
        uint64_t longMask = 0, compMask = 0;
        NSArray<NSString *> *novels = runNeuralWordLatticeBeam(engine, model, context, key, length, channel, pool,
                                                               &longMask, &compMask, 9, learnedPhrases);
        if (novels.count > 0) {
            const BOOL useEos = qp_native::v1EosBeta() > 0.0;
            NSArray<NSNumber *> *nScores = [model scores:novels context:context key:nil includeEos:useEos];
            if (nScores.count == novels.count && !learnedMatches.empty()) {
                NSMutableArray<NSNumber *> *adjN = [nScores mutableCopy];
                for (NSUInteger ni = 0; ni < novels.count; ++ni) {
                    const double bonus = matchLearnedBonus(novels[ni]);
                    if (bonus > 0.0) adjN[ni] = @(adjN[ni].doubleValue + bonus);
                }
                nScores = adjN;
            }
            if (nScores.count == novels.count) {
                NSUInteger nb = bestIndex(nScores);
                NSString *novel = novels[nb];
                const double nVal = nScores[nb].doubleValue;
                const double refBest = extra.promote ? (scores[best].doubleValue + 1.5 / double(length))
                                                     : scores[best].doubleValue;
                double breakPen = 0.0;
                int diffsAfter0 = 0;
                for (NSUInteger j = 0; j < length; ++j) {
                    if ([novel characterAtIndex:j] == [first.text characterAtIndex:j]) continue;
                    if (j > 0) ++diffsAfter0;
                    if ((longMask >> j) & 1ULL) breakPen = std::max(breakPen, 4.5);
                }
                if (!context.length && [novel characterAtIndex:0] != [first.text characterAtIndex:0]) {
                    breakPen += (diffsAfter0 == 0 || (compMask & 1ULL)) ? 1.70 : 0.95;
                }
                const double reqLead = (context.length ? 1.25 : 1.05) + breakPen;
                if ((nVal - refBest) * double(length) >= reqLead) {
                    extra.text = novel;
                    extra.promote = true;
                    novelHasLearned = matchLearnedBonus(novel) > 0.0;
                }
                latticeAlts = [NSMutableArray arrayWithCapacity:3];
                const double topRef = std::max(scores[best].doubleValue, nVal);
                for (NSUInteger ni = 0; ni < novels.count && latticeAlts.count < 3; ++ni) {
                    if (extra.promote && [novels[ni] isEqual:extra.text]) continue;
                    if ((topRef - nScores[ni].doubleValue) * double(length) <= 5.2) {
                        [latticeAlts addObject:novels[ni]];
                    }
                }
            }
        }
    } else if (length == 5 && channel && model.network && !model.network->joint &&
               scores[best].doubleValue < (context.length ? -5.35 : -4.80) &&
               (!model.network->prefix || !model.network->prefix->abandoned.load(std::memory_order_relaxed))) {
        uint64_t longMask = 0, compMask = 0;
        NSArray<NSString *> *sounds = [engine syllables:key longWords:&longMask compoundWords:&compMask];
        if (sounds.count == length) {
            qp_variant::Parts fullParts;
            fullParts.reserve(length);
            bool allLegal = true;
            for (NSString *sy in sounds) {
                qp_variant::Key sk = sy.UTF8String ?: "";
                if (sk.empty() || !channel->index.tokens.count(sk)) { allLegal = false; break; }
                fullParts.push_back(std::move(sk));
            }
            if (allLegal) {
                qp_variant::Search rescue;
                if (rescue.run(fullParts, channel->index, *model.network, context ?: @"", 7)) {
                    NSMutableArray<NSString *> *novels = [NSMutableArray arrayWithCapacity:2];
                    qp_variant::Path rPath{0.0, fullParts};
                    rescue.emit(rPath, channel->index, [&](NSString *w, double /*avg*/, double /*cost*/) {
                        if (novels.count < 2 && w.length == length && ![pool containsObject:w])
                            [novels addObject:w];
                    });
                    if (novels.count > 0) {
                        const BOOL useEos = qp_native::v1EosBeta() > 0.0;
                        NSArray<NSNumber *> *nScores = [model scores:novels context:context key:nil includeEos:useEos];
                        if (nScores.count == novels.count) {
                            NSUInteger nb = bestIndex(nScores);
                            NSString *novel = novels[nb];
                            const double nVal = nScores[nb].doubleValue;
                            const double refBest = extra.promote ? (scores[best].doubleValue + 1.5 / double(length))
                                                                 : scores[best].doubleValue;
                            double breakPen = 0.0;
                            int diffsAfter0 = 0;
                            for (NSUInteger j = 0; j < length; ++j) {
                                if ([novel characterAtIndex:j] == [first.text characterAtIndex:j]) continue;
                                if (j > 0) ++diffsAfter0;
                                if ((longMask >> j) & 1ULL) breakPen = std::max(breakPen, 4.5);
                            }
                            if (!context.length && [novel characterAtIndex:0] != [first.text characterAtIndex:0]) {
                                breakPen += (diffsAfter0 == 0 || (compMask & 1ULL)) ? 1.85 : 1.10;
                            }
                            const double reqLead = (context.length ? 1.75 : 1.45) + breakPen;
                            if ((nVal - refBest) * double(length) >= reqLead) {
                                extra.text = novel;
                                extra.promote = true;
                            }
                        }
                    }
                }
            }
        }
    }
#endif
    double lead=(scores[best].doubleValue-scores[0].doubleValue)*length;
    BOOL bestHasLearned = NO;
#ifdef QP_NATIVE_ONLY
    bestHasLearned = matchLearnedBonus(pool[best]) > 0.0;
#endif
    // A text-only model can replace a reliable phrase with unrelated
    // homophones. Charge the winning path for losing dictionary evidence.
    double margin=best<tailCount ? 0.2*(length-first.sentencePrefixLength) : 1.0;
    if (!context.length && !bestHasLearned && length<=4) {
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
    if (promote && !bestHasLearned && !context.length && best>=tailCount && length-first.sentencePrefixLength>=2 &&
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
#ifdef QP_NATIVE_ONLY
    if (promote && bestHasLearned && !novelHasLearned) {
        extra.promote = false;
    }
    if (strongContext && ((promote && bestHasLearned) || (extra.promote && novelHasLearned))) {
        *strongContext = YES;
    }
#endif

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
#ifdef QP_NATIVE_ONLY
    for (NSString *latAlt in latticeAlts) {
        BOOL shown = NO;
        for (Candidate *item in ranked) {
            if ([item.text isEqual:latAlt]) { shown = YES; break; }
        }
        if (shown) continue;
        Candidate *item = [Candidate new];
        item.text = latAlt;
        item.consumed = key.length;
        [ranked insertObject:item atIndex:MIN(slot, ranked.count)];
        ++slot;
        if (slot >= 5) break;
    }
#endif
    return extra.apply(ranked,key.length);
}

#ifdef QP_NATIVE_ONLY
// Synchronous Word-Lattice + 8M Neural KV-Cached Beam Search for 6..16-char long sentences:
// Explores multi-character dictionary/short.qps word spans (including cross-syllable splits like fangan -> 方案)
// and single-character homophones jointly left-to-right in ONE shared CandidateTree pass, overcoming multi-site
// homophone & static-frequency pruning errors that never entered the static 32-candidate pool.
static NSArray<NSString *> *runNeuralWordLatticeBeam(Engine *engine, LocalRank *model, NSString *context,
                                                     NSString *key, NSUInteger length,
                                                     const qp_variant::Channel *channel,
                                                     NSMutableOrderedSet<NSString *> *existingPool,
                                                     uint64_t *outLongMask, uint64_t *outCompMask,
                                                     size_t beamWidth,
                                                     NSDictionary<NSString *, NSArray *> *learnedPhrases) {
    if (!engine || !model || !model.network || !channel || length < 5 || length > 16) return @[];
    qp_native::Model &net = *model.network;
    auto cancelled = [&]() { return net.prefix && net.prefix->abandoned.load(std::memory_order_relaxed); };
    if (cancelled()) return @[];

    NSArray<NSString *> *sounds = nil;
    QPWordSpan spans[192];
    int spanCount = [engine wordSpansForInput:key
                                     longMask:outLongMask
                                     compMask:outCompMask
                                    syllables:&sounds
                                        spans:spans
                                     maxSpans:192];
    if (sounds.count != length) return @[];

    const int baseSpanCount = spanCount;
    if (learnedPhrases.count > 0) {
        for (NSUInteger s = 0; s + 2 <= length && spanCount < 192; ++s) {
            const NSUInteger maxE = MIN(length, s + 6);
            for (NSUInteger e = s + 2; e <= maxE && spanCount < 192; ++e) {
                if (s == 0 && e == length) continue;
                NSString *subCode = [[sounds subarrayWithRange:NSMakeRange(s, e - s)] componentsJoinedByString:@""];
                NSArray *entry = learnedPhrases[subCode];
                if (!entry || entry.count < 2) continue;
                NSString *lw = entry[0];
                const NSUInteger wLen = e - s;
                if (lw.length != wLen || !han(lw)) continue;
                uint16_t lcost = (uint16_t)std::clamp([entry[1] intValue], 120, 600);
                QPWordSpan &dst = spans[spanCount++];
                dst.startSyl = (uint8_t)s;
                dst.sylLen = (uint8_t)wLen;
                dst.cost = lcost;
                std::memset(dst.chars, 0, sizeof(dst.chars));
                [lw getCharacters:dst.chars range:NSMakeRange(0, wLen)];
                const uint64_t clearBits = ((1ULL << wLen) - 1ULL) << s;
                if (outLongMask) *outLongMask &= ~clearBits;
                if (outCompMask) *outCompMask &= ~clearBits;
            }
        }
    }

    qp_variant::Parts fullParts;
    fullParts.reserve(length);
    for (NSString *sy in sounds) {
        qp_variant::Key sk = sy.UTF8String ?: "";
        if (sk.empty() || !channel->index.tokens.count(sk)) return @[];
        fullParts.push_back(std::move(sk));
    }

    // Group word spans by startSyl + precompute per-character lexical cohesion bonus
    std::vector<int> spansAt[16];
    float spanCharBonus[192] = {0.0f};
    for (int si = 0; si < spanCount; ++si) {
        const QPWordSpan &sp = spans[si];
        if (sp.startSyl >= length || sp.sylLen < 2 || sp.startSyl + sp.sylLen > length) continue;
        bool validTokens = true;
        for (uint8_t k = 0; k < sp.sylLen; ++k) {
            if (net.ids[sp.chars[k]] < 4) { validTokens = false; break; }
        }
        if (!validTokens) continue;
        spansAt[sp.startSyl].push_back(si);
        if (si >= baseSpanCount) {
            spanCharBonus[si] = (sp.cost <= 160) ? 2.60f : 1.95f;
        } else {
            float strength = std::clamp((960.0f - float(sp.cost)) / 660.0f, 0.08f, 0.96f);
            float totBonus = strength * (0.40f + 0.16f * float(sp.sylLen - 1));
            spanCharBonus[si] = totBonus / float(sp.sylLen);
        }
    }

    // Initialize context prefix tree & reuse net.prefix KV cache!
    CandidateTree tree;
    tree.nodes = {2};
    tree.parents = {-1};
    tree.positions = {0};
    const NSUInteger cLen = context.length;
    const NSUInteger startJ = (cLen > net.contextLimit) ? (cLen - net.contextLimit) : 0;
    for (NSUInteger j = startJ; j < cLen; ++j) {
        tree.parents.push_back(CandidateTree::Id(tree.nodes.size()) - 1);
        tree.positions.push_back(CandidateTree::Id(tree.nodes.size()));
        tree.nodes.push_back(net.ids[[context characterAtIndex:j]]);
    }
    const size_t prefCount = tree.nodes.size();
    const size_t kBeam = std::clamp<size_t>(beamWidth, 4, 10);
    const size_t maxTreeNodes = prefCount + length * (kBeam + 2) + 8;
    if (maxTreeNodes > CandidateTree::maxNodes) return @[];

    std::array<qp_native::Halves, qp_native::maxLayers> beamKV;
    net.temp.reserve(maxTreeNodes, net.d, net.f);
    size_t shared = (!cLen && channel->index.rootKV[0].size() >= net.kvStride)
                        ? 0
                        : (net.prefix ? net.prefix->shared(tree) : 0);
    if (!cLen && !shared) {
        // Fast copy precomputed <bos> root KV from channel->index.rootKV when uncontextualized & net.prefix differs
        for (size_t l = 0; l < net.numLayers; ++l) {
            beamKV[l].resize(net.kvStride * maxTreeNodes);
            if (channel->index.rootKV[l].size() >= net.kvStride) {
                std::copy_n(channel->index.rootKV[l].begin(), net.kvStride, beamKV[l].begin());
                shared = 1;
            }
        }
        if (shared == 1 && !net.update(tree, 0, &beamKV)) return @[];
    } else {
        if (shared) {
            std::copy_n(net.prefix->hidden.begin(), shared * net.d, net.temp.attention.begin());
            for (size_t l = 0; l < net.numLayers; ++l) {
                beamKV[l].resize(net.kvStride * maxTreeNodes);
                const size_t avail = std::min(net.prefix->kv[l].size(), net.kvStride * shared);
                std::copy_n(net.prefix->kv[l].begin(), avail, beamKV[l].begin());
            }
        }
        if (shared < prefCount) {
            if (!net.update(tree, shared, &beamKV)) return @[];
        }
    }

    struct LatticeHyp {
        float score = 0.0f;
        uint16_t parentNode = 0;
        uint8_t remWord = 0;
        uint8_t spanIdx = 0;
        uint8_t spanOff = 0;
        uint16_t tokIds[16]{};
        unichar chars[16]{};
    };

    std::vector<LatticeHyp> kept(1);
    kept[0].parentNode = uint16_t(prefCount - 1);

    for (size_t t = 0; t < length; ++t) {
        if (cancelled()) return @[];
        // Advance Transformer 1 step for tokens emitted at t - 1 (deduplicating identical (parentNode, tok) nodes)
        if (t > 0) {
            const size_t oldNodes = tree.nodes.size();
            for (auto &h : kept) {
                const CandidateTree::Id tok = CandidateTree::Id(h.tokIds[t - 1]);
                const CandidateTree::Id par = CandidateTree::Id(h.parentNode);
                size_t found = SIZE_MAX;
                for (size_t k = oldNodes; k < tree.nodes.size(); ++k) {
                    if (tree.parents[k] == par && tree.nodes[k] == tok) { found = k; break; }
                }
                if (found == SIZE_MAX) {
                    if (tree.nodes.size() + 1 >= maxTreeNodes) break;
                    found = tree.nodes.size();
                    tree.nodes.push_back(tok);
                    tree.parents.push_back(par);
                    tree.positions.push_back(tree.positions[size_t(par)] + 1);
                }
                h.parentNode = uint16_t(found);
            }
            if (tree.nodes.size() > oldNodes) {
                if (!net.update(tree, oldNodes, &beamKV)) return @[];
            }
        }

        const bool useRootScores = (t == 0 && prefCount == 1);
        const auto &allowedChars = channel->index.tokens.at(fullParts[t]);
        const size_t charLim = std::min<size_t>(allowedChars.size(), (t == 0) ? 16 : 12);

        std::vector<LatticeHyp> nextCands;
        nextCands.reserve(kept.size() * (charLim + spansAt[t].size()));

        for (const auto &h : kept) {
            const size_t nodeIdx = size_t(h.parentNode);
            if (h.remWord > 0) {
                // Forced continuation inside a committed multi-character dictionary word span!
                const QPWordSpan &sp = spans[h.spanIdx];
                const unichar ch = sp.chars[h.spanOff];
                const uint16_t tok = uint16_t(net.ids[ch]);
                const float tokSc = useRootScores ? channel->index.rootScores[tok] : net.tokenScore(nodeIdx, tok);
                if (std::isfinite(tokSc)) {
                    LatticeHyp nh = h;
                    nh.score += tokSc + spanCharBonus[h.spanIdx];
                    nh.tokIds[t] = tok;
                    nh.chars[t] = ch;
                    nh.remWord = uint8_t(h.remWord - 1);
                    nh.spanOff = uint8_t(h.spanOff + 1);
                    nextCands.push_back(nh);
                }
            } else {
                // 1. Multi-character word spans starting at word boundary `t`
                for (int si : spansAt[t]) {
                    const QPWordSpan &sp = spans[si];
                    const unichar ch0 = sp.chars[0];
                    const uint16_t tok0 = uint16_t(net.ids[ch0]);
                    const float tokSc = useRootScores ? channel->index.rootScores[tok0] : net.tokenScore(nodeIdx, tok0);
                    if (!std::isfinite(tokSc)) continue;
                    LatticeHyp nh = h;
                    nh.score += tokSc + spanCharBonus[si];
                    nh.tokIds[t] = tok0;
                    nh.chars[t] = ch0;
                    nh.remWord = uint8_t(sp.sylLen - 1);
                    nh.spanIdx = uint8_t(si);
                    nh.spanOff = 1;
                    nextCands.push_back(nh);
                }
                // 2. Single-character unigram transitions at syllable `t`
                for (size_t ci = 0; ci < charLim; ++ci) {
                    const uint16_t tok = allowedChars[ci];
                    const unichar ch = channel->index.chars[tok];
                    if (!ch) continue;
                    const float tokSc = useRootScores ? channel->index.rootScores[tok] : net.tokenScore(nodeIdx, tok);
                    if (!std::isfinite(tokSc)) continue;
                    LatticeHyp nh = h;
                    nh.score += tokSc - 0.07f;
                    nh.tokIds[t] = tok;
                    nh.chars[t] = ch;
                    nh.remWord = 0;
                    nextCands.push_back(nh);
                }
            }
        }
        if (nextCands.empty()) return @[];

        std::sort(nextCands.begin(), nextCands.end(), [](const LatticeHyp &a, const LatticeHyp &b) {
            return a.score > b.score;
        });

        const size_t effCap = (t == 0) ? 12 : kBeam;
        std::vector<LatticeHyp> pruned;
        pruned.reserve(effCap);
        auto isDupHyp = [&](const LatticeHyp &cand) {
            for (const auto &ex : pruned) {
                if (!std::memcmp(ex.chars, cand.chars, (t + 1) * sizeof(unichar))) {
                    if (ex.remWord == 0 && cand.remWord == 0) return true;
                    if (ex.remWord == cand.remWord && ex.spanIdx == cand.spanIdx) return true;
                }
            }
            return false;
        };

        size_t wordCommitted = 0, freeBoundary = 0;
        const bool isLastStep = (t + 1 == length);
        for (const auto &cand : nextCands) {
            if (isLastStep && cand.remWord != 0) continue;
            if (isDupHyp(cand)) continue;
            if (pruned.size() + 2 >= effCap && !isLastStep) {
                // Reserve diversity so active multi-char word commitments and free word boundaries never starve each other
                if (cand.remWord == 0 && wordCommitted < 3) {
                    bool hasMoreWords = false;
                    for (const auto &rem : nextCands) if (rem.remWord > 0 && rem.score >= cand.score - 1.4f) { hasMoreWords = true; break; }
                    if (hasMoreWords) continue;
                }
                if (cand.remWord > 0 && freeBoundary < 2) {
                    bool hasMoreFree = false;
                    for (const auto &rem : nextCands) if (rem.remWord == 0 && rem.score >= cand.score - 1.4f) { hasMoreFree = true; break; }
                    if (hasMoreFree) continue;
                }
            }
            pruned.push_back(cand);
            if (cand.remWord > 0) ++wordCommitted;
            else ++freeBoundary;
            if (pruned.size() >= effCap) break;
        }
        if (pruned.empty()) return @[];
        kept = std::move(pruned);
    }

    NSMutableArray<NSString *> *novels = [NSMutableArray arrayWithCapacity:4];
    for (const auto &h : kept) {
        if (h.remWord != 0) continue;
        if (double(h.score) / double(length) < -6.8) break;
        NSString *w = [NSString stringWithCharacters:h.chars length:length];
        if (w.length == length && han(w) && ![existingPool containsObject:w] && ![novels containsObject:w]) {
            [novels addObject:w];
            if (novels.count >= 4) break;
        }
    }
    return novels;
}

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
        if (litRank == 0 && (firstModalTail || viterbiCost <= 800))
            return firstModalTail ? float(viterbiCost) : std::max(1060.f, float(viterbiCost));
        return std::max(1265.f, float(viterbiCost) + 195.f) + 35.f * float(litRank);
    };

    if (!first.corrected) {
        if (litChoices.count < 2 || litChoices.firstObject != first) return list;
        if (!first.sentencePrefixLength) {
            NSMutableDictionary<NSString *, NSNumber *> *qpsScores = [NSMutableDictionary dictionaryWithCapacity:8];
            [engine twoCharShortExactScores:key into:qpsScores];
            // When the leading 2-char word is already dialogue-calibrated in short.qps, preserve its exact rank;
            // only invoke 8M neural tie-breaking when out[0] came solely from words.bin without short.qps backing!
            if (qpsScores[first.text] != nil) {
#if TARGET_OS_OSX
                // Leave the original page intact if it offers a spelling repair.
                for (NSUInteger i = 1; i < MIN(list.count,(NSUInteger)PageSize); ++i)
                    if (list[i].corrected) return list;
                NSArray<NSString *> *order = [qpsScores.allKeys sortedArrayUsingComparator:
                    ^NSComparisonResult(NSString *a, NSString *b) {
                        NSComparisonResult cmp = [qpsScores[b] compare:qpsScores[a]];
                        return cmp == NSOrderedSame ? [a compare:b] : cmp;
                    }];
                // Leave the top three unchanged. Fill the next two positions
                // with exact whole words before combinations of single characters.
                NSUInteger slot = 3;
                for (NSString *text in order) {
                    if (slot >= 5 || slot > list.count) break;
                    BOOL visible = NO;
                    for (NSUInteger i = 0; i < slot; ++i)
                        if ([list[i].text isEqual:text]) { visible = YES; break; }
                    if (!visible) list = placeCandidate(list,text,key.length,slot++);
                }
#endif
                return list;
            }
            BOOL anyQpsOther = NO;
            for (NSUInteger j = 1; j < litChoices.count; ++j) {
                if (qpsScores[litChoices[j].text] != nil) { anyQpsOther = YES; break; }
            }
            if (!anyQpsOther) return list;
        }
        const float c0 = candLexCost(first.text, 0);
        float minOther = 1e9f;
        for (NSUInteger j = 1; j < litChoices.count; ++j)
            minOther = std::min(minOther, candLexCost(litChoices[j].text, j));
        if (!first.sentencePrefixLength && c0 <= 880.f && minOther >= c0 + 90.f) return list;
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
        const float litCost = candLexCost(litChoices[bestLit].text, bestLit);
        const BOOL strongAttestedLit = attestedLit && litCost <= 1245.f;
        const int phonEdits = phoneticTwoCharEditCount(channel, key, first.text);
        if (phonEdits > 0) {
            const float litMargin = (phonEdits >= 2) ? 1.85f : (strongAttestedLit ? 0.68f : 0.35f);
            const float litFloor = (phonEdits >= 2) ? -6.15f : (strongAttestedLit ? -5.95f : -5.65f);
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
        if ((strongAttestedLit && litScore >= -7.35f && litScore >= corrScore - 3.90f) ||
            (attestedLit && litScore >= -6.95f && litScore >= corrScore - 3.30f) ||
            (c2GivenC1 >= -6.30f && litScore >= -5.95f && litScore >= corrScore - 2.35f) ||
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
    float minLead = !first.sentencePrefixLength ? ((c0 < 920.f) ? 0.42f : 0.26f)
                                                : ((viterbiCost <= 730) ? 0.34f : 0.18f);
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

#if TARGET_OS_IOS || defined(QP_ENABLE_T9)
#include "T9SyllablePrior.h"
#include "T9MlpWeights.hpp"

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

static float t9PinyinChainPriorScore(NSString *pinyin) {
    if (!pinyin.length) return 0.0f;
    float score = 0.0f;
    int prevId = -1;
    int count = 0;
    for (NSString *part in [pinyin componentsSeparatedByString:@" "]) {
        if (!part.length || part.length > 6) continue;
        int sid = t9PriorIdForSyllable(part.UTF8String);
        if (sid >= 0) {
            score -= 0.35f * float(count == 0 ? kT9SylStartCost[sid] : kT9SylUniCost[sid]);
            if (prevId >= 0) score += 1.6f * float(t9SyllableBigramBonus(prevId, sid));
            prevId = sid;
            ++count;
        } else {
            prevId = -1;
        }
    }
    return count > 0 ? score / float(count) : 0.0f;
}

#ifdef QP_NATIVE_ONLY
static inline bool t9PatMatchesChar(char pat, char letter) {
    static const char kMap[26] = {
        '2','2','2','3','3','3','4','4','4','5','5','5','6','6','6',
        '7','7','7','7','8','8','8','9','9','9','9'
    };
    if (letter < 'a' || letter > 'z') return false;
    return (pat >= 'a' && pat <= 'z') ? (pat == letter) : (kMap[letter - 'a'] == pat);
}

static void t9TopSyllableChains(NSString *key, NSMutableArray<NSString *> *outChains, int maxChains) {
    if (!key.length || maxChains <= 0) return;
    char seq[32];
    int n = 0;
    uint64_t breaks = 0;
    for (NSUInteger i = 0; i < key.length; ++i) {
        unichar ch = [key characterAtIndex:i];
        if ((ch >= '2' && ch <= '9') || (ch >= 'a' && ch <= 'z')) {
            if (n >= 28) return;
            seq[n++] = (char)ch;
        } else if (ch == '\'' && n > 0) {
            breaks |= (1ULL << n);
        } else {
            return;
        }
    }
    if (n < 4 || n > 28) return;
    if (n < 64) breaks &= ~(1ULL << n);

    static uint8_t sSylLen[T9PriorSyllCount];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (int s = 0; s < T9PriorSyllCount; ++s) sSylLen[s] = (uint8_t)strlen(kT9PriorSylls[s]);
    });

    constexpr int kBeam = 6, kMaxSyl = 10;
    struct Node {
        int cost;
        uint8_t count;
        int16_t sids[kMaxSyl];
    };
    Node dp[29][kBeam];
    int dpCnt[29] = {0};
    dp[0][0] = {0, 0, {}};
    dpCnt[0] = 1;

    for (int pos = 0; pos < n; ++pos) {
        if (!dpCnt[pos]) continue;
        for (int sid = 0; sid < T9PriorSyllCount; ++sid) {
            const int slen = sSylLen[sid];
            if (pos + slen > n) continue;
            const char *py = kT9PriorSylls[sid];
            if (slen == 1 && py[0] != 'a' && py[0] != 'e' && py[0] != 'o') continue;
            bool ok = true;
            for (int k = 0; k < slen; ++k) {
                if (k > 0 && (breaks & (1ULL << (pos + k)))) { ok = false; break; }
                if (!t9PatMatchesChar(seq[pos + k], py[k])) { ok = false; break; }
            }
            if (!ok) continue;
            const int end = pos + slen;
            if (end < n && (breaks & (1ULL << end)) == 0) {
                // If an explicit break exists inside (pos, n], syllable boundaries need not match all breaks,
                // EXCEPT every explicit break position MUST be a syllable boundary!
            }
            // Enforce that if an explicit break exists at `end`, that's valid; we already blocked breaks in (pos, end)!
            const int uCost = int(pos == 0 ? kT9SylStartCost[sid] : kT9SylUniCost[sid]);
            for (int bi = 0; bi < dpCnt[pos]; ++bi) {
                const Node &cur = dp[pos][bi];
                if (cur.count >= kMaxSyl) continue;
                const int prevSid = cur.count > 0 ? cur.sids[cur.count - 1] : -1;
                const int biBonus = prevSid >= 0 ? t9SyllableBigramBonus(prevSid, sid) : 0;
                const int nextCost = cur.cost + uCost - 2 * biBonus + 24;
                if (dpCnt[end] == kBeam && nextCost >= dp[end][kBeam - 1].cost) continue;
                int slot = (dpCnt[end] < kBeam) ? dpCnt[end]++ : (kBeam - 1);
                while (slot > 0 && dp[end][slot - 1].cost > nextCost) {
                    dp[end][slot] = dp[end][slot - 1];
                    --slot;
                }
                Node nxt = cur;
                nxt.cost = nextCost;
                nxt.sids[nxt.count++] = (int16_t)sid;
                dp[end][slot] = nxt;
            }
        }
    }

    char buf[96];
    for (int i = 0; i < dpCnt[n] && (int)outChains.count < maxChains; ++i) {
        const Node &nd = dp[n][i];
        if (nd.count < 2 || nd.count > kMaxSyl) continue;
        int p = 0;
        for (int k = 0; k < nd.count; ++k) {
            if (k > 0) buf[p++] = ' ';
            const char *s = kT9PriorSylls[nd.sids[k]];
            int sl = sSylLen[nd.sids[k]];
            memcpy(buf + p, s, (size_t)sl);
            p += sl;
        }
        buf[p] = 0;
        NSString *chain = [NSString stringWithUTF8String:buf];
        if (chain.length && ![outChains containsObject:chain]) [outChains addObject:chain];
    }
}
#endif

static NSArray<Candidate *> *rerankT9(Engine *engine, LocalRank *model, NSString *context,
                                      NSString *key, NSArray<Candidate *> *list, BOOL *strong
#ifdef QP_NATIVE_ONLY
                                      , const qp_variant::Channel *channel = nullptr
#endif
                                      ) {
    if (strong) *strong = NO;
    if (list.count < 1) return list;
    const BOOL topIsExact = !list.firstObject.composedInitials && !list.firstObject.corrected;
    constexpr NSUInteger kPoolCap = 26;
    NSMutableArray<Candidate *> *pooled = [NSMutableArray arrayWithCapacity:kPoolCap];
    NSMutableArray<NSString *> *words = [NSMutableArray arrayWithCapacity:kPoolCap];
    NSMutableSet<NSString *> *seenText = [NSMutableSet setWithCapacity:32];
    std::vector<bool> fromBigram;
    fromBigram.reserve(kPoolCap);

    NSUInteger budget = 188 - MIN(context.length, 64u) / 2;
    auto tryAddCandidate = [&](Candidate *c, bool isBi) -> bool {
        if (pooled.count >= kPoolCap || !c || !c.text.length || [seenText containsObject:c.text]) return false;
        if (c.consumed != key.length || !han(c.text) || c.text.length < 1 || c.text.length > 24) return false;
        NSUInteger shared = 0;
        for (NSString *prior in words) {
            NSUInteger lim = MIN(c.text.length, prior.length);
            NSUInteger i = 0;
            while (i + 1 < lim && [c.text characterAtIndex:i] == [prior characterAtIndex:i]) ++i;
            shared = MAX(shared, i);
        }
        NSUInteger extra = (c.text.length > shared + 1) ? (c.text.length - 1 - shared) : 0;
        if (pooled.count > 0 && extra > budget) return false;
        if (pooled.count > 0) budget -= extra;
        [pooled addObject:c];
        [words addObject:c.text];
        [seenText addObject:c.text];
        fromBigram.push_back(isBi);
        return true;
    };

    // 1. Diversified exact full-syllable candidates across distinct T9 Pinyin readings (up to 15 slots)
    NSMutableDictionary<NSString *, NSNumber *> *perPyCount = [NSMutableDictionary dictionaryWithCapacity:14];
    for (Candidate *c in list) {
        if (pooled.count >= 15) break;
        if (c.composedInitials || c.corrected || c.consumed != key.length) continue;
        NSString *pk = c.pinyin ?: @"";
        int cnt = perPyCount[pk].intValue;
        if (pooled.count > 0 && cnt >= 3) continue;
        if (tryAddCandidate(c, false)) perPyCount[pk] = @(cnt + 1);
    }
    for (Candidate *c in list) {
        if (pooled.count >= 16) break;
        if (c.composedInitials || c.corrected || c.consumed != key.length) continue;
        tryAddCandidate(c, false);
    }

    // 2. Guaranteed quota for top abbreviated / prefix-completed candidates (up to 3 slots)
    int abbrAdded = 0;
    for (Candidate *c in list) {
        if (abbrAdded >= 3 || pooled.count >= kPoolCap - 6) break;
        if (!c.composedInitials || c.consumed != key.length) continue;
        if (tryAddCandidate(c, false)) ++abbrAdded;
    }

    // 3. Guaranteed quota for top phonetic-confusable repair candidates (up to 3 slots)
    int corrAdded = 0;
    for (Candidate *c in list) {
        if (corrAdded >= 3 || pooled.count >= kPoolCap - 3) break;
        if (!c.corrected || c.consumed != key.length) continue;
        if (tryAddCandidate(c, false)) ++corrAdded;
    }

#ifdef QP_NATIVE_ONLY
    // 4. Two-layer T9 whole-sentence recall: combine distinct dictionary syllable readings + K-Best Syllable-Viterbi chains
    // and decode pairs.qpl bigram-optimal cross-word Hanzi phrases!
    if (engine && model && model.pairs && pooled.count >= 1 && pooled.count < kPoolCap) {
        const unichar ctxLast = context.length ? [context characterAtIndex:context.length - 1] : 0;
        const int baseLexRef = pooled[0].lexicalCost;
        NSMutableOrderedSet<NSString *> *chainQueue = [NSMutableOrderedSet orderedSetWithCapacity:8];
        NSMutableDictionary<NSString *, NSNumber *> *chainCostMap = [NSMutableDictionary dictionaryWithCapacity:8];
        for (Candidate *c in list) {
            if (chainQueue.count >= 3) break;
            if (c.consumed != key.length || c.composedInitials || c.corrected || !c.pinyin.length) continue;
            if (![chainQueue containsObject:c.pinyin]) {
                [chainQueue addObject:c.pinyin];
                chainCostMap[c.pinyin] = @(c.lexicalCost);
            }
        }
        NSMutableArray<NSString *> *viterbiChains = [NSMutableArray arrayWithCapacity:4];
        t9TopSyllableChains(key, viterbiChains, 4);
        for (int vi = 0; vi < (int)viterbiChains.count && chainQueue.count < 6; ++vi) {
            NSString *vc = viterbiChains[(NSUInteger)vi];
            if (![chainQueue containsObject:vc]) {
                [chainQueue addObject:vc];
                chainCostMap[vc] = @(baseLexRef + 70 + vi * 30);
            }
        }
        for (NSString *pyChain in chainQueue) {
            if (pooled.count >= kPoolCap) break;
            NSArray<NSString *> *syls = [pyChain componentsSeparatedByString:@" "];
            const int m = (int)syls.count;
            if (m < (context.length > 0 ? 2 : 3) || m > 10) continue;
            qp_readings::Letters parts[10];
            bool ok = true;
            for (int si = 0; si < m; ++si) {
                if (syls[(NSUInteger)si].length < 1 || !qp_readings::letters(engine, model, syls[(NSUInteger)si], parts[si])) {
                    ok = false;
                    break;
                }
            }
            if (!ok) continue;
            const int refCost = chainCostMap[pyChain].intValue;
            // T9 Word-Lattice + 8M Neural KV-Cached Synchronous Beam Search for 5..12-syllable T9 multi-word sentences!
            if (channel && model.network && !model.network->joint && m >= 5 && m <= 12 && pooled.count < kPoolCap &&
                [chainQueue indexOfObject:pyChain] < 2) {
                NSString *joinedPy = [syls componentsJoinedByString:@""];
                NSMutableOrderedSet<NSString *> *seenOrd = [NSMutableOrderedSet orderedSetWithSet:seenText];
                uint64_t t9LongM = 0, t9CompM = 0;
                NSArray<NSString *> *latNovels = runNeuralWordLatticeBeam(engine, model, context, joinedPy,
                                                                          (NSUInteger)m, channel, seenOrd,
                                                                          &t9LongM, &t9CompM, 6, nil);
                int latAdded = 0;
                for (NSString *lnw in latNovels) {
                    if (latAdded >= 2 || pooled.count >= kPoolCap) break;
                    if (![seenText containsObject:lnw] && qp_variant::acceptable(lnw)) {
                        Candidate *lc = [Candidate new];
                        lc.text = lnw;
                        lc.pinyin = pyChain;
                        lc.consumed = key.length;
                        lc.lexicalCost = refCost + 35 + latAdded * 30;
                        if (tryAddCandidate(lc, true)) ++latAdded;
                    }
                }
            }
            int added = 0;
            qp_readings::prefixes(qp_readings::Transitions(model.pairs), parts, m, ctxLast, [&](const unichar *chars) {
                if (added >= 2 || pooled.count >= kPoolCap) return;
                NSString *bs = [NSString stringWithCharacters:chars length:(NSUInteger)m];
                if (![seenText containsObject:bs] && qp_variant::acceptable(bs)) {
                    Candidate *bc = [Candidate new];
                    bc.text = bs;
                    bc.pinyin = pyChain;
                    bc.consumed = key.length;
                    bc.lexicalCost = refCost + 55 + added * 35;
                    if (tryAddCandidate(bc, true)) ++added;
                }
            });
        }
    }
#endif

    if (pooled.count < 2) return list;

    std::vector<float> comb(pooled.count, 0.f), charAvg(pooled.count, 0.f), eosSc(pooled.count, -2.2f);
#ifdef QP_NATIVE_ONLY
    const bool useEos = model.network && !model.network->joint && qp_native::v1EosBeta() > 0.0 &&
                        (context.length > 0 || pooled[0].text.length >= 2);
    if (!model.network || !model.network->scoresWithParts(words, context, useEos, comb, charAvg, eosSc))
        return list;
#else
    (void)engine;
    NSArray<NSNumber *> *scores = [model scores:words context:context];
    if (scores.count != pooled.count) return list;
    for (NSUInteger i = 0; i < pooled.count; ++i) {
        comb[i] = charAvg[i] = scores[i].floatValue;
    }
#endif

    const double effLen = std::clamp<double>(pooled[0].text.length, 2.0, 10.0);
    const int baseCost = pooled[0].lexicalCost;
    const double lexWeight = context.length > 0 ? 0.0004 : 0.0085;
    const BOOL protectShortTop = (!context.length && pooled[0].text.length <= 2 &&
                                  !pooled[0].composedInitials && !pooled[0].corrected);
    const float top0SylPrior = t9PinyinChainPriorScore(pooled[0].pinyin);

    NSUInteger keyDigits = 0;
    for (NSUInteger ki = 0; ki < key.length; ++ki) {
        unichar ch = [key characterAtIndex:ki];
        if ((ch >= '2' && ch <= '9') || (ch >= 'a' && ch <= 'z')) ++keyDigits;
    }

    std::vector<float> biAvg(pooled.count, -7.5f), biWorst(pooled.count, -10.5f);
    bool hasT9Pairs = false;
#ifdef QP_NATIVE_ONLY
    if (model && model.pairs) {
        hasT9Pairs = true;
        const unichar ctxLast = context.length ? [context characterAtIndex:context.length - 1] : 0;
        qp_readings::Transitions trans(model.pairs);
        for (NSUInteger i = 0; i < pooled.count; ++i)
            trans.scoreWord(pooled[i].text, ctxLast, biAvg[i], biWorst[i]);
    }
#endif

    std::vector<std::pair<double, NSUInteger>> order;
    order.reserve(pooled.count);
    double top0Score = 0.0;
#ifdef QP_T9_DUMP_FEATS
    const bool noT9Mlp = getenv("QP_NO_T9_MLP") != nullptr;
    const char *featOutPath = getenv("QP_T9_FEAT_OUT");
    NSMutableArray *dumpCands = featOutPath ? [NSMutableArray arrayWithCapacity:pooled.count] : nil;
    NSMutableArray *dumpBases = featOutPath ? [NSMutableArray arrayWithCapacity:pooled.count] : nil;
    NSMutableArray *dumpFeats = featOutPath ? [NSMutableArray arrayWithCapacity:pooled.count] : nil;
#endif

    for (NSUInteger i = 0; i < pooled.count; ++i) {
        Candidate *ci = pooled[i];
        // Note: Engine.m already embedded +420 (abbreviated) / +165 (corrected) into ci.lexicalCost,
        // so avoid double-penalizing; only apply a modest structural prior when competing against a clean exact word.
        double lexExcess = std::max(0.0, (double)(ci.lexicalCost - baseCost));
        double abbrPen = (ci.composedInitials && topIsExact) ? (context.length > 0 ? 0.95 : 1.45) : 0.0;
        double corrPen = (ci.corrected && topIsExact) ? (context.length > 0 ? 0.80 : 1.25) : 0.0;
        double baseVal = double(comb[i]) * effLen - lexExcess * lexWeight - abbrPen - corrPen;
        if (i == 0 && protectShortTop) {
            baseVal += (baseCost <= 760 ? 0.90 : 0.48);
        }

        float bestOtherComb = -1e9f;
        float bestOtherBiAvg = -1e9f;
        for (NSUInteger j = 0; j < pooled.count; ++j) {
            if (j != i) {
                if (comb[j] > bestOtherComb) bestOtherComb = comb[j];
                if (biAvg[j] > bestOtherBiAvg) bestOtherBiAvg = biAvg[j];
            }
        }
        const float cLen = float(ci.text.length);
        const float t0Len = float(pooled[0].text.length);
        const float sylDelta = t9PinyinChainPriorScore(ci.pinyin) - top0SylPrior;
        float f[qp_t9_mlp::kInDim];
        f[0]  = std::clamp(comb[i] - comb[0], -6.0f, 6.0f);
        f[1]  = std::clamp(charAvg[i] - charAvg[0], -6.0f, 6.0f);
        f[2]  = std::clamp((eosSc[i] - eosSc[0]) * 0.5f, -4.0f, 4.0f);
        f[3]  = std::clamp(comb[i] - bestOtherComb, -6.0f, 6.0f);
        f[4]  = std::clamp((comb[i] + 4.5f) * 0.35f, -3.0f, 3.0f);
        f[5]  = std::clamp((eosSc[i] + 3.0f) * 0.35f, -3.0f, 3.0f);
        f[6]  = std::clamp(float(baseCost - ci.lexicalCost) / 400.0f, -3.0f, 3.0f);
        f[7]  = std::clamp(float(ci.lexicalCost) / (250.0f * std::max(1.0f, cLen)), 0.0f, 4.0f);
        f[8]  = (i == 0) ? 1.0f : 0.0f;
        f[9]  = float(std::log1p(double(i)) / 2.5);
        f[10] = context.length > 0 ? 1.0f : 0.0f;
        f[11] = float(std::min<NSUInteger>(context.length, 16)) / 16.0f;
        f[12] = std::min(cLen / 10.0f, 2.0f);
        f[13] = std::clamp((cLen - t0Len) / 4.0f, -2.0f, 2.0f);
        f[14] = std::clamp(float(keyDigits) / (4.0f * std::max(1.0f, cLen)), 0.2f, 2.0f);
        f[15] = ci.composedInitials ? 1.0f : 0.0f;
        f[16] = (topIsExact && ci.composedInitials) ? 1.0f : 0.0f;
        f[17] = ci.corrected ? 1.0f : 0.0f;
        f[18] = fromBigram[i] ? 1.0f : 0.0f;
        f[19] = (ci.text.length == 2) ? 1.0f : 0.0f;
        f[20] = (ci.text.length == 1) ? 1.0f : 0.0f;
        f[21] = (ci.text.length >= 5) ? 1.0f : 0.0f;
        f[22] = (protectShortTop && baseCost <= 760) ? 1.0f : 0.0f;
        f[23] = std::clamp(sylDelta / 60.0f, -3.0f, 3.0f);
        f[24] = hasT9Pairs ? std::clamp((biAvg[i] - bestOtherBiAvg) * 0.55f, -4.0f, 4.0f) : 0.0f;
        f[25] = hasT9Pairs ? std::clamp((biWorst[i] - biWorst[0]) * 0.35f, -4.0f, 4.0f) : 0.0f;

#ifdef QP_T9_DUMP_FEATS
        if (dumpFeats) {
            [dumpCands addObject:ci.text];
            [dumpBases addObject:@(baseVal)];
            NSMutableArray *fRow = [NSMutableArray arrayWithCapacity:qp_t9_mlp::kInDim];
            for (int fi = 0; fi < qp_t9_mlp::kInDim; ++fi) [fRow addObject:@(f[fi])];
            [dumpFeats addObject:fRow];
        }
        float res = (i == 0 || noT9Mlp) ? 0.0f : qp_t9_mlp::evalResidual(f);
#else
        float res = (i == 0) ? 0.0f : qp_t9_mlp::evalResidual(f);
#endif
        double totalVal = baseVal + double(res);
        if (i == 0) top0Score = totalVal;
        order.push_back({totalVal, i});
    }
#ifdef QP_T9_DUMP_FEATS
    if (featOutPath && dumpFeats.count > 0) {
        NSDictionary *rec = @{@"key": key ?: @"", @"ctx": context ?: @"",
                              @"cands": dumpCands, @"base": dumpBases, @"feats": dumpFeats};
        NSData *jd = [NSJSONSerialization dataWithJSONObject:rec options:0 error:nil];
        if (jd) {
            FILE *fp = fopen(featOutPath, "ab");
            if (fp) {
                fwrite(jd.bytes, 1, jd.length, fp);
                fputc('\n', fp);
                fclose(fp);
            }
        }
    }
#endif

    std::stable_sort(order.begin(), order.end(), [](const auto &a, const auto &b) {
        return a.first > b.first;
    });
    if (strong && context.length > 0 && order[0].second != 0 && (order[0].first - top0Score) >= 1.1) {
        *strong = YES;
    }

    NSMutableSet<Candidate *> *pooledSet = [NSMutableSet setWithArray:pooled];
    NSMutableArray<Candidate *> *result = [NSMutableArray arrayWithCapacity:list.count + 4];
    for (const auto &entry : order) {
        [result addObject:pooled[entry.second]];
    }
    for (Candidate *c in list) {
        if (![pooledSet containsObject:c]) [result addObject:c];
    }
    return result;
}
#endif

#if TARGET_OS_OSX && defined(QP_NATIVE_ONLY)
// Fill gaps only after literal ranking and spelling repair have settled. A
// fallback unigram probability is not evidence that two characters go together.
static NSArray<Candidate *> *completeTwoSyllables(Engine *engine, LocalRank *model, NSString *key,
                                                  NSArray<Candidate *> *list) {
    Candidate *first = list.firstObject;
    if (key.length < 3 || key.length > 12 || list.count < 3 || first.consumed != key.length ||
        first.text.length != 2 || !han(first.text) || first.composedInitials || !model.pairs) return list;
    NSUInteger visible = MIN(list.count, (NSUInteger)PageSize);
    NSUInteger room = PageSize - visible, prefix = visible;
    for (NSUInteger i = 0; i < visible; ++i) {
        Candidate *item = list[i];
        if (item.corrected || item.personalName || item.customWord || item.modelName) return list;
        if (item.consumed < key.length) {
            if (prefix == visible) prefix = i;
            else ++room;
        }
    }
    // A page with five complete readings already has enough whole-word choices.
    if (!room || prefix >= 5) return list;
    NSArray<NSString *> *parts = [engine syllables:key];
    if (parts.count != 2 || ![[parts componentsJoinedByString:@""] isEqual:key]) return list;
    qp_readings::Letters left, right;
    if (!qp_readings::letters(engine, model, parts[0], left) ||
        !qp_readings::letters(engine, model, parts[1], right)) return list;

    qp_readings::Transitions table(model.pairs);
    struct Pair { int cost, rank; unichar text[2]; };
    std::vector<Pair> pairs;
    for (int i = 0; i < std::min(16, left.count); ++i) {
        unichar a = left.chars[i];
        int start = table.cost(0, a);
        for (int j = 0; j < std::min(16, right.count); ++j) {
            unichar b = right.chars[j];
            bool attested;
            int cost = table.cost(a, b, &attested);
            if (attested) pairs.push_back({start + cost, i + j, {a, b}});
        }
    }
    if (pairs.empty()) return list;
    std::stable_sort(pairs.begin(), pairs.end(), [](const Pair &a, const Pair &b) {
        return a.cost != b.cost ? a.cost < b.cost : a.rank < b.rank;
    });
    NSArray *page = [list subarrayWithRange:NSMakeRange(0, visible)];
    NSMutableDictionary *direct = [NSMutableDictionary dictionary];
    [engine twoCharDirectCosts:key into:direct];
    NSUInteger slot = direct[list[2].text] ? MIN(5u, list.count) : 2;
    room = MIN(room, 2u);
    for (const Pair &pair : pairs) {
        NSString *word = [NSString stringWithCharacters:pair.text length:2];
        BOOL shown = NO;
        for (Candidate *item in page) {
            if ([item.text isEqual:word]) { shown = YES; break; }
        }
        if (shown) continue;
        NSArray *next = placeCandidate(list, word, key.length, slot);
        if (next == list) continue;
        list = next;
        if (--room == 0) break;
        slot = MIN(list.count, MAX(slot + 1, 5u));
    }
    // Keep the first selectable cut on even the smallest page.
    if (prefix == 4 && prefix < visible && list[prefix] != page[prefix]) {
        Candidate *cut = page[prefix];
        list = placeCandidate(list, cut.text, cut.consumed, prefix);
    }
    return list;
}

// Score the four characters in order, including the boundary between words.
// Prefer balanced cuts on close scores. Repeated joins share one model slot.
static void expandInitialPairs(Engine *engine, NSData *pairs, NSString *key,
                               NSMutableOrderedSet<NSString *> *pool) {
    qp_readings::Transitions transitions(pairs);
    struct Join { int cost, cut; NSUInteger left, right; };
    std::vector<Join> joins;
    joins.reserve(24 * 24 + 2 * 8 * 8);
    NSArray<NSString *> *heads[4], *tails[4];
    for (int cut : {2, 1, 3}) {
        heads[cut] = [engine segmentWordsForInitials:[key substringToIndex:cut]];
        tails[cut] = [engine segmentWordsForInitials:[key substringFromIndex:cut]];
        if (!heads[cut].count || !tails[cut].count) continue;
        struct Tail { unichar first; int cost; };
        std::vector<Tail> ends;
        ends.reserve(tails[cut].count);
        for (NSString *word in tails[cut]) {
            unichar t[3];
            [word getCharacters:t range:NSMakeRange(0, 4 - cut)];
            int cost = 0;
            for (int j = 1; j < 4 - cut; ++j) cost += transitions.cost(t[j-1], t[j]);
            ends.push_back({t[0], cost});
        }
        for (NSUInteger i = 0; i < heads[cut].count; ++i) {
            unichar t[3];
            [heads[cut][i] getCharacters:t range:NSMakeRange(0, cut)];
            int head = transitions.cost(0, t[0]) + (cut == 2 ? 0 : 6);
            for (int j = 1; j < cut; ++j) head += transitions.cost(t[j-1], t[j]);
            for (NSUInteger j = 0; j < ends.size(); ++j) {
                int join = transitions.cost(t[cut-1], ends[j].first);
                joins.push_back({head + join + ends[j].cost + 3 * int(i + j), cut, i, j});
            }
        }
    }
    auto worse = [](const Join &a, const Join &b) {
        if (a.cost != b.cost) return a.cost > b.cost;
        if (a.cut != b.cut) return a.cut > b.cut;
        return a.left != b.left ? a.left > b.left : a.right > b.right;
    };
    std::make_heap(joins.begin(), joins.end(), worse);
    const NSUInteger limit = MIN(pool.count + 8, 40u);
    while (!joins.empty() && pool.count < limit) {
        const Join &best = joins.front();
        [pool addObject:[heads[best.cut][best.left] stringByAppendingString:tails[best.cut][best.right]]];
        std::pop_heap(joins.begin(), joins.end(), worse);
        joins.pop_back();
    }
}
#endif

static NSArray<Candidate *> *rerank(Engine *engine, LocalRank *model, NSString *context,
                                    NSString *key, NSArray<Candidate *> *list, BOOL *strongContext
#ifdef QP_NATIVE_ONLY
                                    , const qp_variant::Channel *channel = nullptr,
                                    NSDictionary<NSString *, NSArray *> *learnedPhrases = nil
#endif
                                    ) {
    if (list.firstObject.customWord || list.firstObject.modelName) return list;
#ifdef QP_NATIVE_ONLY
    if (!context.length && model.network && model.network->modern &&
        list.firstObject.text.length == 2 && list.firstObject.consumed == key.length &&
        !list.firstObject.personalName && !list.firstObject.composedInitials &&
        key.length >= 3 && key.length <= 12) {
        NSArray<Candidate *> *res = rankTwoCharUncontextualized(engine, model, key, list, channel);
        if (res.firstObject != list.firstObject && !res.firstObject.corrected) {
            BOOL hasRep = NO;
            for (NSUInteger ri = 1; ri < key.length; ++ri) {
                if ([key characterAtIndex:ri] == [key characterAtIndex:ri - 1]) { hasRep = YES; break; }
            }
            if (!hasRep && strongContext) *strongContext = YES;
        }
        return res;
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
    if (!context.length && list.firstObject.personalName && list.firstObject.text.length>=3
#ifdef QP_NATIVE_ONLY
        && !learnedPhrases.count
#endif
        ) return list;
    // In context, compare a two-character compound as a whole. Ranking
    // only its second character locks in a possibly incorrect first one.
    if (list.firstObject.sentencePrefixLength && !(context.length && list.firstObject.text.length==2))
#ifdef QP_NATIVE_ONLY
        return rankSentences(engine,model,context,key,list,channel,learnedPhrases,strongContext);
#else
        return rankSentences(engine,model,context,key,list);
#endif
    if (!context.length && !list.firstObject.corrected && !list.firstObject.composedInitials &&
        (list.firstObject.text.length==3 || list.firstObject.text.length==4) &&
        [key rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"aeiouv"]].location!=NSNotFound) {
        BOOL hasHomophone=NO;
#ifdef QP_NATIVE_ONLY
        if (learnedPhrases.count > 0) hasHomophone = YES;
#endif
        for (NSUInteger i=1; i<list.count && !hasHomophone; ++i) {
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
#ifdef QP_NATIVE_ONLY
            if (fullSyls) return rankSentences(engine,model,context,key,list,channel,learnedPhrases,strongContext);
#else
            if (fullSyls) return rankSentences(engine,model,context,key,list);
#endif
        }
    }
#ifdef QP_NATIVE_ONLY
    if (learnedPhrases.count > 0 && !list.firstObject.corrected && !list.firstObject.composedInitials &&
        list.firstObject.text.length >= 3 && list.firstObject.text.length <= 16 &&
        [key rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"aeiouv"]].location != NSNotFound) {
        NSArray<NSString *> *syls = [engine syllables:key];
        if (syls.count == list.firstObject.text.length) {
            return rankSentences(engine, model, context, key, list, channel, learnedPhrases, strongContext);
        }
    }
#endif
    NSString *first=list.firstObject.text;
    NSMutableOrderedSet<NSString *> *pool=[NSMutableOrderedSet orderedSetWithArray:complete(list,key.length,16,NO)];
    const BOOL pureNoVowel = [key rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"aeiouv"]].location == NSNotFound;
    if (pureNoVowel && key.length >= 3 && key.length <= 8 && first.length == key.length) {
        for (NSString *pw in [engine pureInitialPhrasesForInput:key limit:8]) {
            if (pool.count < 24) [pool addObject:pw];
        }
    }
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
    const BOOL pureInitContest = pureNoVowel && first.length == key.length && key.length >= 3 && key.length <= 8 &&
                                 list.firstObject.composedInitials && pool.count >= 2;
#if TARGET_OS_OSX
    // Dictionary hits can also have competing readings for the same initials.
    // Score these short lists without changing the dictionary winner.
    const BOOL dictionaryInitials = !context.length && pureNoVowel && first.length == key.length &&
        key.length >= 3 && key.length <= 4 && !list.firstObject.composedInitials &&
        !list.firstObject.corrected && pool.count >= 2;
    if (!context.length && !sameHead && !pureInitContest && !dictionaryInitials) return list;
#else
    if (!context.length && !sameHead && !pureInitContest) return list;
#endif
    // Speculative pairs may compete for alternatives, never change Space.
    const NSUInteger originalCount = pool.count;
#if TARGET_OS_OSX && defined(QP_NATIVE_ONLY)
    if (!context.length && key.length == 4 && (pureInitContest || dictionaryInitials) &&
        list.firstObject.consumed == 4 && !list.firstObject.corrected && model.pairs)
        expandInitialPairs(engine, model.pairs, key, pool);
#endif
    ExtraReading extra;
    NSArray<NSNumber *> *scores=scoreReadings(engine,model,context,key,list.firstObject,pool.array,extra);
    if (scores.count!=pool.count) return list;
    NSUInteger best=bestIndex(scores, originalCount);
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
#if TARGET_OS_OSX
    if (!best && !pureInitContest && !dictionaryInitials) return extra.apply(list,key.length);
#else
    if (!best) return extra.apply(list,key.length);
#endif

    double lead=scores[best].doubleValue-scores[0].doubleValue;
    BOOL promote=context.length ? lead>=0.2 : (list.firstObject.composedInitials && lead>=(sameHead ? 0.55 : 0.72));
    NSUInteger target=promote ? 0 : 1;
#if TARGET_OS_OSX
    if (dictionaryInitials) best = 0; // Keep the first three dictionary choices stable.
#endif
    if (best) list = placeCandidate(list,pool[best],key.length,target);
#if TARGET_OS_OSX
    if ((pureInitContest || dictionaryInitials) && !context.length && list.count >= 2) {
        // Reuse scores already computed for the initials, without another inference.
        NSMutableArray<NSNumber *> *order = [NSMutableArray array];
        NSUInteger start = dictionaryInitials ? MIN(list.count,3u) : 2;
        NSArray *kept = [[list subarrayWithRange:NSMakeRange(0,start)] valueForKey:@"text"];
        for (NSUInteger i = 0; i < pool.count; ++i)
            if (pool[i].length == key.length && ![kept containsObject:pool[i]])
                [order addObject:@(i)];
        [order sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
            return [scores[b.unsignedIntegerValue] compare:scores[a.unsignedIntegerValue]];
        }];
        for (NSUInteger i = 0; i < MIN(order.count, 4u); ++i) {
            NSUInteger index = order[i].unsignedIntegerValue;
            list = placeCandidate(list, pool[index], key.length, i + start, index >= originalCount);
        }
    }
#endif
    return extra.apply(list,key.length);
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
- (NSUInteger)lateRankingWindowMilliseconds {
    return 60;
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
#if TARGET_OS_IOS || defined(QP_ENABLE_T9)
    t9 = isT9Key(key);
#endif
    BOOL ordinary = NO;
    BOOL variants = NO;
#if TARGET_OS_IOS || defined(QP_ENABLE_T9)
    if (t9) {
        ordinary = items.count >= 1 && items.firstObject.consumed == key.length &&
                   han(items.firstObject.text) && (context.length > 0 || key.length >= 3);
    } else
#endif
    {
        ordinary=items.count>=2 && items.firstObject.consumed==key.length && han(items.firstObject.text);
        if (!items.firstObject.sentencePrefixLength) {
            BOOL twoCharCorrectedModern = NO;
            BOOL twoCharHomophoneModern = NO;
            BOOL threeFourHomophoneModern = NO;
#ifdef QP_NATIVE_ONLY
            twoCharCorrectedModern = !context.length && items.firstObject.corrected &&
                                     items.firstObject.text.length == 2 &&
                                     !items.firstObject.personalName && !items.firstObject.composedInitials &&
                                     key.length >= 3 && key.length <= 12;
            if (!context.length && !items.firstObject.corrected && !items.firstObject.personalName &&
                !items.firstObject.composedInitials && items.firstObject.text.length == 2 &&
                key.length >= 3 && key.length <= 12) {
                for (NSUInteger i = 1; i < items.count; ++i) {
                    Candidate *c = items[i];
                    if (!c.corrected && !c.personalName && !c.composedInitials && c.consumed == key.length &&
                        c.text.length == 2 && (!c.sentencePrefixLength || c.shortFullWord)) {
                        twoCharHomophoneModern = YES;
                        break;
                    }
                }
            }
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
            const BOOL hasLearnedSnapshot = state != nil && state.learnedPhrases.count > 0 &&
                                            items.firstObject.text.length >= 3 && items.firstObject.text.length <= 16;
            const BOOL threeCharPureInit = !context.length && key.length == 3 &&
                                           items.firstObject.text.length == 3 &&
                                           [key rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"aeiouv"]].location == NSNotFound;
            // With no context, only equal-length initial sequences (or a corrected 2-char / 2-4 char homophone check)
            // reach the scorer below. A single uncontested direct word already has its lexical rank.
            if (key.length>(context.length ? 32u : (hasLearnedSnapshot ? 54u : 24u)) || (!context.length && !twoCharCorrectedModern &&
                !twoCharHomophoneModern && !threeFourHomophoneModern && !hasLearnedSnapshot && !threeCharPureInit &&
                (key.length<4 || key.length>8 || items.firstObject.text.length!=key.length ||
                 items.firstObject.personalName))) ordinary=NO;
        }
        BOOL interiorShortAscii = NO;
#ifdef QP_NATIVE_ONLY
        interiorShortAscii = items.firstObject.consumed==key.length && !items.firstObject.rawLetters &&
                             qp_variant::hasAccidentalInteriorAscii(items.firstObject.text);
#endif
        variants=self.supportsVariants && key.length>=3 && key.length<=54u &&
            !items.firstObject.personalName && (items.firstObject.consumed!=key.length ||
            items.firstObject.rawLetters || interiorShortAscii ||
            (items.firstObject.text.length<=16 && han(items.firstObject.text)));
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
    NSDictionary<NSString *, NSArray *> *learnedSnapshot = state ? [state.learnedPhrases copy] : nil;
    void (^publish)(NSArray<Candidate *> *, BOOL) = nil;
    if (state) publish = state.lateRanking;
    const uint64_t ticket=state ? state->request.load() : 0;
    const auto expires=qp_native::Decode::Clock::now()+std::chrono::milliseconds([self lateRankingWindowMilliseconds]);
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
#if TARGET_OS_IOS || defined(QP_ENABLE_T9)
        NSArray<Candidate *> *localResult = !run ? items
            : (t9 ? rerankT9(self->_fragments,self->_model,context,key,items,&localStrong,self->_channel.get())
                  : rerank(self->_fragments,self->_model,context,key,items,&localStrong,self->_channel.get(),learnedSnapshot));
#else
        NSArray<Candidate *> *localResult = !run ? items
            : rerank(self->_fragments,self->_model,context,key,items,&localStrong,self->_channel.get(),learnedSnapshot);
#endif
#else
#if TARGET_OS_IOS || defined(QP_ENABLE_T9)
        NSArray<Candidate *> *localResult = !run ? items
            : (t9 ? rerankT9(self->_fragments,self->_model,context,key,items,&localStrong)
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
#if TARGET_OS_OSX
        if (net && net->modern && !context.length && !t9)
            localResult = completeTwoSyllables(self->_fragments, self->_model, key, localResult);
#endif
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
