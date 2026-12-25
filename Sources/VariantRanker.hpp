#pragma once
#include "VariantSearch.hpp"
#include <climits>

// Single-model noisy-channel spelling repair and abbreviation ranking.
// Deterministic syllable/keyboard proposals -> dictionary lookup -> 8M LM comparison.
// Only the winning whole reading is inserted; real offsets, prefix choices,
// user learning and final pagination remain owned by the normal session.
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

enum class Source { direct, edit, beam };
enum class EditKind { phonetic, repeat, swap, adjacent, insert, omit };

struct RepairProposal {
    Key spelling;
    EditKind kind;
    int lexCost;
};

struct Option {
    NSString *text;
    Source source;
    double evidence;
};

inline bool isAdjacentKey(char a,char b) {
    static constexpr const char *kAdj[26]={
        "qwsz","vghn","xdfv","serfcx","wrsd","drtgvc","ftyhbv","gyujnb",
        "uojk","huikmn","jiolm","kop","njk","bhjm","ipkl","ol","wa",
        "etdf","awedxz","ryfg","yihj","cfgb","qeas","zsdc","tugh","asx"
    };
    if (a<'a' || a>'z' || b<'a' || b>'z') return false;
    return std::strchr(kAdj[a-'a'],b)!=nullptr;
}

inline const char *adjacentKeys(char a) {
    static constexpr const char *kAdj[26]={
        "qwsz","vghn","xdfv","serfcx","wrsd","drtgvc","ftyhbv","gyujnb",
        "uojk","huikmn","jiolm","kop","njk","bhjm","ipkl","ol","wa",
        "etdf","awedxz","ryfg","yihj","cfgb","qeas","zsdc","tugh","asx"
    };
    return (a>='a' && a<='z') ? kAdj[a-'a'] : "";
}

inline bool isPhoneticInsertOrDelete(const char *s,size_t n,size_t pos,char ch,bool inserting) {
    // Check h after z/c/s (retroflex confusion) or g after an/en/in (nasal confusion).
    if (ch=='h' && pos>0) {
        const char prev=s[pos-1];
        if (prev=='z' || prev=='c' || prev=='s') return true;
    }
    if (ch=='g' && pos>=2 && s[pos-1]=='n') {
        const char prev2=s[pos-2];
        if (prev2=='a' || prev2=='e' || prev2=='i') {
            // Avoid mistaking e.g. 'ang' + vowel when deleting? canParse validates syllable structure.
            (void)n; (void)inserting;
            return true;
        }
    }
    return false;
}

inline int lexBias(EditKind k) {
    switch (k) {
        case EditKind::phonetic: return 0;
        case EditKind::repeat:   return 0;
        case EditKind::swap:     return 20;
        case EditKind::adjacent: return 60;
        case EditKind::insert:   return 60;
        case EditKind::omit:     return 120;
    }
}

inline double repairEvidence(EditKind k,bool parseable) {
    if (!parseable) {
        // Input is not valid full pinyin; a 1-edit full spelling is strongly
        // preferred over an accidental fallback abbreviation.
        switch (k) {
            case EditKind::phonetic: return 1.9;
            case EditKind::repeat:   return 2.0;
            case EditKind::swap:     return 1.8;
            case EditKind::adjacent: return 1.4;
            case EditKind::insert:   return 1.4;
            case EditKind::omit:     return 0.6;
        }
    }
    // Parseable input already has a valid literal reading; require a clear LM gain.
    // (top >= 2.0 means total LM gain must exceed 2.0 - evidence.)
    switch (k) {
        case EditKind::phonetic: return -0.4;
        case EditKind::repeat:   return 0.0;
        case EditKind::swap:     return -0.8;
        case EditKind::adjacent: return -1.8;
        case EditKind::insert:   return -1.4;
        case EditKind::omit:     return -2.4;
    }
}

