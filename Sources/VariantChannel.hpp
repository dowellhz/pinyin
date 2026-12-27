#pragma once
#import "Engine.h"
#include "NativeRanker.hpp"
#include <array>
#include <map>
#include <set>

// Pure pronunciation index (no second neural network). Compatible with both
// 8M and 16M (INT8 and INT4) models.
namespace qp_variant {
using namespace qp_native;
using Key = std::string;
constexpr size_t classes = 405, maxLetters = 40, cutoff = 6000;
constexpr size_t legacyChannelParams = 66752;
constexpr unsigned hanStart = 0x4e00, hanEnd = 0xa000;

inline bool digraph(const Key &s) {
    return s.size() >= 2 && s[1] == 'h' && (s[0] == 'z' || s[0] == 'c' || s[0] == 's');
}

inline void check(bool ok) {
    if (!ok) throw std::runtime_error("Invalid QingPin reading index");
}

inline uint32_t encodeSyllable(const char *s, size_t len) {
    uint32_t code = 0;
    for (size_t i = 0; i < len; i++) code = (code << 5) | uint32_t(s[i] - 'a' + 1);
    return code;
}

struct Readings {
    std::vector<Key> syllables{""};
    std::set<Key> legal;
    std::vector<uint32_t> legalCodes;
    std::array<bool, 26> validInitial{};
    std::map<Key, std::vector<uint16_t>> tokens;
    std::array<unichar, cutoff> chars{};
    std::array<uint8_t, cutoff> primaryLen{};
    std::array<Halves, maxLayers> rootKV;
    Floats rootScores;
    std::vector<uint32_t> start;
    std::vector<uint16_t> ids;

    bool isLegalCode(uint32_t code) const {
        return std::binary_search(legalCodes.begin(), legalCodes.end(), code);
    }

    bool canParse(const char *s, size_t n) const {
        if (!n || n > MaxInput) return false;
        uint64_t reach = 1;
        for (size_t i = 0; i < n; i++) {
            if (!((reach >> i) & 1)) continue;
            uint32_t code = 0;
            for (size_t j = i; j < n && j < i + 6; j++) {
                code = (code << 5) | uint32_t(s[j] - 'a' + 1);
                if (isLegalCode(code)) reach |= 1ULL << (j + 1);
            }
        }
        return (reach >> n) & 1;
    }

    void reachMasks(const char *s, size_t n, uint64_t &left, uint64_t &right) const {
        left = 1;
        for (size_t i = 0; i < n; i++) {
            if (!((left >> i) & 1)) continue;
            uint32_t code = 0;
            for (size_t j = i; j < n && j < i + 6; j++) {
                code = (code << 5) | uint32_t(s[j] - 'a' + 1);
                if (isLegalCode(code)) left |= 1ULL << (j + 1);
            }
        }
        right = 1ULL << n;
        for (size_t i = n; i--;) {
            uint32_t code = 0;
            for (size_t j = i; j < n && j < i + 6; j++) {
                code = (code << 5) | uint32_t(s[j] - 'a' + 1);
                if (((right >> (j + 1)) & 1) && isLegalCode(code)) {
                    right |= 1ULL << i;
                    break;
                }
            }
        }
    }

    void prepare(Model &net) {
        Tree root;
        net.temp.reserve(1, net.d, net.f);
        check(net.update(root, 0, &rootKV));
        rootScores.resize(cutoff);
        for (size_t i = 4; i < cutoff; i++) rootScores[i] = net.tokenScore(0, i);
    }

