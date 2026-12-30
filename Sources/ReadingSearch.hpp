#pragma once

// Literal readings from the mapped dictionary + pairs.qpl bigram prefix search.
// For v2 Joint models, passes the exact pinyin `key` into CandidateTree so all
// hidden states attend to both `context` and `key`.
namespace qp_readings {
constexpr int breadth = 16, beam = 26, proposals = 10, endings = 32;
constexpr size_t extraBranchBudget = 120;

struct Letters {
    unichar chars[endings]{};
    uint16_t ids[endings]{};
    int count = 0;
    int find(CandidateTree::Id token) const {
        for (int i = 0; i < count; ++i) if (ids[i] == token) return i;
        return -1;
    }
};

static bool letters(Engine *engine, LocalRank *model, NSString *part, Letters &out) {
    NSData *cached = model.syllableCache[part];
    if (cached) {
        std::memcpy(&out, cached.bytes, sizeof(out));
        return true;
    }
    const auto &ids = model.network->ids;
    for (Candidate *c in [engine characters:part]) {
        if (c.text.length != 1) continue;
        unichar ch = [c.text characterAtIndex:0];
        auto id = ids[ch];
        if (id < 4 || out.find(id) >= 0) continue;
        out.chars[out.count] = ch;
        out.ids[out.count++] = id;
        if (out.count == endings) break;
    }
    if (!out.count) return false;
    model.syllableCache[part] = [NSData dataWithBytes:&out length:sizeof(out)];
    return true;
}

struct Transitions {
    static constexpr int count = 0xa000 - 0x4e00;
    const uint32_t *rows;
    const uint8_t *start, *fallback, *edges;
    explicit Transitions(NSData *data) {
        rows = static_cast<const uint32_t *>(data.bytes) + 2;
        start = reinterpret_cast<const uint8_t *>(rows + count + 1);
        fallback = start + count;
        edges = fallback + count;
    }
    int cost(unichar prev, unichar next, bool *attested = nullptr) const {
        if (attested) *attested = false;
        int j = next - 0x4e00, i = prev - 0x4e00;
        if (j < 0 || j >= count) return 255;
        if (i < 0 || i >= count) return start[j];
        uint32_t lo = rows[i], hi = rows[i + 1];
        while (lo < hi) {
            uint32_t mid = lo + (hi - lo) / 2;
            const uint8_t *edge = edges + 3 * mid;
            int dest = edge[0] + 256 * edge[1];
            if (dest < j) lo = mid + 1;
            else if (dest > j) hi = mid;
            else {
                if (attested) *attested = true;
                return edge[2];
            }
        }
        return fallback[j];
    }
    void scoreWord(NSString *word, unichar ctxLast, float &outAvgNats, float &outWorstNats) const {
        const NSUInteger len = word.length;
        if (!len || len > 32) {
            outAvgNats = -10.5f;
            outWorstNats = -14.0f;
            return;
        }
        unichar buf[32];
        [word getCharacters:buf range:NSMakeRange(0, len)];
        const int c0 = cost(ctxLast, buf[0]);
        int sum = c0;
        int worst = (len == 1 || ctxLast != 0) ? c0 : 0;
        for (NSUInteger k = 1; k < len; ++k) {
            const int ck = cost(buf[k - 1], buf[k]);
            sum += ck;
            if (ck > worst) worst = ck;
        }
        outAvgNats = -float(sum) / (12.0f * float(len));
        outWorstNats = -float(worst) / 12.0f;
    }
};

template<class Append>
static void prefixes(const Transitions &table, const Letters *parts, int n, unichar begin, Append add) {
    const int effBreadth = (n <= 4) ? 12 : breadth;
    const int effBeam = (n <= 4) ? 20 : beam;
    const int effProposals = (n <= 4) ? 8 : proposals;
    struct Path { int cost; unichar text[24]; };
    Path paths[2][beam]{};
    int live = 1;
    for (int i = 0; i < n; ++i) {
        auto *src = paths[i % 2], *dst = paths[(i + 1) % 2];
        const auto &part = parts[i];
        int kept = 0;
        unichar previous[beam];
        int costs[beam][breadth], rows = 0;
        for (int a = 0; a < live; ++a) {
            const auto &path = src[a];
            unichar prev = i ? path.text[i - 1] : begin;
            int row = 0;
            while (row < rows && previous[row] != prev) ++row;
            int choices = std::min(part.count, effBreadth);
            if (row == rows) {
                previous[rows++] = prev;
                for (int j = 0; j < choices; ++j) costs[row][j] = table.cost(prev, part.chars[j]);
            }
            int first = 0;
            if (i + 1 == n)
                first = int(std::min_element(costs[row], costs[row] + choices) - costs[row]);
            for (int j = first; j < choices; ++j) {
                int cost = path.cost + costs[row][j];
                if (kept < effBeam || cost < dst[effBeam - 1].cost) {
                    int k = kept < effBeam ? kept++ : effBeam - 1;
                    while (k && dst[k - 1].cost > cost) { dst[k] = dst[k - 1]; --k; }
                    dst[k] = path;
                    dst[k].text[i] = part.chars[j];
                    dst[k].cost = cost;
                }
                if (i + 1 == n) break;
            }
        }
        live = kept;
    }
    for (int i = 0; i < std::min(live, effProposals); ++i) add(paths[n % 2][i].text);
}

struct AnchoredCand {
    int delta;
    int absCost;
    int site;
    unichar altChar;
    unichar text[24];
};

template<class Add>
inline int emitAnchoredDualCombinations(const std::vector<AnchoredCand> &anchored,
                                        const unichar *baseChars, int n, Add add) {
    if (n < 5) return 0;
    int combAdded = 0;
    for (size_t a = 0; a < anchored.size() && combAdded < 3; ++a) {
        if (anchored[a].site < 0 || anchored[a].delta > 4) continue;
        for (size_t b = a + 1; b < anchored.size() && combAdded < 3; ++b) {
            if (anchored[b].site < 0 || anchored[b].delta > 4) continue;
            if (std::abs(anchored[a].site - anchored[b].site) < 2) continue;
            unichar dual[24];
            std::memcpy(dual, baseChars, size_t(n) * sizeof(unichar));
            dual[anchored[a].site] = anchored[a].altChar;
            dual[anchored[b].site] = anchored[b].altChar;
            add(dual);
            ++combAdded;
        }
    }
    return combAdded;
}

static NSArray<NSNumber *> *extend(Engine *engine, LocalRank *model, NSString *context,
                                   NSString *key, Candidate *first, NSArray<NSString *> *words,
                                   ExtraReading &extra) {
    int n = (int)first.text.length;
    if (!model.pairs || n < 2 || n > 24 || (n == 2 && !context.length) || first.corrected ||
        first.personalName || first.customWord || first.composedInitials || first.consumed != key.length ||
        ![words.firstObject isEqual:first.text]) return nil;
    for (NSString *word in words)
        if ((int)word.length != n && !(n >= 5 && (int)word.length == n - 1)) return nil;
    uint64_t protectedWords = 0, compoundWords = 0;
    NSArray<NSString *> *sounds = [engine syllables:key longWords:&protectedWords compoundWords:&compoundWords];
    if ((int)sounds.count != n) return nil;
    // Fast-skip single-candidate fully-protected 3+ char dictionary compounds (margin=6.0 never promotes).
    if (words.count == 1 && n < 63 && protectedWords == ((1ULL << n) - 1)) return nil;
    Letters parts[24];
    constexpr float omissionCost = 2.0f;
    uint32_t ambiguousDu = 0, ambiguousLiao = 0, ambiguousZhao = 0;
    for (int j = 0; j < n; ++j) {
        if (!letters(engine, model, sounds[j], parts[j])) return nil;
        unichar fc = [first.text characterAtIndex:j];
        if ([sounds[j] isEqual:@"du"] && fc != u'都')
            ambiguousDu |= 1u << j;
        else if ([sounds[j] isEqual:@"liao"] && fc != u'了')
            ambiguousLiao |= 1u << j;
        else if ([sounds[j] isEqual:@"zhao"] && fc != u'着')
            ambiguousZhao |= 1u << j;
    }
    const uint32_t anyAmbiguous = ambiguousDu | ambiguousLiao | ambiguousZhao;
    auto polyphonePenalty = [&](NSString *s) -> float {
        if (!anyAmbiguous || (int)s.length != n) return 0.f;
        float pen = 0.f;
        for (uint32_t bits = ambiguousDu; bits; bits &= bits - 1)
            if ([s characterAtIndex:__builtin_ctz(bits)] == u'都') pen += omissionCost;
        for (uint32_t bits = ambiguousLiao; bits; bits &= bits - 1)
            if ([s characterAtIndex:__builtin_ctz(bits)] == u'了') pen += 2.8f;
        for (uint32_t bits = ambiguousZhao; bits; bits &= bits - 1)
            if ([s characterAtIndex:__builtin_ctz(bits)] == u'着') pen += 2.2f;
        return pen;
    };
    auto endingPenalty = [&](unichar ch) -> float {
        if ((ambiguousDu & (1u << (n - 1))) && ch == u'都') return omissionCost;
        if ((ambiguousLiao & (1u << (n - 1))) && ch == u'了') return 2.8f;
        if ((ambiguousZhao & (1u << (n - 1))) && ch == u'着') return 2.2f;
        return 0.f;
    };
    qp_native::Model &net = *model.network;
    // Hybrid Single-Model Dispatch:
    // - For uncontextualized <=8-char phrases, every candidate already matches exact Pinyin syllables;
    //   running the SAME model in Pure-Hanzi <bos>+Hanzi mode uses its 93.8% edge8f-distilled representations
    //   in ONE single pass with zero Pinyin prefix nodes and zero <eos> second pass (~3x faster!).
    // - For contextualized continuations (context.length > 0) or medium-long 7..11-char clauses,
    //   run full Joint <bos>+context+key+<sep>+Hanzi+<eos> cross-attention;
    // - For uncontextualized 3..6-char phrases and >=12-char long sentences (staying within pos 0..24),
    //   run single-pass Pure-Hanzi <bos>+Hanzi (~3x faster and leverages 93.7% edge8f representations!).
    const bool useJointKey = net.joint && (context.length > 0 || n >= 7);
    const double v1Beta = !net.joint ? qp_native::v1EosBeta() : 0.0;
    const bool useFastEosLeaves = useJointKey || v1Beta > 0.0;
    CandidateTree tree;
    if (!tree.packJoint(words, context, net.contextLimit, useJointKey ? key : nil, net.ids, false))
        return nil;
    const size_t leafReserve = size_t(words.count) + 8;
    const size_t nodeLimit = (CandidateTree::maxNodes > leafReserve)
                                 ? std::min<size_t>(CandidateTree::maxNodes - leafReserve,
                                                    tree.nodes.size() + extraBranchBudget)
                                 : 0;
    NSUInteger original = words.count;
    NSMutableArray<NSString *> *batch = [words mutableCopy];
    auto add = [&](const unichar *chars) {
        if (tree.batch >= 44 || tree.nodes.size() >= nodeLimit) return;
        CandidateTree::Id tokens[24];
        for (int j = 0; j < n; ++j) tokens[j] = net.ids[chars[j]];
        if (tree.addPrefix(tokens, nodeLimit))
            [batch addObject:[NSString stringWithCharacters:chars length:n]];
    };
    if (n == 2) {
        unichar pair[2] = {0, parts[1].chars[0]};
        for (int i = 0; i < std::min(10, parts[0].count); ++i) {
            pair[0] = parts[0].chars[i];
            add(pair);
        }
    } else if (tree.nodes.size() < nodeLimit && tree.batch < 44) {
        unichar begin = context.length ? [context characterAtIndex:context.length - 1] : 0;
        Transitions trans(model.pairs);
        if (n >= 3 && n <= 20) {
            unichar baseChars[24];
            [first.text getCharacters:baseChars range:NSMakeRange(0, n)];
            std::vector<AnchoredCand> anchored;
            anchored.reserve(24);
            auto collectSingleSite = [&](const unichar *srcChars, int bonusBias) {
                for (int j = 0; j < n - 1; ++j) {
                    if (compoundWords & (1ULL << j)) continue;
                    const unichar prev = j ? srcChars[j - 1] : begin;
                    const unichar next = srcChars[j + 1];
                    const int baseBi = trans.cost(prev, srcChars[j]) + trans.cost(srcChars[j], next);
                    const int lim = std::min(parts[j].count, 22);
                    int best1 = INT_MAX, best2 = INT_MAX;
                    unichar c1 = 0, c2 = 0;
                    for (int r = 0; r < lim; ++r) {
                        const unichar alt = parts[j].chars[r];
                        if (alt == srcChars[j]) continue;
                        const int bi = trans.cost(prev, alt) + trans.cost(alt, next);
                        if (bi > baseBi + 32) continue;
                        if (bi < best1) { best2 = best1; c2 = c1; best1 = bi; c1 = alt; }
                        else if (bi < best2) { best2 = bi; c2 = alt; }
                    }
                    if (c1) {
                        AnchoredCand ac{best1 - baseBi + bonusBias, best1, bonusBias == 0 ? j : -1, c1, {}};
                        std::memcpy(ac.text, srcChars, n * sizeof(unichar));
                        ac.text[j] = c1;
                        anchored.push_back(ac);
                    }
                    if (c2 && bonusBias == 0) {
                        AnchoredCand ac{best2 - baseBi, best2, -1, c2, {}};
                        std::memcpy(ac.text, srcChars, n * sizeof(unichar));
                        ac.text[j] = c2;
                        anchored.push_back(ac);
                    }
                }
            };
            // 1. Single unprotected interior position j on first.text (and top distinct multi-word lattice alternatives)
            collectSingleSite(baseChars, 0);
            int altChecked = 0;
            const int altCap = (n >= 7) ? 2 : 1;
            for (NSUInteger wi = 1; wi < original && altChecked < altCap; ++wi) {
                if ((int)words[wi].length != n) continue;
                unichar altChars[24];
                [words[wi] getCharacters:altChars range:NSMakeRange(0, n)];
                int diffs = 0;
                bool aligned = true;
                for (int j = 0; j < n; ++j) {
                    if (altChars[j] != baseChars[j]) ++diffs;
                    if (parts[j].find(net.ids[altChars[j]]) < 0) { aligned = false; break; }
                }
                if (aligned && diffs >= 2) {
                    collectSingleSite(altChars, 2 + altChecked);
                    ++altChecked;
                }
            }
            // 2. Adjacent unprotected 2-syllable OOV spans (j, j + 1) (e.g. 肘子, 社情, 扇叶, 贮粪)
            for (int j = 0; j + 1 < n; ++j) {
                if ((compoundWords & (1ULL << j)) || (compoundWords & (1ULL << (j + 1)))) continue;
                const unichar prev = j ? baseChars[j - 1] : begin;
                const unichar after = (j + 2 < n) ? baseChars[j + 2] : 0;
                const int baseTri = trans.cost(prev, baseChars[j]) + trans.cost(baseChars[j], baseChars[j + 1]) +
                                    (after ? trans.cost(baseChars[j + 1], after) : 0);
                const int m1 = std::min(parts[j].count, 16);
                const int m2 = std::min(parts[j + 1].count, 16);
                int cPrev[16], cAfter[16];
                for (int r1 = 0; r1 < m1; ++r1) cPrev[r1] = trans.cost(prev, parts[j].chars[r1]);
                for (int r2 = 0; r2 < m2; ++r2) cAfter[r2] = after ? trans.cost(parts[j + 1].chars[r2], after) : 0;
                int best1 = INT_MAX, best2 = INT_MAX;
                unichar p1a = 0, p1b = 0, p2a = 0, p2b = 0;
                for (int r1 = 0; r1 < m1; ++r1) {
                    if (cPrev[r1] > baseTri + 30) continue;
                    const unichar ch1 = parts[j].chars[r1];
                    for (int r2 = 0; r2 < m2; ++r2) {
                        const unichar ch2 = parts[j + 1].chars[r2];
                        if (ch1 == baseChars[j] && ch2 == baseChars[j + 1]) continue;
                        const int tri = cPrev[r1] + trans.cost(ch1, ch2) + cAfter[r2];
                        if (tri > baseTri + 28) continue;
                        if (tri < best1) {
                            best2 = best1; p2a = p1a; p2b = p1b;
                            best1 = tri; p1a = ch1; p1b = ch2;
                        } else if (tri < best2) {
                            best2 = tri; p2a = ch1; p2b = ch2;
                        }
                    }
                }
                if (p1a) {
                    AnchoredCand ac{best1 - baseTri, best1, -1, 0, {}};
                    std::memcpy(ac.text, baseChars, n * sizeof(unichar));
                    ac.text[j] = p1a; ac.text[j + 1] = p1b;
                    anchored.push_back(ac);
                }
                if (p2a) {
                    AnchoredCand ac{best2 - baseTri, best2, -1, 0, {}};
                    std::memcpy(ac.text, baseChars, n * sizeof(unichar));
                    ac.text[j] = p2a; ac.text[j + 1] = p2b;
                    anchored.push_back(ac);
                }
            }
            std::sort(anchored.begin(), anchored.end(), [](const AnchoredCand &a, const AnchoredCand &b) {
                return a.delta != b.delta ? a.delta < b.delta : a.absCost < b.absCost;
            });
            const size_t take = std::min<size_t>(anchored.size(), (n >= 6) ? 8 : 6);
            for (size_t k = 0; k < take; ++k) add(anchored[k].text);
            emitAnchoredDualCombinations(anchored, baseChars, n, add);
        }
        prefixes(trans, parts, n, begin, add);
    }

    if (useFastEosLeaves) {
        const float eosW = useJointKey ? 1.0f : float(v1Beta);
        const double outDenom = useJointKey ? double(n) : (double(n) + v1Beta);
        std::array<qp_native::Halves, qp_native::maxLayers> localKV;
        const size_t totalNodes = tree.nodes.size();
        const size_t maxWithLeaves = totalNodes + original + 6;
        if (maxWithLeaves > CandidateTree::maxNodes) return @[];
        if (net.prefix && net.prefix->abandoned.load(std::memory_order_relaxed)) return @[];
        const size_t shared = net.prefix ? net.prefix->shared(tree) : 0;
        net.temp.reserve(maxWithLeaves, net.d, net.f);
        if (shared) {
            std::copy_n(net.prefix->hidden.begin(), shared * net.d, net.temp.attention.begin());
            for (size_t l = 0; l < net.numLayers; ++l) {
                localKV[l].resize(net.kvStride * maxWithLeaves);
                const size_t avail = std::min(net.prefix->kv[l].size(), net.kvStride * shared);
                std::copy_n(net.prefix->kv[l].begin(), avail, localKV[l].begin());
            }
        }
        if (shared < totalNodes) {
            if (!net.update(tree, shared, &localKV)) return @[];
            if (net.prefix && size_t(tree.prefixNodes) <= qp_native::Prefix::limit) {
                const size_t keepPref = size_t(tree.prefixNodes);
                std::copy_n(tree.nodes.begin(), keepPref, net.prefix->ids.begin());
                std::copy_n(tree.parents.begin(), keepPref, net.prefix->parents.begin());
                std::copy_n(tree.positions.begin(), keepPref, net.prefix->positions.begin());
                net.prefix->hidden.assign(net.temp.attention.begin(), net.temp.attention.begin() + keepPref * net.d);
                for (size_t l = 0; l < net.numLayers; ++l)
                    net.prefix->kv[l].assign(localKV[l].begin(), localKV[l].begin() + net.kvStride * keepPref);
                net.prefix->count = keepPref;
            }
        }

        std::vector<float> charSums(batch.count, 0.f);
        std::vector<float> scaledCharSums(batch.count, 0.f);
        for (NSUInteger i = 0; i < batch.count; ++i) {
            const int wiLen = int(tree.lengths[i]);
            float s = 0.f;
            for (int j = 0; j < wiLen; ++j) {
                auto cell = i * n + j;
                s += net.tokenScore(tree.steps[cell], tree.choices[cell]);
            }
            if (!std::isfinite(s)) return @[];
            s -= polyphonePenalty(batch[i]);
            charSums[i] = s;
            scaledCharSums[i] = (wiLen == n) ? s : (s * float(n) / float(wiLen));
        }

        const Letters &last = parts[n - 1];
        uint32_t seen[CandidateTree::maxNodes]{};
        bool visited[CandidateTree::maxNodes]{};
        for (NSUInteger i = 0; i < original; ++i) {
            if (int(tree.lengths[i]) != n) continue;
            auto cell = (i + 1) * n - 1;
            int rank = last.find(tree.choices[cell]);
            if (rank >= 0 && size_t(tree.steps[cell]) < CandidateTree::maxNodes)
                seen[tree.steps[cell]] |= 1u << rank;
        }

        struct NovelCand { float charSum; NSUInteger chosen; int endingRank; CandidateTree::Id parentNode; };
        std::vector<NovelCand> topNovels;
        topNovels.reserve(6);
        for (NSUInteger i = 0; i < batch.count; ++i) {
            if (int(tree.lengths[i]) != n) continue;
            auto cell = (i + 1) * n - 1;
            auto node = tree.steps[cell];
            if (size_t(node) >= CandidateTree::maxNodes || visited[node]) continue;
            visited[node] = true;
            bool matches = true;
            for (int j = 0; j < n - 1; ++j)
                if (parts[j].find(tree.choices[i * n + j]) < 0) { matches = false; break; }
            if (!matches || tree.choices[cell] < 4) continue;
            float prefix = charSums[i] - net.tokenScore(node, tree.choices[cell]) + endingPenalty([batch[i] characterAtIndex:n - 1]);
            for (int j = 0; j < last.count; ++j) {
                if (seen[node] & (1u << j)) continue;
                float value = prefix + net.tokenScore(node, last.ids[j]) - endingPenalty(last.chars[j]);
                if (topNovels.size() < 5 || value > topNovels.back().charSum) {
                    auto pos = std::find_if(topNovels.begin(), topNovels.end(),
                                            [&](const NovelCand &c) { return value > c.charSum; });
                    topNovels.insert(pos, {value, i, j, node});
                    if (topNovels.size() > 5) topNovels.resize(5);
                }
            }
        }

        float maxOrigCharSum = -INFINITY;
        for (NSUInteger i = 0; i < original; ++i)
            maxOrigCharSum = std::max(maxOrigCharSum, scaledCharSums[i]);

        // Fast early return when original == 1 and no novel ending is within 3.5 nats of charSums[0],
        // OR when orig[0] leads all alternatives & novel endings by > 4.0 nats before <eos>!
        bool secondBestClose = false;
        for (NSUInteger i = 1; i < original; ++i)
            if (scaledCharSums[i] >= scaledCharSums[0] - 3.2f) { secondBestClose = true; break; }
        const bool novelClose = !topNovels.empty() && topNovels.front().charSum >= maxOrigCharSum - 2.8f;
        if (!secondBestClose && !novelClose) {
            NSMutableArray<NSNumber *> *fastOut = [NSMutableArray arrayWithCapacity:original];
            for (NSUInteger i = 0; i < original; ++i)
                [fastOut addObject:@(double(charSums[i]) / double(tree.lengths[i]))];
            return fastOut;
        }

        auto appendLeaf = [&](CandidateTree::Id parent, CandidateTree::Id tok) -> size_t {
            for (size_t k = totalNodes; k < tree.nodes.size(); ++k)
                if (tree.parents[k] == parent && tree.nodes[k] == tok) return k;
            size_t idx = tree.nodes.size();
            tree.nodes.push_back(tok);
            tree.parents.push_back(parent);
            tree.positions.push_back(tree.positions[parent] + 1);
            return idx;
        };
        // Only evaluate <eos> leaf nodes on orig[0] + contenders within 4.5 nats of maxOrigCharSum!
        std::vector<ssize_t> origLeaf(original, -1);
        for (NSUInteger i = 0; i < original; ++i) {
            if (i == 0 || scaledCharSums[i] >= maxOrigCharSum - 4.5f) {
                const int wiLen = int(tree.lengths[i]);
                auto cell = i * n + (wiLen - 1);
                origLeaf[i] = ssize_t(appendLeaf(tree.steps[cell], tree.choices[cell]));
            }
        }
        std::vector<ssize_t> novelLeaf(topNovels.size(), -1);
        for (size_t k = 0; k < topNovels.size(); ++k) {
            if (topNovels[k].charSum >= maxOrigCharSum - 3.0f)
                novelLeaf[k] = ssize_t(appendLeaf(topNovels[k].parentNode, last.ids[topNovels[k].endingRank]));
        }

        if (tree.nodes.size() > totalNodes) {
            if (!net.update(tree, totalNodes, &localKV)) return @[];
        }

        const float baseEos = (origLeaf[0] >= 0) ? net.tokenScore(size_t(origLeaf[0]), CandidateTree::tokEos) : -2.0f;
        NSMutableArray<NSNumber *> *outScores = [NSMutableArray arrayWithCapacity:original];
        float highest = -INFINITY;
        for (NSUInteger i = 0; i < original; ++i) {
            const int wiLen = int(tree.lengths[i]);
            float eosSc = (origLeaf[i] >= 0)
                              ? net.tokenScore(size_t(origLeaf[i]), CandidateTree::tokEos)
                              : (baseEos - 1.0f);
            float tot = charSums[i] + eosW * eosSc;
            if (!std::isfinite(tot)) return @[];
            const double iDenom = useJointKey ? double(wiLen) : (double(wiLen) + v1Beta);
            const double avgSc = double(tot) / iDenom;
            highest = std::max(highest, float(avgSc * outDenom));
            [outScores addObject:@(avgSc)];
        }

        float best = -INFINITY;
        NSUInteger chosen = 0;
        unichar ending = 0;
        for (size_t k = 0; k < topNovels.size(); ++k) {
            if (novelLeaf[k] < 0) continue;
            float nEos = net.tokenScore(size_t(novelLeaf[k]), CandidateTree::tokEos);
            float tot = topNovels[k].charSum + eosW * nEos;
            if (tot > best) {
                best = tot;
                chosen = topNovels[k].chosen;
                ending = last.chars[topNovels[k].endingRank];
            }
        }
        float lead = best - highest;
        if (ending && lead >= -2.5f) {
            unichar text[24];
            [batch[chosen] getCharacters:text range:NSMakeRange(0, n - 1)];
            text[n - 1] = ending;
            float margin = (n == 2 && !first.sentencePrefixLength) ? 3.f : (useJointKey && !context.length && n >= 4 ? 1.85f : 1.5f);
            for (int j = 0; j < n; ++j) {
                if ((protectedWords & (1ULL << j)) && text[j] != [first.text characterAtIndex:j])
                    margin = std::max(margin, 6.f);
                else if (!context.length && n <= 4 && (compoundWords & (1ULL << j)) && text[j] != [first.text characterAtIndex:j])
                    margin = std::max(margin, 2.8f);
            }
            if (!context.length && n <= 4 && last.find(net.ids[ending]) >= 16)
                margin = std::max(margin, 3.2f);
            extra.text = [NSString stringWithCharacters:text length:n];
            extra.promote = lead >= margin;
        }
        return outScores;
    }

    NSArray<NSNumber *> *scores = [model scores:batch context:context tree:&tree];
    if (scores.count != batch.count) return @[];
    if (anyAmbiguous) {
        NSMutableArray<NSNumber *> *adjusted = [scores mutableCopy];
        for (NSUInteger i = 0; i < batch.count; ++i) {
            float pen = polyphonePenalty(batch[i]);
            if (pen > 0.f) adjusted[i] = @(scores[i].doubleValue - double(pen) / n);
        }
        scores = adjusted;
    }

    const Letters &last = parts[n - 1];
    float best = -INFINITY, highest = -INFINITY;
    uint32_t seen[CandidateTree::maxNodes]{};
    bool visited[CandidateTree::maxNodes]{};
    for (NSUInteger i = 0; i < original; ++i) {
        highest = std::max(highest, n * scores[i].floatValue);
        if (int(tree.lengths[i]) != n) continue;
        auto cell = (i + 1) * n - 1;
        int rank = last.find(tree.choices[cell]);
        if (rank >= 0 && size_t(tree.steps[cell]) < CandidateTree::maxNodes)
            seen[tree.steps[cell]] |= 1u << rank;
    }
    NSUInteger chosen = 0;
    unichar ending = 0;
    for (NSUInteger i = 0; i < batch.count; ++i) {
        if (int(tree.lengths[i]) != n) continue;
        auto cell = (i + 1) * n - 1;
        auto node = tree.steps[cell];
        if (size_t(node) >= CandidateTree::maxNodes || visited[node]) continue;
        visited[node] = true;
        bool matches = true;
        for (int j = 0; j < n - 1; ++j)
            if (parts[j].find(tree.choices[i * n + j]) < 0) { matches = false; break; }
        if (!matches || tree.choices[cell] < 4) continue;
        float prefix = n * scores[i].floatValue - net.tokenScore(node, tree.choices[cell]) + endingPenalty([batch[i] characterAtIndex:n - 1]);
        for (int j = 0; j < last.count; ++j) {
            if (seen[node] & (1u << j)) continue;
            float value = prefix + net.tokenScore(node, last.ids[j]) - endingPenalty(last.chars[j]);
            if (value > best) { best = value; chosen = i; ending = last.chars[j]; }
        }
    }
    float lead = best - highest;
    if (ending && lead >= -2.5f) {
        unichar text[24];
        [batch[chosen] getCharacters:text range:NSMakeRange(0, n - 1)];
        text[n - 1] = ending;
        float margin = (n == 2 && !first.sentencePrefixLength) ? 3.f : 1.5f;
        for (int j = 0; j < n; ++j)
            if ((protectedWords & (1ULL << j)) && text[j] != [first.text characterAtIndex:j])
                margin = std::max(margin, 6.f);
        extra.text = [NSString stringWithCharacters:text length:n];
        extra.promote = lead >= margin;
    }
    return batch.count == original ? scores : [scores subarrayWithRange:NSMakeRange(0, original)];
}
} // namespace qp_readings