inline std::vector<RepairProposal> proposeRepairs(const Key &key,const Readings &index,
                                                  Engine *literal,bool parseable,
                                                  uint64_t leftMask,uint64_t rightMask) {
    const size_t n=key.size();
    size_t lo=0, hi=n;
    if (!parseable) {
        const size_t maxL=63-size_t(__builtin_clzll(leftMask));
        const size_t minR=size_t(__builtin_ctzll(rightMask));
        if (minR>maxL+13) return {};
        lo=minR>7 ? minR-7 : 0;
        hi=std::min(n,maxL+6);
    }

    std::map<Key,EditKind> unique;
    auto record=[&](const char *buf,size_t len,EditKind kind) {
        if (len<2 || len>MaxInput) return;
        if (!index.canParse(buf,len)) return;
        Key cand(buf,len);
        if (cand==key) return;
        auto it=unique.find(cand);
        if (it==unique.end() || int(kind)<int(it->second)) unique[std::move(cand)]=kind;
    };

    char buf[MaxInput+2];
    const char *raw=key.c_str();

    // 1. Single-character deletion (phonetic h/g drop, repeated key, or neighbor insert)
    for (size_t i=lo;i<hi;i++) {
        const bool phon=isPhoneticInsertOrDelete(raw,n,i,raw[i],false);
        const bool rep=(i>0 && raw[i]==raw[i-1]) || (i+1<n && raw[i]==raw[i+1]);
        const bool ins=(i>0 && isAdjacentKey(raw[i],raw[i-1])) ||
                       (i+1<n && isAdjacentKey(raw[i],raw[i+1]));
        if (!phon && !rep && !ins && parseable) continue;
        EditKind kind=phon ? EditKind::phonetic : (rep ? EditKind::repeat : EditKind::insert);
        std::memcpy(buf,raw,i);
        std::memcpy(buf+i,raw+i+1,n-i-1);
        record(buf,n-1,kind);
    }

    // 2. Adjacent character swap
    for (size_t i=lo;i+1<hi && i+1<n;i++) {
        if (raw[i]==raw[i+1]) continue;
        std::memcpy(buf,raw,n);
        std::swap(buf[i],buf[i+1]);
        record(buf,n,EditKind::swap);
    }

    // 3. Keyboard-adjacent substitution
    for (size_t i=lo;i<hi;i++) {
        std::memcpy(buf,raw,n);
        for (const char *p=adjacentKeys(raw[i]);*p;++p) {
            buf[i]=*p;
            record(buf,n,EditKind::adjacent);
        }
    }

    // 4. Single-character insertion (phonetic h/g add, or omitted key)
    const size_t insHi=std::min(n,hi);
    for (size_t i=lo;i<=insHi;i++) {
        std::memcpy(buf,raw,i);
        std::memcpy(buf+i+1,raw+i,n-i);
        for (char c='a';c<='z';c++) {
            const bool phon=isPhoneticInsertOrDelete(raw,n,i,c,true);
            buf[i]=c;
            record(buf,n+1,phon ? EditKind::phonetic : EditKind::omit);
        }
    }

    if (unique.empty()) return {};

    const int origCost=parseable ? [literal fullPathCost:raw length:int(n)] : INT_MAX;
    if (parseable && origCost<680) return {};
    std::vector<RepairProposal> phonetics, keyboards;
    for (const auto &[cand,kind]:unique) {
        const int cost=[literal fullPathCost:cand.c_str() length:int(cand.size())];
        if (cost==INT_MAX) continue;
        if (kind==EditKind::phonetic) {
            if (parseable && origCost!=INT_MAX && cost>origCost+40) continue;
            phonetics.push_back({cand,kind,cost});
        } else {
            if (parseable && origCost!=INT_MAX) {
                // On already-parseable full pinyin, only consider keyboard edits that
                // genuinely improve lexical segmentation (or fix a doubled letter).
                const int maxCost=(kind==EditKind::repeat) ? origCost+350 :
                                  (kind==EditKind::swap)   ? origCost-100 :
                                  (kind==EditKind::omit)   ? origCost-550 : origCost-300;
                if (cost>maxCost) continue;
            }
            keyboards.push_back({cand,kind,cost});
        }
    }

    auto rankByLex=[](const RepairProposal &a,const RepairProposal &b) {
        const int sa=a.lexCost+lexBias(a.kind), sb=b.lexCost+lexBias(b.kind);
        return sa!=sb ? sa<sb : a.spelling<b.spelling;
    };
    std::sort(phonetics.begin(),phonetics.end(),rankByLex);
    std::sort(keyboards.begin(),keyboards.end(),rankByLex);

    std::vector<RepairProposal> result;
    if (!parseable) {
        result=std::move(phonetics);
        result.insert(result.end(),keyboards.begin(),keyboards.end());
        std::sort(result.begin(),result.end(),rankByLex);
        if (result.size()>4) result.resize(4);
    } else {
        const size_t np=std::min<size_t>(phonetics.size(),2);
        const size_t nk=std::min<size_t>(keyboards.size(),1);
        result.reserve(np+nk);
        result.insert(result.end(),phonetics.begin(),phonetics.begin()+np);
        result.insert(result.end(),keyboards.begin(),keyboards.begin()+nk);
    }
    return result;
}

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
    item.composedInitials=source==Source::beam;
    NSMutableArray *ranked=[list mutableCopy];
    [ranked insertObject:item atIndex:0];
    return ranked;
}

