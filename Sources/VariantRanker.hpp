#pragma once
#include "VariantSearch.hpp"

// Only the winning whole reading is inserted. Real offsets, prefix choices,
// user learning and final pagination are still owned by the normal session.
namespace qp_variant {
inline std::unique_ptr<Channel> load(NSString *folder,Model &model) {
    auto read=[&](NSString *name) {
        return [NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:name]
                                      options:NSDataReadingMappedIfSafe error:nil];
    };
    NSData *data=read(@"variants.qpv");
    if (!data || data.length>1024*1024) return {};
    NSData *metadata=read(@"model.json");
    id meta=metadata ? [NSJSONSerialization JSONObjectWithData:metadata options:0 error:nil] : nil;
    if (![meta isKindOfClass:NSDictionary.class]) return {};
    try {
        auto channel=std::make_unique<Channel>(data,meta,model);
        channel->index.prepare(model);
        return channel;
    }
    catch (const std::exception &) { return {}; }
}

inline NSArray<NSString *> *pool(Engine *engine,NSString *input,NSArray<Candidate *> *items,NSUInteger limit) {
    NSMutableOrderedSet<NSString *> *unique=[NSMutableOrderedSet orderedSet];
    for (Candidate *c in items) {
        if (c.consumed==input.length && !c.personalName && c.text.length<=12 && han(c.text))
            [unique addObject:c.text];
        if (unique.count>=limit) break;
    }
    if (unique.count<limit && items.firstObject.consumed==input.length && items.firstObject.sentencePrefixLength) {
        for (NSString *s in [engine sentenceAlternatives:input]) {
            if (s.length<=12 && han(s)) [unique addObject:s];
            if (unique.count>=limit) break;
        }
    }
    return unique.array;
}

enum class Source { direct, edit, expansion, beam };
struct Option {
    NSString *text;
    Source source;
    double evidence;
};

inline NSArray<Candidate *> *promote(NSArray<Candidate *> *list,NSUInteger consumed,
                                    NSString *winner,Source source) {
    if (!winner || ([winner isEqual:list.firstObject.text] && list.firstObject.consumed==consumed)) return list;
    for (Candidate *item in list) {
        if (![item.text isEqual:winner]) continue;
        // Never turn a partial choice with the same text into a whole pick.
        if (item.consumed!=consumed) return list;
        return placeCandidate(list,winner,consumed,0);
    }
    Candidate *item=[Candidate new];
    item.text=winner;
    item.consumed=consumed;
    item.corrected=source==Source::edit;
    item.composedInitials=source==Source::expansion || source==Source::beam;
    NSMutableArray *ranked=[list mutableCopy];
    [ranked insertObject:item atIndex:0];
    return ranked;
}

