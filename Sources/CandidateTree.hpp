#pragma once
#include <array>
#include <algorithm>
#include <vector>

// Context followed by unique word prefixes. Parent indices are always smaller
// than child indices. A word's final character needs a score but no new node.
struct CandidateTree {
    using Index = int64_t;
    using Id = Index;
    using Vec = std::vector<Index>;
    Vec nodes{2}, parents{-1}, positions{0}, choices, steps, lengths;
    Id batch=0, width=0;
    bool pack(NSArray<NSString *> *words, NSString *ctx, NSUInteger cap,
              const std::array<Id,65536> &ids) {
        batch=words.count;
        for (NSString *w in words) width = std::max(width,Id(w.length));
        if (!batch || batch>32 || !width || width>24) return false;
        for (NSUInteger j = ctx.length > cap ? ctx.length - cap : 0; j < ctx.length; j++) {
            parents.push_back(nodes.size()-1);
            positions.push_back(nodes.size());
            nodes.push_back(ids[[ctx characterAtIndex:j]]);
        }
        Id start = nodes.size();
        choices.resize(batch*width);
        steps.resize(batch*width);
        lengths.resize(batch);
        for (Id i=0; i<batch; i++) {
            NSString *word = words[i];
            Id parent = start - 1;
            lengths[i] = word.length;
            if (!lengths[i]) return false;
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
        if (nodes.size()>192) return false;
        return true;
    }
};