    void read(Reader &src, const Model &net) {
        auto number = [&]() { uint16_t v; src.get(&v, 2); return v; };
        const auto count = number(), total = number();
        check(classes - 1 <= count && count <= total && total <= 512);
        legalCodes.reserve(count);
        for (unsigned i = 1; i <= total; i++) {
            char value[7]; src.get(value, 7);
            const size_t len = std::strlen(value);
            check(!value[6] && len && std::strspn(value, "abcdefghijklmnopqrstuvwxyz") == len);
            syllables.emplace_back(value, len);
            if (i <= count) {
                check(legal.insert(syllables.back()).second);
                legalCodes.push_back(encodeSyllable(value, len));
                if (len > 1) validInitial[value[0] - 'a'] = true;
            }
        }
        std::sort(legalCodes.begin(), legalCodes.end());
        start.reserve(hanEnd - hanStart + 1);
        ids.reserve(32768);
        for (unsigned ch = hanStart; ch < hanEnd; ch++) {
            start.push_back(uint32_t(ids.size()));
            auto first = number();
            uint8_t n; src.get(&n, 1);
            check(first <= count && n <= 32);
            bool valid = !first;
            for (int i = 0; i < n; i++) {
                auto id = number();
                check(id && id <= total);
                ids.push_back(id);
                if (id == first) valid = true;
            }
            check(valid);
            const int64_t token = net.ids[ch];
            if (!first || token < 4 || token >= int64_t(cutoff)) continue;
            chars[token] = ch;
            const auto &s = syllables[first];
            primaryLen[token] = uint8_t(s.size());
            tokens[s].push_back(token);
            tokens["*" + s.substr(0, 1)].push_back(token);
            if (digraph(s)) tokens["*" + s.substr(0, 2)].push_back(token);
            // Index secondary polyphone readings ONLY into exact full-syllable tokens[as] (e.g. yhang->银行, yyue->音乐),
            // never into single-letter wildcard tokens["*x"] (preventing archaic readings like 不=fou or 说=yue from polluting initials!).
            if (net.joint && token < 2200 && n > 1) {
                const uint32_t baseIdx = start.back();
                for (int i = 0; i < n; i++) {
                    auto altId = ids[baseIdx + i];
                    if (altId == first || !altId || altId > count) continue;
                    const auto &as = syllables[altId];
                    if (as.size() < 2) continue;
                    tokens[as].push_back(token);
                }
            }
        }
        start.push_back(uint32_t(ids.size()));
        for (auto &kv : tokens) {
            std::sort(kv.second.begin(), kv.second.end());
            kv.second.erase(std::unique(kv.second.begin(), kv.second.end()), kv.second.end());
        }
    }

    bool matches(NSString *text, const Key &key, bool shortened) const {
        if (key.size() > MaxInput) return false;
        uint64_t full = 1, partial = 0;
        for (NSUInteger i = 0; i < text.length; i++) {
            unsigned ch = [text characterAtIndex:i];
            if (ch < hanStart || ch >= hanEnd) return false;
            uint64_t nextFull = 0, nextPartial = 0;
            for (uint64_t bits = full | partial; bits; bits &= bits - 1) {
                size_t pos = __builtin_ctzll(bits);
                if (pos >= key.size()) continue;
                for (uint32_t j = start[ch - hanStart]; j < start[ch - hanStart + 1]; j++) {
                    const auto &s = syllables[ids[j]];
                    if (s[0] != key[pos]) continue;
                    if (!key.compare(pos, s.size(), s)) {
                        uint64_t bit = 1ULL << (pos + s.size());
                        if ((full >> pos) & 1) nextFull |= bit;
                        if ((partial >> pos) & 1) nextPartial |= bit;
                    }
                    if (!shortened || s.size() <= 1) continue;
                    nextPartial |= 1ULL << (pos + 1);
                    if (s.size() > 2 && digraph(s) && pos + 1 < key.size() && key[pos + 1] == 'h')
                        nextPartial |= 1ULL << (pos + 2);
                }
            }
            if (!(nextFull | nextPartial)) return false;
            full = nextFull;
            partial = nextPartial;
        }
        return ((shortened ? partial : full) >> key.size()) & 1;
    }

