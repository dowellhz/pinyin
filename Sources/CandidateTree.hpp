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

    // Extend a packed tree with one more full-width reading. Its last token
    // is scored at the parent node, so a shared prefix need only be added once.
    // Decide how much work it needs before mutating any part of the tree.
    bool addPrefix(const Id *word, size_t limit) {
        if (!batch || batch>=32 || width<2 || nodes.size()>=limit) return false;
        Id shared=0, match=0;
        for (Id i=0; i<batch; ++i) {
            Id j=0;
            while (j+1<lengths[i] && choices[i*width+j]==word[j]) ++j;
            if (j>shared) { shared=j; match=i*width; }
            if (shared+1==width) return false;
        }
        if (nodes.size()+width-1-shared>std::min<size_t>(limit,192)) return false;
        for (Id j=0; j<width; ++j) {
            choices.push_back(word[j]);
            if (j<=shared) steps.push_back(steps[match+j]);
            else steps.push_back(nodes.size()-1);
            if (j<shared || j+1==width) continue;
            nodes.push_back(word[j]);
            parents.push_back(steps.back());
            positions.push_back(positions[steps.back()]+1);
        }
        lengths.push_back(width);
        ++batch;
        return true;
    }
};
