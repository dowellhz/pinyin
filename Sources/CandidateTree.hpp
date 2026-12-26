#pragma once
#include <array>
#include <algorithm>
#include <vector>

// Context (and optional raw pinyin keys + <sep> for v2 joint models) followed by
// unique word prefixes. Parent indices are always smaller than child indices.
struct CandidateTree {
    using Index = int64_t;
    using Id = Index;
    using Vec = std::vector<Index>;
    static constexpr size_t maxNodes = 384;
    static constexpr Id tokEos = 3, tokSep = 12288, tokKeyA = 12289, tokApos = 12315;

    Vec nodes{2}, parents{-1}, positions{0}, choices, steps, lengths;
    Id batch = 0, width = 0, prefixNodes = 1;
    bool eosScored = false;

    bool pack(NSArray<NSString *> *words, NSString *ctx, NSUInteger cap,
              const std::array<Id, 65536> &ids) {
        return packJoint(words, ctx, cap, nil, ids, false);
    }

    bool packJoint(NSArray<NSString *> *words, NSString *ctx, NSUInteger cap,
                   NSString *key, const std::array<Id, 65536> &ids, bool includeEos) {
        nodes = {2};
        parents = {-1};
        positions = {0};
        choices.clear();
        steps.clear();
        lengths.clear();
        batch = words.count;
        width = 0;
        eosScored = includeEos;

        Id maxWord = 0;
        for (NSString *w in words) maxWord = std::max(maxWord, Id(w.length));
        if (!batch || batch > 40 || !maxWord || maxWord > 24) return false;
        width = includeEos ? (maxWord + 1) : maxWord;

        for (NSUInteger j = ctx.length > cap ? ctx.length - cap : 0; j < ctx.length; j++) {
            parents.push_back(Id(nodes.size()) - 1);
            positions.push_back(Id(nodes.size()));
            nodes.push_back(ids[[ctx characterAtIndex:j]]);
        }
        if (key.length > 0) {
            for (NSUInteger j = 0; j < key.length; j++) {
                unichar ch = [key characterAtIndex:j];
                Id tok = 0;
                if (ch >= 'a' && ch <= 'z') tok = tokKeyA + Id(ch - 'a');
                else if (ch == '\'') tok = tokApos;
                else continue;
                parents.push_back(Id(nodes.size()) - 1);
                positions.push_back(Id(nodes.size()));
                nodes.push_back(tok);
            }
            parents.push_back(Id(nodes.size()) - 1);
            positions.push_back(Id(nodes.size()));
            nodes.push_back(tokSep);
        }

        Id start = Id(nodes.size());
        prefixNodes = start;
        choices.assign(size_t(batch * width), 0);
        steps.assign(size_t(batch * width), 0);
        lengths.resize(size_t(batch));

        for (Id i = 0; i < batch; i++) {
            NSString *word = words[i];
            Id wlen = Id(word.length);
            if (!wlen) return false;
            Id extLen = includeEos ? (wlen + 1) : wlen;
            lengths[i] = extLen;
            Id parent = start - 1;
            for (Id j = 0; j < extLen; j++) {
                Id token = (j < wlen) ? ids[[word characterAtIndex:j]] : tokEos;
                choices[i * width + j] = token;
                steps[i * width + j] = parent;
                if (j + 1 == extLen) break;
                Id k = start;
                while (k < Id(nodes.size()) && (parents[k] != parent || nodes[k] != token)) ++k;
                if (k == Id(nodes.size())) {
                    nodes.push_back(token);
                    parents.push_back(parent);
                    positions.push_back(start + j);
                }
                parent = k;
            }
        }
        return nodes.size() <= maxNodes;
    }

    // Extend a non-EOS equal-width packed tree with one more full-width reading (for ReadingSearch).
    bool addPrefix(const Id *word, size_t limit) {
        if (eosScored || !batch || batch >= 32 || width < 2 || nodes.size() >= limit) return false;
        Id shared = 0, match = 0;
        for (Id i = 0; i < batch; ++i) {
            Id j = 0;
            while (j + 1 < lengths[i] && choices[i * width + j] == word[j]) ++j;
            if (j > shared) { shared = j; match = i * width; }
            if (shared + 1 == width) return false;
        }
        if (nodes.size() + size_t(width - 1 - shared) > std::min<size_t>(limit, maxNodes)) return false;
        for (Id j = 0; j < width; ++j) {
            choices.push_back(word[j]);
            if (j <= shared) steps.push_back(steps[match + j]);
            else steps.push_back(Id(nodes.size()) - 1);
            if (j < shared || j + 1 == width) continue;
            nodes.push_back(word[j]);
            parents.push_back(steps.back());
            positions.push_back(positions[steps.back()] + 1);
        }
        lengths.push_back(width);
        ++batch;
        return true;
    }
};
