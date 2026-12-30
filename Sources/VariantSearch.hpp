#pragma once
#include "VariantChannel.hpp"
#include "T9SyllablePrior.h"

// Supports both v1 deterministic syllable-constrained search and v2 Joint Model
// direct full-vocabulary autoregressive neural beam search.
namespace qp_variant {
using Parts = std::vector<Key>;
using Path = std::pair<double, Parts>;
constexpr size_t beamWidth = 16, maxPos0Beam = 32, maxParts = 16;
constexpr size_t jointBeamWidth = 5, jointMaxSteps = 8;

inline bool acceptable(NSString *s) {
    static NSRegularExpression *noise;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        noise = [NSRegularExpression regularExpressionWithPattern:
           @"(.)\\1\\1|(.{2,4})\\2\\2|抽奖|互粉|加群|求粉|加微|微博号|微信号|同城交友|上车群|私信我|关注我|"
            "操你|傻逼|傻比|煞笔|你妈|去死|我操|我艹|卧槽|尼玛|妈的|滚蛋|妈逼|色情|裸聊|"
            "[一二三四五六七八九〇零]{4}" options:0 error:nil];
    });
    return noise && ![noise firstMatchInString:s options:0 range:NSMakeRange(0, s.length)];
}

// Fast Accelerate BNNSMatMul autoregressive beam search for v2 Joint Pinyin+Hanzi models.
template<class Emit>
inline void runJointBeam(Model &net, NSString *context, NSString *input, size_t maxSteps, Emit emit) {
    if (!net.joint || !input.length || input.length > 44) return;
    auto cancelled = [&]() { return net.prefix && net.prefix->abandoned.load(std::memory_order_relaxed); };

    Tree tree;
    tree.nodes = {2};
    tree.parents = {-1};
    tree.positions = {0};
    for (NSUInteger j = context.length > qp_native::context ? context.length - qp_native::context : 0;
         j < context.length; ++j) {
        tree.parents.push_back(Tree::Id(tree.nodes.size()) - 1);
        tree.positions.push_back(Tree::Id(tree.nodes.size()));
        tree.nodes.push_back(net.ids[[context characterAtIndex:j]]);
    }
    for (NSUInteger j = 0; j < input.length; ++j) {
        unichar ch = [input characterAtIndex:j];
        Tree::Id tok = 0;
        if (ch >= 'a' && ch <= 'z') tok = Tree::tokKeyA + Tree::Id(ch - 'a');
        else if (ch == '\'') tok = Tree::tokApos;
        else continue;
        tree.parents.push_back(Tree::Id(tree.nodes.size()) - 1);
        tree.positions.push_back(Tree::Id(tree.nodes.size()));
        tree.nodes.push_back(tok);
    }
    tree.parents.push_back(Tree::Id(tree.nodes.size()) - 1);
    tree.positions.push_back(Tree::Id(tree.nodes.size()));
    tree.nodes.push_back(Tree::tokSep);

    const size_t prefCount = tree.nodes.size();
    const size_t sepNode = prefCount - 1;
    const size_t stepsLimit = std::clamp<size_t>(maxSteps, 2, jointMaxSteps);
    const size_t maxNodes = prefCount + stepsLimit * jointBeamWidth + 2;
    if (maxNodes > Tree::maxNodes) return;

    std::array<Halves, maxLayers> beamKV;
    net.temp.reserve(maxNodes, net.d, net.f);

    // Reuse shared prefix KV from net.prefix without mutating net.prefix!
    size_t shared = net.prefix ? net.prefix->shared(tree) : 0;
    if (shared) {
        std::copy_n(net.prefix->hidden.begin(), shared * net.d, net.temp.attention.begin());
        for (size_t l = 0; l < net.numLayers; ++l) {
            beamKV[l].resize(net.kvStride * maxNodes);
            const size_t avail = std::min(net.prefix->kv[l].size(), net.kvStride * shared);
            std::copy_n(net.prefix->kv[l].begin(), avail, beamKV[l].begin());
        }
    }
    if (shared < prefCount) {
        if (!net.update(tree, shared, &beamKV)) return;
        // Opportunistically populate net.prefix if empty so subsequent CandidateTree reuses prefill!
        if (net.prefix && net.prefix->count < prefCount && prefCount <= Prefix::limit) {
            net.prefix->remember(tree, net.temp.attention, net.d);
            for (size_t l = 0; l < net.numLayers; ++l) {
                net.prefix->kv[l].resize(net.kvStride * prefCount);
                std::copy_n(beamKV[l].begin(), net.kvStride * prefCount, net.prefix->kv[l].begin());
            }
        }
    }

    if (cancelled()) return;
    net.projectVocab(sepNode, 1);

    struct ActiveHyp {
        float sum = 0.f;
        uint16_t parentNode = 0;
        uint8_t len = 0;
        std::array<uint16_t, jointMaxSteps> ids{};
    };
    struct FinishedHyp {
        double score;
        NSString *text;
    };

    const Half *row0 = net.temp.beamOut.data();
    const float *bias = net.bias.data();
    struct Cand { float sum; uint16_t beam, tok; };

    std::vector<Cand> top0;
    top0.reserve(jointBeamWidth + 1);
    float floor0 = -1e30f;
    for (size_t t = 4; t < beamVocab; ++t) {
        float raw = float(row0[t]);
        if (raw + net.maxHanziBias - 12.f <= floor0) continue;
        if (!net.idToChar[t]) continue;
        float sc = raw + bias[t] - 12.f;
        if (sc <= floor0) continue;
        auto pos = std::find_if(top0.begin(), top0.end(), [&](const Cand &c) { return sc > c.sum; });
        top0.insert(pos, {sc, 0, uint16_t(t)});
        if (top0.size() > jointBeamWidth) top0.resize(jointBeamWidth);
        if (top0.size() == jointBeamWidth) floor0 = top0.back().sum;
    }

    std::vector<ActiveHyp> active;
    active.reserve(jointBeamWidth);
    for (const auto &c : top0) {
        ActiveHyp h;
        h.sum = c.sum;
        h.parentNode = uint16_t(sepNode);
        h.len = 1;
        h.ids[0] = c.tok;
        active.push_back(h);
    }

    std::vector<FinishedHyp> finished;
    finished.reserve(16);
    double bestFinished = -1e30;

    for (size_t step = 1; step <= stepsLimit && !active.empty(); ++step) {
        if (cancelled()) return;
        const size_t old = tree.nodes.size();
        for (const auto &h : active) {
            tree.nodes.push_back(h.ids[h.len - 1]);
            tree.parents.push_back(h.parentNode);
            tree.positions.push_back(Tree::Id(prefCount + h.len - 1));
        }
        if (!net.update(tree, old, &beamKV)) return;
        net.projectVocab(old, active.size());

        std::vector<Cand> nextTop;
        nextTop.reserve(jointBeamWidth + 1);
        float nextFloor = -1e30f;

        for (size_t bi = 0; bi < active.size(); ++bi) {
            const auto &h = active[bi];
            const Half *row = net.temp.beamOut.data() + bi * beamVocab;

            if (h.len >= 2) {
                float eosSc = float(row[Tree::tokEos]) + bias[Tree::tokEos] - 12.f;
                double fin = double(h.sum + eosSc) / std::pow(double(h.len + 1), eosLengthAlpha);
                if (fin > -10.5) {
                    unichar chars[jointMaxSteps];
                    for (uint8_t k = 0; k < h.len; ++k) chars[k] = net.idToChar[h.ids[k]];
                    NSString *word = [NSString stringWithCharacters:chars length:h.len];
                    if (acceptable(word)) {
                        finished.push_back({fin, word});
                        if (fin > bestFinished) bestFinished = fin;
                    }
                }
            }

            if (step == stepsLimit) continue;
            const float need = nextFloor - h.sum;
            const float rawFloor = need + 12.f - net.maxHanziBias;
            for (size_t t = 4; t < beamVocab; ++t) {
                float raw = float(row[t]);
                if (raw <= rawFloor) continue;
                float sc = raw + bias[t] - 12.f;
                if (sc <= need || !net.idToChar[t]) continue;
                float tot = h.sum + sc;
                auto pos = std::find_if(nextTop.begin(), nextTop.end(), [&](const Cand &c) { return tot > c.sum; });
                nextTop.insert(pos, {tot, uint16_t(bi), uint16_t(t)});
                if (nextTop.size() > jointBeamWidth) nextTop.resize(jointBeamWidth);
                if (nextTop.size() == jointBeamWidth) nextFloor = nextTop.back().sum;
            }
        }

        if (step == stepsLimit || nextTop.empty()) break;
        // Early stop when even a zero-cost continuation + EOS cannot beat top finished hypothesis
        double optimistic = double(nextTop.front().sum) / std::pow(double(step + 2), eosLengthAlpha);
        if (finished.size() >= 3 && optimistic < bestFinished - 0.35) break;

        std::vector<ActiveHyp> nextActive;
        nextActive.reserve(nextTop.size());
        for (const auto &c : nextTop) {
            ActiveHyp nh = active[c.beam];
            nh.ids[nh.len] = c.tok;
            nh.len += 1;
            nh.sum = c.sum;
            nh.parentNode = uint16_t(old + c.beam);
            nextActive.push_back(nh);
        }
        active = std::move(nextActive);
    }

    std::sort(finished.begin(), finished.end(), [](const FinishedHyp &a, const FinishedHyp &b) {
        return a.score > b.score;
    });
    NSMutableSet<NSString *> *seen = [NSMutableSet setWithCapacity:8];
    for (const auto &f : finished) {
        if ([seen containsObject:f.text]) continue;
        [seen addObject:f.text];
        emit(f.text, f.score);
        if (seen.count >= 5) break;
    }
}

