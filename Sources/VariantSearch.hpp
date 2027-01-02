#pragma once
#include "VariantChannel.hpp"
#include "T9SyllablePrior.h"

// Deterministic syllable-constrained segmentation and KV-cached neural beam search.
namespace qp_variant {
using Parts = std::vector<Key>;
using Path = std::pair<double, Parts>;
constexpr size_t beamWidth = 16, maxPos0Beam = 32, maxParts = 16;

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
    void runIndexed(const std::vector<Path> &paths, const Readings &index, Model &net, NSString *ctx, OfferIdx offer,
                    size_t customBeam = 0) {
        if (paths.empty()) return;
        for (size_t i = 0; i < paths.size(); i++) {
            auto &search = pickSlot(paths[i].second, ctx, i);
            if (!search.run(paths[i].second, index, net, ctx, customBeam)) return;
            search.emit(paths[i], index, [&](NSString *w, double avg, double cost) {
                offer(w, avg, cost, i);
            });
        }
    }
};
} // namespace qp_variant
