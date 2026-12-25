#pragma once

// Called only on the ranker's serial worker. All options here are literal
// readings from the mapped dictionary. The table suggests prefixes, while the
// same 8M forward pass decides whether any new reading should be shown.
namespace qp_readings {
constexpr int breadth=8, beam=16, proposals=6, endings=32;
constexpr size_t nodeLimit=55;
struct Letters {
    unichar chars[endings]{};
    uint16_t ids[endings]{};
    int count=0;
    int find(CandidateTree::Id token) const {
        for (int i=0; i<count; ++i) if (ids[i]==token) return i;
        return -1;
    }
};

static bool letters(Engine *engine, LocalRank *model, NSString *part, Letters &out) {
    NSData *cached=model.syllableCache[part];
    if (cached) {
        std::memcpy(&out,cached.bytes,sizeof(out));
        return true;
    }
    const auto &ids=model.network->ids;
    for (Candidate *c in [engine characters:part]) {
        if (c.text.length!=1) continue;
        unichar ch=[c.text characterAtIndex:0];
        auto id=ids[ch];
        if (id<4 || out.find(id)>=0) continue;
        out.chars[out.count]=ch;
        out.ids[out.count++]=id;
        if (out.count==endings) break;
    }
    if (!out.count) return false;
    // Never cache arbitrary input strings, only recognized single syllables.
    model.syllableCache[part]=[NSData dataWithBytes:&out length:sizeof(out)];
    return true;
}

// QPL1, checked by SHA-256 when the model is loaded. A row contains sorted
// (destination, cost) triples followed implicitly by a unigram backoff.
struct Transitions {
    static constexpr int count=0xa000-0x4e00;
    const uint32_t *rows;
    const uint8_t *start,*fallback,*edges;
    explicit Transitions(NSData *data) {
        rows=static_cast<const uint32_t *>(data.bytes)+2;
        start=reinterpret_cast<const uint8_t *>(rows+count+1);
        fallback=start+count;
        edges=fallback+count;
    }
    int cost(unichar prev,unichar next) const {
        int j=next-0x4e00, i=prev-0x4e00;
        if (j<0 || j>=count) return 255;
        if (i<0 || i>=count) return start[j];
        uint32_t lo=rows[i], hi=rows[i+1];
        while (lo<hi) {
            uint32_t mid=lo+(hi-lo)/2;
            const uint8_t *edge=edges+3*mid;
            int dest=edge[0]+256*edge[1];
            if (dest<j) lo=mid+1;
            else if (dest>j) hi=mid;
            else return edge[2];
        }
        return fallback[j];
    }
};

template<class Append>
static void prefixes(const Transitions &table, const Letters *parts, int n, unichar begin, Append add) {
    struct Path { int cost; unichar text[24]; };
    Path paths[2][beam]{};
    int live=1;
    for (int i=0; i<n; ++i) {
        auto *src=paths[i%2], *dst=paths[(i+1)%2];
        const auto &part=parts[i];
        int kept=0;
        // Different prefixes often end in the same character.
        unichar previous[beam];
        int costs[beam][breadth], rows=0;
        for (int a=0; a<live; ++a) {
            const auto &path=src[a];
            unichar prev=i ? path.text[i-1] : begin;
            int row=0;
            while (row<rows && previous[row]!=prev) ++row;
            int choices=std::min(part.count,breadth);
            if (row==rows) {
                previous[rows++]=prev;
                for (int j=0; j<choices; ++j) costs[row][j]=table.cost(prev,part.chars[j]);
            }
            // Endings share a node. Only keep one representative of each
            // prefix here and score all its endings after inference.
            int first=0;
            if (i+1==n)
                first=std::min_element(costs[row],costs[row]+choices)-costs[row];
            for (int j=first; j<choices; ++j) {
                int cost=path.cost+costs[row][j];
                if (kept<beam || cost<dst[beam-1].cost) {
                    int k=kept<beam ? kept++ : beam-1;
                    while (k && dst[k-1].cost>cost) { dst[k]=dst[k-1]; --k; }
                    dst[k]=path;
                    dst[k].text[i]=part.chars[j];
                    dst[k].cost=cost;
                }
                if (i+1==n) break;
            }
        }
        live=kept;
    }
    for (int i=0; i<std::min(live,proposals); ++i) add(paths[n%2][i].text);
}

// Return nil only if the ordinary scorer should handle this request. An empty
// result means a failed inference and must never cause a second forward pass.
static NSArray<NSNumber *> *extend(Engine *engine, LocalRank *model, NSString *context,
                                   NSString *key, Candidate *first, NSArray<NSString *> *words,
                                   ExtraReading &extra) {
    int n=(int)first.text.length;
    if (!model.pairs || n<2 || n>24 || (n==2 && !context.length) || first.corrected ||
        first.personalName || first.customWord || first.composedInitials || first.consumed!=key.length ||
        ![words.firstObject isEqual:first.text]) return nil;
    for (NSString *word in words) if ((int)word.length!=n) return nil;
    uint64_t protectedWords=0;
    NSArray<NSString *> *sounds=[engine syllables:key longWords:&protectedWords];
    if ((int)sounds.count!=n) return nil;
    Letters parts[24];
    // The text model sees 都 without its pronunciation. Prefer the literal
    // du path unless the model strongly favors a missing o. Dictionary 都
    // (e.g. 首都) already has a spelling prior and stays unchanged.
    constexpr float omissionCost=2.f;
    uint32_t ambiguous=0;
    for (int j=0; j<n; ++j) {
        if (!letters(engine,model,sounds[j],parts[j])) return nil;
        if ([sounds[j] isEqual:@"du"] && [first.text characterAtIndex:j]!=u'都')
            ambiguous|=1u<<j;
    }

    const auto &net=*model.network;
    CandidateTree tree;
    if (!tree.pack(words,context,qp_native::context,net.ids)) return nil;
    NSUInteger original=words.count;
    NSMutableArray<NSString *> *batch=[words mutableCopy];
    auto add=[&](const unichar *chars) {
        if (tree.batch>=32 || tree.nodes.size()>=nodeLimit) return;
        CandidateTree::Id tokens[24];
        for (int j=0; j<n; ++j) tokens[j]=net.ids[chars[j]];
        if (tree.addPrefix(tokens,nodeLimit))
            [batch addObject:[NSString stringWithCharacters:chars length:n]];
    };
    if (n==2) {
        unichar pair[2]={0,parts[1].chars[0]};
        for (int i=0; i<std::min(10,parts[0].count); ++i) {
            pair[0]=parts[0].chars[i];
            add(pair);
        }
    } else if (tree.nodes.size()<nodeLimit && tree.batch<32) {
        unichar begin=context.length ? [context characterAtIndex:context.length-1] : 0;
        prefixes(Transitions(model.pairs),parts,n,begin,add);
    }
    NSArray<NSNumber *> *scores=[model scores:batch context:context tree:&tree];
    if (scores.count!=batch.count) return @[];
    if (ambiguous) {
        NSMutableArray<NSNumber *> *adjusted=[scores mutableCopy];
        for (NSUInteger i=0; i<batch.count; ++i) {
            unsigned changes=0;
            for (uint32_t bits=ambiguous; bits; bits&=bits-1)
                if ([batch[i] characterAtIndex:__builtin_ctz(bits)]==u'都') ++changes;
            if (changes) adjusted[i]=@(scores[i].doubleValue-omissionCost*changes/n);
        }
        scores=adjusted;
    }

    const Letters &last=parts[n-1];
    bool duEnding=ambiguous & (1u<<(n-1));
    float best=-INFINITY, highest=-INFINITY;
    uint32_t seen[192]{};
    bool visited[192]{};
    for (NSUInteger i=0; i<original; ++i) {
        highest=std::max(highest,n*scores[i].floatValue);
        auto cell=(i+1)*n-1;
        int rank=last.find(tree.choices[cell]);
        if (rank>=0) seen[tree.steps[cell]]|=1u<<rank;
    }
    NSUInteger chosen=0;
    unichar ending=0;
    for (NSUInteger i=0; i<batch.count; ++i) {
        auto cell=(i+1)*n-1;
        auto node=tree.steps[cell];
        if (visited[node]) continue;
        visited[node]=true;
        // Alternate dictionary splits may have the same number of syllables
        // (fan gan vs fang an). Never attach an ending to the wrong reading.
        bool matches=true;
        for (int j=0; j<n-1; ++j)
            if (parts[j].find(tree.choices[i*n+j])<0) { matches=false; break; }
        if (!matches || tree.choices[cell]<4) continue;
        float prefix=n*scores[i].floatValue-net.tokenScore(node,tree.choices[cell]);
        // Subtract the original ending's contribution before trying others.
        if (duEnding && [batch[i] characterAtIndex:n-1]==u'都') prefix+=omissionCost;
        for (int j=0; j<last.count; ++j) {
            if (seen[node] & (1u<<j)) continue;
            float value=prefix+net.tokenScore(node,last.ids[j]);
            if (duEnding && last.chars[j]==u'都') value-=omissionCost;
            if (value>best) { best=value; chosen=i; ending=last.chars[j]; }
        }
    }
    float lead=best-highest;
    if (ending && lead>=-2.5f) {
        unichar text[24];
        [batch[chosen] getCharacters:text range:NSMakeRange(0,n-1)];
        text[n-1]=ending;
        float margin=(n==2 && !first.sentencePrefixLength) ? 3.f : 1.5f;
        for (int j=0; j<n; ++j)
            if ((protectedWords & (1ULL<<j)) && text[j]!=[first.text characterAtIndex:j])
                margin=std::max(margin,6.f);
        extra.text=[NSString stringWithCharacters:text length:n];
        extra.promote=lead>=margin;
    }
    return batch.count==original ? scores : [scores subarrayWithRange:NSMakeRange(0,original)];
}
} // namespace qp_readings