// Phonetically-constrained beam search on v2 Joint Model: conditions on <bos>+context+input+<sep>
// while restricting each character position to true readings of the segmented syllable/initial.
template<class Emit>
inline void runConstrainedJointBeam(Model &net, NSString *context, NSString *input,
                                    const std::vector<Path> &paths, const Readings &index, Emit emit) {
    if (!net.joint || paths.empty() || !input.length) return;
    auto cancelled = [&]() { return net.prefix && net.prefix->abandoned.load(std::memory_order_relaxed); };

    Tree baseTree;
    baseTree.nodes = {2};
    baseTree.parents = {-1};
    baseTree.positions = {0};
    for (NSUInteger j = context.length > qp_native::context ? context.length - qp_native::context : 0;
         j < context.length; ++j) {
        baseTree.parents.push_back(Tree::Id(baseTree.nodes.size()) - 1);
        baseTree.positions.push_back(Tree::Id(baseTree.nodes.size()));
        baseTree.nodes.push_back(net.ids[[context characterAtIndex:j]]);
    }
    for (NSUInteger j = 0; j < input.length; ++j) {
        unichar ch = [input characterAtIndex:j];
        Tree::Id tok = 0;
        if (ch >= 'a' && ch <= 'z') tok = Tree::tokKeyA + Tree::Id(ch - 'a');
        else if (ch == '\'') tok = Tree::tokApos;
        else continue;
        baseTree.parents.push_back(Tree::Id(baseTree.nodes.size()) - 1);
        baseTree.positions.push_back(Tree::Id(baseTree.nodes.size()));
        baseTree.nodes.push_back(tok);
    }
    baseTree.parents.push_back(Tree::Id(baseTree.nodes.size()) - 1);
    baseTree.positions.push_back(Tree::Id(baseTree.nodes.size()));
    baseTree.nodes.push_back(Tree::tokSep);

    const size_t prefCount = baseTree.nodes.size();
    const size_t sepNode = prefCount - 1;
    constexpr size_t kWidth = 8;

    struct Hyp {
        float total = 0.f;
        uint16_t parent = 0;
        std::array<uint16_t, maxParts> ids{};
    };

    struct SavedStep {
        size_t nodeCount = 0;
        std::vector<Hyp> kept;
    };
    Tree savedTree;
    std::array<Halves, maxLayers> savedKV;
    std::vector<SavedStep> savedSteps;
    Parts savedParts;

    for (size_t pi = 0; pi < paths.size(); ++pi) {
        if (cancelled()) return;
        const auto &path = paths[pi];
        const Parts &parts = path.second;
        const size_t m = parts.size();
        const size_t effWidth = (pi >= 2) ? 4 : ((m >= 7) ? 6 : kWidth);
        const size_t maxNodes = prefCount + m * kWidth + 6;
        if (m < 2 || m > maxParts || maxNodes > Tree::maxNodes) continue;

        size_t startPos = 0;
        Tree tree;
        std::array<Halves, maxLayers> beamKV;
        std::vector<Hyp> kept;

        size_t common = 0;
        if (pi > 0 && !savedSteps.empty()) {
            while (common < savedSteps.size() && common < m && savedParts[common] == parts[common])
                ++common;
        }
        if (common > 0 && common < m) {
            startPos = common;
            const size_t reuseNodes = savedSteps[common - 1].nodeCount;
            tree.nodes.assign(savedTree.nodes.begin(), savedTree.nodes.begin() + reuseNodes);
            tree.parents.assign(savedTree.parents.begin(), savedTree.parents.begin() + reuseNodes);
            tree.positions.assign(savedTree.positions.begin(), savedTree.positions.begin() + reuseNodes);
            kept = savedSteps[common - 1].kept;
            if (kept.size() > effWidth) kept.resize(effWidth);
            net.temp.reserve(maxNodes, net.d, net.f);
            for (size_t l = 0; l < net.numLayers; ++l) {
                beamKV[l].resize(net.kvStride * maxNodes);
                std::copy_n(savedKV[l].begin(), net.kvStride * reuseNodes, beamKV[l].begin());
            }
        } else {
            tree = baseTree;
            net.temp.reserve(maxNodes, net.d, net.f);
            size_t shared = net.prefix ? net.prefix->shared(tree) : 0;
            if (shared) {
                std::copy_n(net.prefix->hidden.begin(), shared * net.d, net.temp.attention.begin());
                for (size_t l = 0; l < net.numLayers; ++l) {
                    beamKV[l].resize(net.kvStride * maxNodes);
                    const size_t avail = std::min(net.prefix->kv[l].size(), net.kvStride * shared);
                    std::copy_n(net.prefix->kv[l].begin(), avail, beamKV[l].begin());
                }
            }
            if (shared < prefCount) {
                if (!net.update(tree, shared, &beamKV)) return;
                if (net.prefix && net.prefix->count < prefCount && prefCount <= Prefix::limit) {
                    net.prefix->remember(tree, net.temp.attention, net.d);
                    for (size_t l = 0; l < net.numLayers; ++l) {
                        net.prefix->kv[l].resize(net.kvStride * prefCount);
                        std::copy_n(beamKV[l].begin(), net.kvStride * prefCount, net.prefix->kv[l].begin());
                    }
                }
            }
            kept.resize(1);
            kept[0].parent = uint16_t(sepNode);
        }

        bool ok = true;
        for (size_t pos = startPos; pos < m; ++pos) {
            if (cancelled()) return;
            size_t old = sepNode;
            if (pos > 0) {
                old = tree.nodes.size();
                for (const auto &h : kept) {
                    tree.nodes.push_back(h.ids[pos - 1]);
                    tree.parents.push_back(h.parent);
                    tree.positions.push_back(Tree::Id(prefCount + pos - 1));
                }
                if (!net.update(tree, old, &beamKV)) { ok = false; break; }
            }
            auto it = index.tokens.find(parts[pos]);
            if (it == index.tokens.end() || it->second.empty()) { ok = false; break; }
            const auto &allowed = it->second;

            struct Hit { float score; uint16_t parentIdx, tok; };
            std::vector<Hit> hits;
            hits.reserve(kept.size() * allowed.size());
            for (size_t i = 0; i < kept.size(); ++i) {
                const size_t nodeIdx = (pos == 0) ? sepNode : (old + i);
                const float base = kept[i].total;
                for (uint16_t t : allowed) {
                    float val = base + net.tokenScore(nodeIdx, t);
                    if (std::isfinite(val)) hits.push_back({val, uint16_t(i), t});
                }
            }
            if (hits.empty()) { ok = false; break; }
            const size_t take = std::min(hits.size(), effWidth);
            std::partial_sort(hits.begin(), hits.begin() + take, hits.end(), [](const Hit &a, const Hit &b) {
                return a.score != b.score ? a.score > b.score : a.tok < b.tok;
            });
            std::vector<Hyp> nextKept;
            nextKept.reserve(take);
            for (size_t i = 0; i < take; ++i) {
                const auto &hit = hits[i];
                Hyp nh = kept[hit.parentIdx];
                nh.ids[pos] = hit.tok;
                nh.total = hit.score;
                nh.parent = uint16_t((pos == 0) ? sepNode : (old + hit.parentIdx));
                nextKept.push_back(nh);
            }
            kept = std::move(nextKept);

            if (pi == 0 && paths.size() >= 2 && pos + 1 < m) {
                if (savedSteps.empty()) savedParts = parts;
                savedSteps.push_back({tree.nodes.size(), kept});
            }
        }
        if (pi == 0 && !savedSteps.empty()) {
            const size_t maxSaved = savedSteps.back().nodeCount;
            savedTree.nodes.assign(tree.nodes.begin(), tree.nodes.begin() + maxSaved);
            savedTree.parents.assign(tree.parents.begin(), tree.parents.begin() + maxSaved);
            savedTree.positions.assign(tree.positions.begin(), tree.positions.begin() + maxSaved);
            for (size_t l = 0; l < net.numLayers; ++l)
                savedKV[l].assign(beamKV[l].begin(), beamKV[l].begin() + net.kvStride * maxSaved);
        }
        if (!ok) continue;

        size_t candCount = 0;
        for (const auto &h : kept) {
            if (double(h.total) / double(m) < -7.5) break;
            if (++candCount >= 4) break;
        }
        if (!candCount) continue;

        // Score <eos> directly on the top <=4 beam leaves so VariantRanker gets exact Joint keyScores for free!
        const size_t leafStart = tree.nodes.size();
        for (size_t ci = 0; ci < candCount; ++ci) {
            tree.nodes.push_back(kept[ci].ids[m - 1]);
            tree.parents.push_back(kept[ci].parent);
            tree.positions.push_back(Tree::Id(prefCount + m - 1));
        }
        if (!net.update(tree, leafStart, &beamKV)) continue;

        const double denom = std::pow(double(m + 1), eosLengthAlpha);
        for (size_t ci = 0; ci < candCount; ++ci) {
            const auto &h = kept[ci];
            const float eosSc = net.tokenScore(leafStart + ci, Tree::tokEos);
            const double jointSc = double(h.total + eosSc) / denom;
            unichar chars[maxParts];
            for (size_t i = 0; i < m; ++i) chars[i] = index.chars[h.ids[i]];
            NSString *word = [NSString stringWithCharacters:chars length:m];
            if (acceptable(word)) {
                emit(word, path.first, jointSc);
            }
        }
    }
}