inline NSArray<Candidate *> *rank(const Channel &channel,Model &net,Engine *literal,
                                 NSString *input,NSArray<Candidate *> *items,NSArray<Candidate *> *base,
                                 bool allowEdits,std::unique_ptr<SearchState> *cache) {
    auto cancelled=[&]() { return net.prefix && net.prefix->abandoned.load(std::memory_order_relaxed); };
    Candidate *first=base.firstObject;
    const bool full=first.consumed==input.length;
    if (!literal || first.personalName || first.modelName || first.customWord || cancelled()) return base;
    if (full && !first.rawLetters && (!han(first.text) || first.text.length>10)) return base;
    const Key key=input.UTF8String;
    auto p=channel.classify(key);
    const auto &index=channel.index;
    const double abbr=p.abbr(),error=p.error();
    if (full && (p.modes[0]>=.75 || (first.text.length<=4 &&
            (abbr>=.35 || index.matches(first.text,key,true))))) return base;
    if ((!allowEdits || error<.07) && abbr<.65) return base;
    NSString *original=full && !first.rawLetters ? first.text : nil;
    std::vector<Option> options;
    if (abbr>.78) {
        NSMutableOrderedSet<NSString *> *direct=[NSMutableOrderedSet orderedSet];
        NSUInteger shown=0;
        for (Candidate *item in QPCandidatesForDisplay(base,input.length)) {
            if (item.consumed==input.length && item.text.length<=16 && han(item.text) &&
                !item.personalName) [direct addObject:item.text];
            if (++shown==PageSize) break;
        }
        for (NSString *word in pool(literal,input,items,10)) [direct addObject:word];
        for (NSUInteger j=0;j<std::min<NSUInteger>(direct.count,PageSize);j++) {
            NSString *word=direct[j];
            if (word.length>=3 && (!original || word.length==original.length))
                options.push_back({word,Source::direct,-.32*std::log1p(double(j))-.65});
        }
    }
    auto extend=[&](const Options &proposals,bool edit) {
        for (const auto &[fixed,prob]:proposals) {
            if (cancelled()) return;
            if (edit ? error*prob<.012 : prob<1e-6) continue;
            double evidence=edit ?
                .62*std::log(error/std::max(1.-error,.03))+.66*std::log(std::max(1e-6,prob)) :
                .30*std::log(prob)+.9*p.modes[2];
            NSString *query=@(fixed.c_str());
            NSUInteger j=0;
            for (NSString *s in pool(literal,query,[literal lookup:query],5)) {
                if (s.length<2 || s.length>8 || !index.matches(s,fixed,false)) continue;
                if (s.length>=3) options.push_back({s,edit ? Source::edit : Source::expansion,
                                                   evidence-.7*std::log1p(double(j))});
                ++j;
            }
        }
    };
    if (allowEdits && error>=.07) {
        channel.repairs(key,p);
        extend(p.edits,true);
    }
    if (abbr>=.65 && !cancelled()) {
        channel.expansions(key,p);
        extend(p.expansions,false);
    }
    auto paths=(!original || original.length>=3) ? segments(key,p,index) : std::vector<Path>{};
    if ((paths.empty() && options.empty()) || cancelled()) return base;

    NSMutableOrderedSet<NSString *> *words=[NSMutableOrderedSet orderedSet];
    if (original) [words addObject:original];
    for (const auto &item:options) [words addObject:item.text];
    if (paths.empty() && words.count==(original ? 1u : 0u)) return base;
    NSMutableDictionary<NSString *,NSNumber *> *scores=[NSMutableDictionary dictionary];
    // At most 1 + 8 + 6*5 unique strings. Avoid a large unshared tree.
    for (NSUInteger i=0;i<words.count;i+=16) {
        auto chunk=[words.array subarrayWithRange:NSMakeRange(i,std::min<NSUInteger>(16,words.count-i))];
        NSArray *values=net.scores(chunk,@"");
        if (values.count!=chunk.count) return base;
        for (NSUInteger j=0;j<chunk.count;j++) scores[chunk[j]]=values[j];
    }
    const double prior=original ? scores[original].doubleValue : -7.25;
    double top=-INFINITY;
    NSString *winner=nil;
    Source source=Source::direct;
    auto offer=[&](NSString *s,double score,double evidence,Source kind) {
        NSUInteger n=std::min<NSUInteger>(8,original ? std::min(original.length,s.length) : s.length);
        double gain=(score-prior)*std::pow(double(n),.80)+evidence;
        if (gain>top) { top=gain; winner=s; source=kind; }
    };
    for (const auto &item:options) {
        const double score=scores[item.text].doubleValue;
        if (item.source==Source::direct || score>=-7.5)
            offer(item.text,score,item.evidence,item.source);
    }
    if (!paths.empty() && !cancelled()) {
        std::unique_ptr<SearchState> transient;
        auto &state=cache ? *cache : transient;
        if (!state) state=std::make_unique<SearchState>();
        state->run(paths,index,net,[&](NSString *s,double score,double cost) {
            offer(s,score,.55*cost+1.,Source::beam);
        });
    }
    return top>=2. ? promote(base,input.length,winner,source) : base;
}
} // namespace qp_variant