inline NSArray<Candidate *> *rank(const Channel &channel,Model &net,Engine *literal,
                                 NSString *context,NSString *input,NSArray<Candidate *> *items,
                                 NSArray<Candidate *> *base,bool allowEdits,
                                 std::unique_ptr<SearchState> *cache) {
    auto cancelled=[&]() { return net.prefix && net.prefix->abandoned.load(std::memory_order_relaxed); };
    Candidate *first=base.firstObject;
    const bool full=first.consumed==input.length;
    if (!literal || first.personalName || first.modelName || first.customWord || cancelled()) return base;
    if (full && !first.rawLetters && (!han(first.text) || first.text.length>10)) return base;
    // Protect complete 2-character words (literal or already repaired by Engine).
    if (full && !first.rawLetters && first.text.length<=2) return base;

    const Key key=input.UTF8String;
    const auto &index=channel.index;
    uint64_t leftMask=0, rightMask=0;
    index.reachMasks(key.c_str(),key.size(),leftMask,rightMask);
    const bool parseable=((leftMask>>key.size())&1)!=0;

    // Protect short exact abbreviations (3-4 chars matching the shortened input).
    if (full && !first.rawLetters && first.text.length<=4 && index.matches(first.text,key,true))
        return base;
    if (parseable && !allowEdits) return base;

    NSString *original=full && !first.rawLetters ? first.text : nil;
    std::vector<Option> options;
    bool hasStrongEditKind=false;

    if (!parseable) {
        NSMutableOrderedSet<NSString *> *direct=[NSMutableOrderedSet orderedSet];
        NSUInteger shown=0;
        for (Candidate *item in QPCandidatesForDisplay(base,input.length)) {
            if (item.consumed==input.length && item.text.length<=16 && han(item.text) &&
                !item.personalName) [direct addObject:item.text];
            if (++shown==PageSize) break;
        }
        for (NSString *word in QPCompleteCandidates(literal,input,items,10)) [direct addObject:word];
        for (NSUInteger j=0;j<std::min<NSUInteger>(direct.count,PageSize);j++) {
            NSString *word=direct[j];
            if (word.length>=3 && (!original || word.length==original.length))
                options.push_back({word,Source::direct,-.32*std::log1p(double(j))-.65});
        }
    }

    if (allowEdits && !cancelled()) {
        auto proposals=proposeRepairs(key,index,literal,parseable,leftMask,rightMask);
        for (size_t idx=0;idx<proposals.size();++idx) {
            if (cancelled()) return base;
            const auto &prop=proposals[idx];
            if (!parseable && prop.kind!=EditKind::omit) hasStrongEditKind=true;
            const double ev=repairEvidence(prop.kind,parseable);
            // Give more homophone slots to the highest-ranked lexical repairs.
            const NSUInteger perProp=parseable ? 3 : (idx<2 ? 5 : 3);
            NSString *query=@(prop.spelling.c_str());
            NSUInteger j=0;
            for (NSString *s in QPCompleteCandidates(literal,query,[literal lookup:query],perProp)) {
                if (s.length<2 || s.length>10 || !index.matches(s,prop.spelling,false)) continue;
                if (s.length>=3) options.push_back({s,Source::edit,ev-.60*std::log1p(double(j))});
                ++j;
            }
        }
    }

    const bool tryAbbrev=!parseable && !first.corrected && (!original || original.length>=3);
    auto paths=tryAbbrev ? segments(key,index) : std::vector<Path>{};
    if ((paths.empty() && options.empty()) || cancelled()) return base;

    NSMutableOrderedSet<NSString *> *words=[NSMutableOrderedSet orderedSet];
    if (original) [words addObject:original];
    for (const auto &item:options) {
        if (words.count>=16) break;
        [words addObject:item.text];
    }
    if (paths.empty() && words.count==(original ? 1u : 0u)) return base;

    NSMutableDictionary<NSString *,NSNumber *> *scores=[NSMutableDictionary dictionary];
    if (words.count) {
        NSArray *values=net.scores(words.array,context ?: @"");
        if (values.count!=words.count) return base;
        for (NSUInteger j=0;j<words.count;j++) scores[words[j]]=values[j];
    }

    // Use a single consistent length scale per query so longer candidates
    // (e.g. an extra hallucinated syllable from omit/beam) never get an
    // artificial multiplier advantage over a shorter exact repair.
    NSUInteger refLen=original ? original.length : 8;
    for (const auto &item:options) {
        if (scores[item.text] && item.source==Source::edit)
            refLen=std::min(refLen,item.text.length);
    }
    if (refLen==8 && !paths.empty()) refLen=paths.front().second.size();
    const double scale=std::pow(double(std::clamp<NSUInteger>(refLen,3,8)),.80);

    const double prior=original ? scores[original].doubleValue : -7.25;
    double top=-INFINITY, bestEditScore=-INFINITY;
    NSString *winner=nil;
    Source source=Source::direct;
    auto offer=[&](NSString *s,double score,double evidence,Source kind) {
        double gain=(score-prior)*scale+evidence;
        if (gain>top) { top=gain; winner=s; source=kind; }
    };
    for (const auto &item:options) {
        NSNumber *val=scores[item.text];
        if (!val) continue;
        const double score=val.doubleValue;
        if (item.source==Source::edit && score>bestEditScore) bestEditScore=score;
        if (item.source==Source::direct || score>=-7.5)
            offer(item.text,score,item.evidence,item.source);
    }
    // If a high-confidence non-omit 1-edit repair already produced a fluent
    // Chinese sentence, skip abbreviation beam search (saves latency and
    // prevents beam from hallucinating extra syllables over a typo).
    const bool skipBeam=hasStrongEditKind && source==Source::edit && bestEditScore>=-4.6 && top>=3.2;
    if (!paths.empty() && !skipBeam && !cancelled()) {
        std::unique_ptr<SearchState> transient;
        auto &state=cache ? *cache : transient;
        if (!state) state=std::make_unique<SearchState>();
        const double beamBase=hasStrongEditKind ? 0.65 : 0.85;
        state->run(paths,index,net,[&](NSString *s,double score,double cost) {
            offer(s,score,.55*cost+beamBase,Source::beam);
        });
    }
    return top>=2. ? promote(base,input.length,winner,source) : base;
}
} // namespace qp_variant