// ==================== Legacy v1 DP Syllable Search (retained for v1 models) ====================

inline bool isRareStandaloneSyllable(const Key &s) {
    return s == "ei" || s == "yo" || s == "lo" || s == "den" || s == "tei" ||
           s == "kei" || s == "cei" || s == "sei" || s == "nou" || s == "fou" ||
           s == "pou" || s == "nia" || s == "eng";
}

inline std::vector<Path> segments(const Key &key, const Readings &index, bool allowTwoMixed = false, size_t maxPaths = 2) {
    if (key.size() < 3 || key.size() > 38) return {};
    size_t vowelCount = 0;
    bool hasIUV = false;
    for (char c : key) {
        if (c == 'i' || c == 'u' || c == 'v') { hasIUV = true; ++vowelCount; }
        else if (c == 'a' || c == 'e' || c == 'o') ++vowelCount;
    }
    const bool mixedMode = hasIUV || vowelCount >= 2;

    std::vector<std::vector<Path>> paths(key.size() + 1);
    paths[0].emplace_back(0., Parts{});
    for (size_t i = 0; i < key.size(); i++) {
        auto &heads = paths[i];
        if (heads.empty()) continue;
        std::sort(heads.rbegin(), heads.rend());
        if (heads.size() > 14) heads.resize(14);
        std::vector<int> headSylIds(heads.size(), -1);
        for (size_t hi = 0; hi < heads.size(); ++hi) {
            const auto &pr = heads[hi].second;
            if (!pr.empty() && !pr.back().empty() && pr.back()[0] != '*')
                headSylIds[hi] = t9PriorIdForSyllable(pr.back().c_str());
        }
        uint32_t code = 0;
        for (size_t j = i; j < std::min(i + 6, key.size()); j++) {
            code = (code << 5) | uint32_t(key[j] - 'a' + 1);
            const size_t len = j + 1 - i;
            auto append = [&](const Key &label, double reward, int curSid = -1) {
                for (size_t hi = 0; hi < heads.size(); ++hi) {
                    const auto &[score, prev] = heads[hi];
                    if (prev.size() >= maxParts) continue;
                    double stepRwd = reward;
                    if (curSid >= 0) {
                        const int uCost = prev.empty() ? int(kT9SylStartCost[curSid]) : int(kT9SylUniCost[curSid]);
                        stepRwd += std::clamp(0.0040 * double(48 - uCost), -0.48, 0.20);
                        if (headSylIds[hi] >= 0)
                            stepRwd += 0.0065 * double(t9SyllableBigramBonus(headSylIds[hi], curSid));
                    }
                    auto &next = paths[j + 1].emplace_back(score + stepRwd, prev);
                    next.second.push_back(label);
                }
            };
            if (len >= 2 && index.isLegalCode(code)) {
                Key sub = key.substr(i, len);
                const int sid = t9PriorIdForSyllable(sub.c_str());
                const double rwd = isRareStandaloneSyllable(sub) ? -2.20 : (-1.0 + 0.05 * double(len));
                append(sub, rwd, sid);
            }
            if (len == 1 && (key[i] == 'a' || key[i] == 'e' || key[i] == 'o')) {
                // "*a"/"*e"/"*o" already contain exact "a"/"e"/"o" (啊/哦/饿) PLUS ai/an/ang/ao/ei/en/er/ou (爱/矮/二/欧)!
                append("*" + key.substr(i, 1), (i + 1 == key.size()) ? -1.65 : -1.95);
            } else if (len == 1 && index.validInitial[key[i] - 'a']) {
                append("*" + key.substr(i, 1), -2.4);
            } else if (len == 2 && key[j] == 'h' && (key[i] == 'z' || key[i] == 'c' || key[i] == 's')) {
                // -2.60 keeps *zh/*ch/*sh alive for corrupted-vowel typos (shji/chfan/zhsn) while keeping *s+*h (-4.80) within 2.20 (< 3.0)!
                append("*" + key.substr(i, 2), mixedMode ? -2.65 : -2.45);
            }
        }
    }
    std::vector<Path> result;
    for (const auto &[score, path] : paths.back()) {
        const size_t abbrCount = std::count_if(path.begin(), path.end(), [](const Key &s) { return s[0] == '*'; });
        if (path.size() == 2) {
            if (!allowTwoMixed || abbrCount != 1) continue;
        } else if (path.size() < 3 || path.size() > maxParts || !abbrCount) {
            continue;
        }
        result.emplace_back(score, path);
    }
    if (result.empty()) return {};
    std::sort(result.rbegin(), result.rend());
    if (result.size() > maxPaths) result.resize(maxPaths);
    const double peak = result.front().first;
    for (auto &entry : result) entry.first -= peak;
    result.erase(std::remove_if(result.begin(), result.end(), [&](const Path &entry) {
        if (entry.first < -3.0) return true;
        for (const auto &part : entry.second) if (!index.tokens.count(part)) return true;
        return false;
    }), result.end());
    return result;
}