    // Compute Abbreviation Compression Length Prior for mixed-pinyin candidates:
    // Longer syllables (dan/dian/zhong/zhuang) save 2..5 keystrokes when abbreviated, whereas 2-letter
    // light function syllables (de/le/ne/zi/si) save only 1 keystroke and are much less often selectively abbreviated.
    float mixedCompressionBonus(NSString *text, const Key &key) const {
        const size_t m = text.length, kLen = key.size();
        if (m < 2 || m > 16 || kLen <= m || kLen > MaxInput) return 0.0f;
        int saved[MaxInput + 1], abbrs[MaxInput + 1];
        std::fill_n(saved, kLen + 1, -1);
        std::fill_n(abbrs, kLen + 1, 0);
        saved[0] = 0;
        for (size_t i = 0; i < m; ++i) {
            unsigned ch = [text characterAtIndex:i];
            if (ch < hanStart || ch >= hanEnd) return 0.0f;
            int nextSaved[MaxInput + 1], nextAbbrs[MaxInput + 1];
            std::fill_n(nextSaved, kLen + 1, -1);
            std::fill_n(nextAbbrs, kLen + 1, 0);
            auto relax = [&](size_t dst, int sv, int ab) {
                if (dst <= kLen && sv > nextSaved[dst]) {
                    nextSaved[dst] = sv;
                    nextAbbrs[dst] = ab;
                }
            };
            for (size_t pos = 0; pos < kLen; ++pos) {
                if (saved[pos] < 0) continue;
                for (uint32_t j = start[ch - hanStart]; j < start[ch - hanStart + 1]; ++j) {
                    const auto &s = syllables[ids[j]];
                    if (s.empty() || s[0] != key[pos]) continue;
                    if (pos + s.size() <= kLen && !key.compare(pos, s.size(), s)) {
                        relax(pos + s.size(), saved[pos], abbrs[pos]);
                    }
                    if (s.size() > 1) {
                        relax(pos + 1, saved[pos] + int(s.size()) - 1, abbrs[pos] + 1);
                        if (s.size() > 2 && digraph(s) && pos + 1 < kLen && key[pos + 1] == 'h') {
                            relax(pos + 2, saved[pos] + int(s.size()) - 2, abbrs[pos] + 1);
                        }
                    }
                }
            }
            std::copy_n(nextSaved, kLen + 1, saved);
            std::copy_n(nextAbbrs, kLen + 1, abbrs);
        }
        if (saved[kLen] < 0 || abbrs[kLen] <= 0) return 0.0f;
        const float avgSaved = float(saved[kLen]) / float(abbrs[kLen]);
        return std::clamp((avgSaved - 1.65f) * 0.45f, -0.35f, 0.55f);
    }
};

struct Channel {
    Readings index;

    Channel(NSData *data, NSDictionary *meta, const Model &model) {
#if TARGET_OS_IOS
        check(data.length > 64 && data.length < 1024 * 1024 && (model.d == 256 || model.d == 384));
#else
        check(data.length < 1024 * 1024 && (model.d == 256 || model.d == 384) &&
              [meta[@"variants"] isEqual:checksum(data)]);
#endif
        Reader src(data);
        char magic[8]; src.get(magic, 8);
        const bool legacy = !std::memcmp(magic, "QPVAR001", 8);
        const bool tableOnly = !std::memcmp(magic, "QPRDG001", 8);
        check(legacy || tableOnly);
        for (NSString *key in @[@"graph", @"vocabulary"]) {
            uint8_t bytes[32]; src.get(bytes, sizeof(bytes));
            NSMutableString *hash = [NSMutableString stringWithCapacity:64];
            for (auto b : bytes) [hash appendFormat:@"%02x", b];
            check([meta[key] isEqual:hash]);
        }
        if (legacy) {
            const size_t skip = legacyChannelParams * sizeof(float);
            check(src.left >= skip);
            src.data += skip;
            src.left -= skip;
        }
        index.read(src, model);
        check(!src.left);
    }
};
} // namespace qp_variant