struct Search {
    struct Hypothesis {
        float total = 0;
        uint16_t parent = 0;
        std::array<uint16_t, maxParts> ids{};
    };
    struct Step {
        Key part;
        size_t nodes;
        std::vector<Hypothesis> kept;
    };
    std::array<Halves, maxLayers> kv;
    std::vector<Step> steps;
    Tree tree;
    NSString *cachedCtx = @"";
    size_t rootNodes = 1;

    size_t shared(const Parts &parts, NSString *ctx = @"") const {
        NSString *normCtx = ctx ?: @"";
        if (![cachedCtx isEqualToString:normCtx]) return 0;
        size_t n = 0;
        while (n < steps.size() && n < parts.size() && steps[n].part == parts[n]) ++n;
        return n;
    }
    bool run(const Parts &parts, const Readings &index, Model &net, NSString *ctx = @"", size_t customBeam = 0) {
        NSString *normCtx = ctx ?: @"";
        if (![cachedCtx isEqualToString:normCtx]) {
            steps.clear();
            cachedCtx = [normCtx copy];
        }
        const size_t take = shared(parts, normCtx);
        if (take == parts.size()) return true;
        steps.resize(take);
        if (!take) {
            if (!normCtx.length) {
                rootNodes = 1;
                tree.nodes = {2};
                tree.parents = {-1};
                tree.positions = {0};
                kv = index.rootKV;
            } else {
                tree.nodes = {2};
                tree.parents = {-1};
                tree.positions = {0};
                const NSUInteger cLen = normCtx.length;
                const NSUInteger startJ = cLen > net.contextLimit ? (cLen - net.contextLimit) : 0;
                for (NSUInteger j = startJ; j < cLen; ++j) {
                    tree.parents.push_back(Tree::Id(tree.nodes.size()) - 1);
                    tree.positions.push_back(Tree::Id(tree.nodes.size()));
                    tree.nodes.push_back(net.ids[[normCtx characterAtIndex:j]]);
                }
                rootNodes = tree.nodes.size();
                net.temp.reserve(rootNodes + maxPos0Beam + (maxParts - 1) * beamWidth, net.d, net.f);
                if (!net.update(tree, 0, &kv)) {
                    cachedCtx = @"";
                    return false;
                }
            }
        }
        size_t old = take ? steps.back().nodes : 0;
        tree.nodes.resize(std::max(old, rootNodes));
        tree.parents.resize(tree.nodes.size());
        tree.positions.resize(tree.nodes.size());
        Hypothesis rootHyp{};
        rootHyp.parent = uint16_t(rootNodes - 1);
        const std::vector<Hypothesis> root(1, rootHyp);
        bool hasFullPart = false, hasWildPart = false;
        for (const auto &pt : parts) {
            if (!pt.empty() && pt[0] == '*') hasWildPart = true;
            else if (pt.size() >= 2) hasFullPart = true;
        }
        const bool isMixedParts = hasFullPart && hasWildPart;
        for (size_t pos = take; pos < parts.size(); pos++) {
            const auto &prev = pos ? steps.back().kept : root;
            if (pos) for (const auto &entry : prev) {
                tree.nodes.push_back(entry.ids[pos - 1]);
                tree.parents.push_back(entry.parent);
                tree.positions.push_back(Tree::Id(rootNodes - 1 + pos));
            }
            const size_t n = tree.nodes.size();
            check(n <= rootNodes + maxPos0Beam + (maxParts - 1) * beamWidth && (!pos || n - old == prev.size()));
            if (pos) {
                net.temp.reserve(n, net.d, net.f);
                if (!net.update(tree, old, &kv, rootNodes == 1)) return false;
            }
            struct Hit { float score; uint16_t parent, token; };
            const auto &allowed = index.tokens.at(parts[pos]);
            std::vector<Hit> hits;
            hits.reserve(prev.size() * allowed.size());
            const bool useRootFast = (!pos && rootNodes == 1);
            const bool wildPos = isMixedParts && !parts[pos].empty() && parts[pos][0] == '*';
            const int initLen = wildPos ? (int(parts[pos].size()) - 1) : 0;
            for (size_t i = 0; i < prev.size(); i++) for (auto t : allowed) {
                float tokSc = useRootFast ? index.rootScores[t]
                                          : net.tokenScore(pos ? (old + i) : (rootNodes - 1), t);
                if (wildPos && index.primaryLen[t] > 0) {
                    const int sv = int(index.primaryLen[t]) - initLen;
                    tokSc += (sv <= 1) ? -0.09f : (sv >= 3 ? 0.07f : 0.03f);
                }
                const float value = prev[i].total + tokSc;
                if (std::isfinite(value)) hits.push_back({value, uint16_t(i), t});
            }
            if (hits.empty()) return false;
            const size_t baseBeam = customBeam ? customBeam : ((net.d > 256) ? size_t(10) : (net.modern ? size_t(14) : size_t(12)));
            const size_t pos0Beam = customBeam ? std::min<size_t>(maxPos0Beam, customBeam + 5)
                                               : ((!parts[0].empty() && parts[0][0] == '*')
                                                      ? ((net.d > 256) ? size_t(24) : size_t(32))
                                                      : ((net.d > 256) ? size_t(16) : size_t(20)));
            const size_t effBeam = (pos == 0 && parts.size() >= 2 && (net.modern || customBeam > 0)) ? pos0Beam : baseBeam;
            const size_t width = std::min(hits.size(), effBeam);
            std::partial_sort(hits.begin(), hits.begin() + width, hits.end(), [](const Hit &a, const Hit &b) {
                if (a.score != b.score) return a.score > b.score;
                return a.parent != b.parent ? a.parent < b.parent : a.token < b.token;
            });
            Step next{parts[pos], n, {}};
            next.kept.reserve(width);
            for (size_t i = 0; i < width; i++) {
                const Hit &hit = hits[i];
                auto &h = next.kept.emplace_back(prev[hit.parent]);
                h.ids[pos] = hit.token;
                h.total = hit.score;
                h.parent = uint16_t(pos ? (old + hit.parent) : (rootNodes - 1));
            }
            steps.push_back(std::move(next));
            old = n;
        }
        return true;
    }
    template<class Offer>
    void emit(const Path &path, const Readings &index, Offer offer) const {
        const size_t n = path.second.size();
        for (const auto &item : steps[n - 1].kept) {
            double average = double(item.total) / n;
            if (average < -6.75) break;
            unichar chars[maxParts];
            for (size_t i = 0; i < n; i++) chars[i] = index.chars[item.ids[i]];
            NSString *word = [NSString stringWithCharacters:chars length:n];
            if (acceptable(word)) offer(word, average, path.first);
        }
    }
};

struct SearchState {
    std::array<Search, 3> slots;
    Search &pickSlot(const Parts &parts, NSString *ctx, size_t fallbackIdx) {
        size_t bestIdx = 0, bestShared = slots[0].shared(parts, ctx);
        for (size_t s = 1; s < slots.size(); ++s) {
            size_t sh = slots[s].shared(parts, ctx);
            if (sh > bestShared) { bestShared = sh; bestIdx = s; }
        }
        if (bestShared > 0) return slots[bestIdx];
        return slots[std::min(fallbackIdx, slots.size() - 1)];
    }
    template<class Offer>
    void run(const std::vector<Path> &paths, const Readings &index, Model &net, Offer offer, NSString *ctx = @"") {
        if (paths.empty()) return;
        for (size_t i = 0; i < paths.size(); i++) {
            auto &search = pickSlot(paths[i].second, ctx, i);
            if (!search.run(paths[i].second, index, net, ctx)) return;
            search.emit(paths[i], index, offer);
        }
    }
    template<class OfferIdx>
    void runIndexed(const std::vector<Path> &paths, const Readings &index, Model &net, NSString *ctx, OfferIdx offer) {
        if (paths.empty()) return;
        for (size_t i = 0; i < paths.size(); i++) {
            auto &search = pickSlot(paths[i].second, ctx, i);
            if (!search.run(paths[i].second, index, net, ctx)) return;
            search.emit(paths[i], index, [&](NSString *w, double avg, double cost) {
                offer(w, avg, cost, i);
            });
        }
    }
};
} // namespace qp_variant
