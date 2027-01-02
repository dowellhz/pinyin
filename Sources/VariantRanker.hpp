#pragma once
#include "VariantSearch.hpp"
#include "VariantMlpWeights.hpp"
#include <climits>

// Unified spelling repair, mixed-pinyin, and abbreviation ranking.
// For v2 Joint Pinyin+Hanzi models, scores all variable-length candidates
// (2..10 chars + <eos>) and direct neural beam outputs under P(word, <eos> | ctx, keys).
namespace qp_variant {
inline std::unique_ptr<Channel> load(NSString *folder, Model &model) {
    auto read = [&](NSString *name) {
        return [NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:name]
                                      options:NSDataReadingMappedAlways error:nil];
    };
    NSData *data = read(@"variants.qpv");
    if (!data || data.length > 1024 * 1024) return {};
    NSData *metadata = read(@"model.json");
    id meta = metadata ? [NSJSONSerialization JSONObjectWithData:metadata options:0 error:nil] : nil;
    if (![meta isKindOfClass:NSDictionary.class]) return {};
    try {
        auto channel = std::make_unique<Channel>(data, meta, model);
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
    float qwertyBonus = 0.0f;
    bool twoEdit = false;
};

struct Option {
    NSString *text;
    Source source;
    double evidence;
};

inline bool isAdjacentKey(char a, char b) {
    static constexpr const char *kAdj[26] = {
        "qwsz","vghn","xdfv","serfcx","wrsd","drtgvc","ftyhbv","gyujnb",
        "uojk","huikmn","jiolm","kop","njk","bhjm","ipkl","ol","wa",
        "etdf","awedxz","ryfg","yihj","cfgb","qeas","zsdc","tugh","asx"
    };
    if (a < 'a' || a > 'z' || b < 'a' || b > 'z') return false;
    return std::strchr(kAdj[a - 'a'], b) != nullptr;
}

inline const char *adjacentKeys(char a) {
    static constexpr const char *kAdj[26] = {
        "qwsz","vghn","xdfv","serfcx","wrsd","drtgvc","ftyhbv","gyujnb",
        "uojk","huikmn","jiolm","kop","njk","bhjm","ipkl","ol","wa",
        "etdf","awedxz","ryfg","yihj","cfgb","qeas","zsdc","tugh","asx"
    };
    return (a >= 'a' && a <= 'z') ? kAdj[a - 'a'] : "";
}

// Physical QWERTY Key-Distance & Cross-Hand / Pinyin-Coda Log-Likelihood Priors:
inline bool isSameRowHorizontalAdj(char a, char b) {
    static constexpr const char *kRowAdj[26] = {
        "s", "vn", "xv", "sf", "wr", "dg", "fh", "gj",
        "uo", "hk", "jl", "k", "n", "bm", "ip", "o", "w",
        "et", "ad", "ry", "yi", "cb", "qe", "zc", "tu", "x"
    };
    if (a < 'a' || a > 'z' || b < 'a' || b > 'z') return false;
    return std::strchr(kRowAdj[a - 'a'], b) != nullptr;
}

inline bool isSameColVerticalAdj(char a, char b) {
    static constexpr const char *kColAdj[26] = {
        "qz", "gh", "df", "ec", "wd", "rv", "tb", "yn",
        "k", "um", "il", "op", "jk", "hj", "l", "l", "a",
        "f", "wx", "fg", "hj", "fg", "as", "sd", "gh", "as"
    };
    if (a < 'a' || a > 'z' || b < 'a' || b > 'z') return false;
    return std::strchr(kColAdj[a - 'a'], b) != nullptr;
}

inline float qwertyAdjBonus(char typed, char intended) {
    if (isSameRowHorizontalAdj(typed, intended)) return 0.22f;
    if (isSameColVerticalAdj(typed, intended)) return 0.04f;
    return -0.14f; // Cross-row diagonal stagger key (~1.35x pitch)
}

inline bool isLeftHandKey(char c) {
    return c == 'q' || c == 'w' || c == 'e' || c == 'r' || c == 't' ||
           c == 'a' || c == 's' || c == 'd' || c == 'f' || c == 'g' ||
           c == 'z' || c == 'x' || c == 'c' || c == 'v' || c == 'b';
}

inline float qwertySwapBonus(char a, char b) {
    if (isLeftHandKey(a) != isLeftHandKey(b)) return 0.18f; // Bimanual alternation race
    const char lo = std::min(a, b), hi = std::max(a, b);
    // High-frequency Pinyin coda/glide/retroflex transpositions (ng, in, an, en, on, ua, ia, iu, ui, ou, ao, ei, ai, sh, zh, ch)
    if ((lo == 'g' && hi == 'n') || (lo == 'i' && hi == 'n') || (lo == 'a' && hi == 'n') ||
        (lo == 'e' && hi == 'n') || (lo == 'n' && hi == 'o') || (lo == 'a' && hi == 'u') ||
        (lo == 'a' && hi == 'i') || (lo == 'i' && hi == 'u') || (lo == 'o' && hi == 'u') ||
        (lo == 'a' && hi == 'o') || (lo == 'e' && hi == 'i') ||
        (hi == 'h' && (lo == 's' || lo == 'z' || lo == 'c')) || (lo == 'c' && hi == 'h'))
        return 0.16f;
    return -0.06f;
}

inline float qwertyOmitBonus(char c) {
    if (c == 'n' || c == 'g' || c == 'i' || c == 'u' || c == 'a' || c == 'e' || c == 'o' || c == 'h')
        return 0.14f;
    return -0.08f;
}

inline bool isPhoneticInsertOrDelete(const char *s, size_t n, size_t pos, char ch, bool inserting) {
    if (ch == 'h' && pos > 0) {
        const char prev = s[pos - 1];
        if (prev == 'z' || prev == 'c' || prev == 's') return true;
    }
    if (ch == 'g' && pos >= 2 && s[pos - 1] == 'n') {
        const char prev2 = s[pos - 2];
        if (prev2 == 'a' || prev2 == 'e' || prev2 == 'i') {
            // Inserting 'g' before a/e/o/u (shen+ao -> shen+gao) or deleting 'g' before a/e/o/u (zhen+gei -> zhe+nei)
            // alters a g-initial syllable, NEVER a nasal -ng coda!
            const size_t nextIdx = inserting ? pos : (pos + 1);
            if (nextIdx < n && (s[nextIdx] == 'a' || s[nextIdx] == 'e' || s[nextIdx] == 'o' || s[nextIdx] == 'u'))
                return false;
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
        case EditKind::omit:     return 75;
    }
}

inline double repairEvidence(EditKind k, bool parseable) {
    if (!parseable) {
        switch (k) {
            case EditKind::phonetic: return 1.9;
            case EditKind::repeat:   return 2.0;
            case EditKind::swap:     return 1.8;
            case EditKind::adjacent: return 1.4;
            case EditKind::insert:   return 1.4;
            case EditKind::omit:     return 0.68;
        }
    }
    switch (k) {
        case EditKind::phonetic: return -0.4;
        case EditKind::repeat:   return 0.0;
        case EditKind::swap:     return -0.8;
        case EditKind::adjacent: return -1.8;
        case EditKind::insert:   return -1.4;
        case EditKind::omit:     return -2.35;
    }
}

inline bool matchTwoClassicPhonetic(const Key &key, NSString *word, const Readings &index,
                                    Engine *literal, int *outLexCost) {
    if (!word || word.length < 3 || word.length > 16) return false;
    const char *raw = key.c_str();
    const size_t n = key.size();
    struct OneStep { Key sp; size_t pos; };
    std::vector<OneStep> ones;
    ones.reserve(12);
    char b1[MaxInput + 2];
    auto tryMatch = [&](const char *s, size_t len, bool checkNow) -> bool {
        if (len < 3 || len > MaxInput || !index.canParse(s, len)) return false;
        Key k(s, len);
        if (checkNow && index.matches(word, k, false)) {
            const int c = [literal fullPathCost:k.c_str() length:int(len)];
            if (c != INT_MAX) {
                if (outLexCost) *outLexCost = c;
                return true;
            }
        }
        return false;
    };
    for (size_t i = 0; i < n; ++i) {
        if (!isPhoneticInsertOrDelete(raw, n, i, raw[i], false)) continue;
        std::memcpy(b1, raw, i);
        std::memcpy(b1 + i, raw + i + 1, n - i - 1);
        if (tryMatch(b1, n - 1, true)) return true;
        if (n - 1 >= 3) ones.push_back({Key(b1, n - 1), i});
    }
    if (n + 1 <= MaxInput) {
        for (size_t i = 0; i <= n; ++i) {
            for (char c : {'h', 'g'}) {
                if (!isPhoneticInsertOrDelete(raw, n, i, c, true)) continue;
                std::memcpy(b1, raw, i);
                b1[i] = c;
                std::memcpy(b1 + i + 1, raw + i, n - i);
                if (tryMatch(b1, n + 1, true)) return true;
                ones.push_back({Key(b1, n + 1), i + 1});
            }
        }
    }
    char b2[MaxInput + 2];
    for (const auto &st : ones) {
        const char *s1 = st.sp.c_str();
        const size_t n1 = st.sp.size();
        for (size_t j = st.pos; j < n1; ++j) {
            if (!isPhoneticInsertOrDelete(s1, n1, j, s1[j], false)) continue;
            std::memcpy(b2, s1, j);
            std::memcpy(b2 + j, s1 + j + 1, n1 - j - 1);
            if (tryMatch(b2, n1 - 1, true)) return true;
        }
        if (n1 + 1 <= MaxInput) {
            for (size_t j = st.pos; j <= n1; ++j) {
                for (char c : {'h', 'g'}) {
                    if (!isPhoneticInsertOrDelete(s1, n1, j, c, true)) continue;
                    std::memcpy(b2, s1, j);
                    b2[j] = c;
                    std::memcpy(b2 + j + 1, s1 + j, n1 - j);
                    if (tryMatch(b2, n1 + 1, true)) return true;
                }
            }
        }
    }
    return false;
}

inline std::vector<RepairProposal> proposeRepairs(const Key &key, const Readings &index,
                                                  Engine *literal, bool parseable,
                                                  uint64_t leftMask, uint64_t rightMask,
                                                  bool allowRepeatBypass = false,
                                                  size_t origChars = 0,
                                                  int *outOrigCost = nullptr,
                                                  bool attestedTwoWhole = false,
                                                  bool hasLongCorrected = false,
                                                  bool firstCorrected = false,
                                                  bool hasContext = false) {
    const size_t n = key.size();
    size_t lo = 0, hi = n;
    size_t unparseMaxL = 0, unparseMinR = n;
    bool wideDualGap = false;
    if (!parseable) {
        unparseMaxL = 63 - size_t(__builtin_clzll(leftMask));
        unparseMinR = size_t(__builtin_ctzll(rightMask));
        if (unparseMinR > unparseMaxL + 13) {
            if (n < 6 || n > 48) return {};
            wideDualGap = true;
            lo = n;
            hi = 0;
        } else {
            lo = unparseMinR > 7 ? unparseMinR - 7 : 0;
            hi = std::min(n, unparseMaxL + 6);
        }
    }

    bool hasRepeat = false;
    for (size_t i = 1; i < n; ++i) if (key[i] == key[i - 1]) { hasRepeat = true; break; }
    const int origCost = parseable ? [literal fullPathCost:key.c_str() length:int(n)] : INT_MAX;
    if (outOrigCost) *outOrigCost = origCost;
    if (parseable && origCost < 680 && !(allowRepeatBypass && hasRepeat) && !(hasContext && origChars == 2)) return {};
    if (parseable && !(allowRepeatBypass && hasRepeat) && origChars > 10 &&
        origCost <= int(origChars) * (hasLongCorrected ? 265 : 285)) return {};
    // On clean multi-word parseable sentences with strong per-char lexical support (<= 296/char),
    // skip the 700-neighbor keyboard scan and only check phonetic confusables!
    bool hasOrphanVowel = (n >= 4 && (key[0] == 'a' || key[0] == 'e' || key[0] == 'o'));
    for (size_t i = 1; i + 1 < n && !hasOrphanVowel; ++i) {
        if ((key[i] == 'a' || key[i] == 'e') && (key[i - 1] == 'e' || key[i - 1] == 'o'))
            hasOrphanVowel = true;
    }
    const bool phoneticOnly = parseable && !hasRepeat && !hasOrphanVowel &&
                              (attestedTwoWhole ||
                               (origChars == 3 && origCost <= 980) ||
                               (origChars == 4 && origCost <= 1140) ||
                               (origChars >= 5 && origCost <= int(origChars) * 268) ||
                               (origChars >= 6 && origCost <= int(origChars) * 280) ||
                               (origChars > 10 && origCost <= int(origChars) * 296));

    uint64_t unprotLetterMask = 0;
    if (phoneticOnly && !attestedTwoWhole && origChars >= 3 && origChars <= 10 && n <= 26) {
        uint64_t compMask = 0;
        NSArray<NSString *> *syls = [literal syllables:@(key.c_str()) compoundWords:&compMask];
        if (syls.count == origChars && compMask != ((1ULL << origChars) - 1ULL)) {
            size_t pos = 0;
            for (NSUInteger si = 0; si < origChars; ++si) {
                const size_t slen = syls[si].length;
                if (!((compMask >> si) & 1ULL)) {
                    for (size_t k = 0; k < slen && pos + k < 63; ++k)
                        unprotLetterMask |= (1ULL << (pos + k));
                }
                pos += slen;
            }
        }
    }

    struct RawRepair {
        Key spelling;
        EditKind kind;
        float qBonus;
    };
    std::vector<RawRepair> rawCands;
    rawCands.reserve(phoneticOnly ? 16 : 160);
    auto record = [&](const char *buf, size_t len, EditKind kind, float qBonus = 0.0f) {
        if (len < 2 || len > MaxInput) return;
        if (!index.canParse(buf, len)) return;
        if (len == n && !std::memcmp(buf, key.c_str(), n)) return;
        rawCands.push_back({Key(buf, len), kind, qBonus});
    };

    char buf[MaxInput + 2];
    const char *raw = key.c_str();

    // Labial + ong phonetic spelling (bong/pong/mong/fong/wong -> beng/peng/meng/feng/weng;
    // PINYIN_DICT maps fong/pong/bong to archaic single chars 唪/喸/埲, so check even when parseable).
    if (n >= 4 && n <= MaxInput) {
        bool hadLabialOng = false;
        std::memcpy(buf, raw, n);
        for (size_t i = 0; i + 3 < n; ++i) {
            if (parseable && !((leftMask >> i) & 1)) continue;
            const char c0 = buf[i];
            if ((c0 == 'b' || c0 == 'p' || c0 == 'm' || c0 == 'f' || c0 == 'w') &&
                buf[i + 1] == 'o' && buf[i + 2] == 'n' && buf[i + 3] == 'g') {
                buf[i + 1] = 'e';
                hadLabialOng = true;
            }
        }
        if (hadLabialOng) record(buf, n, EditKind::phonetic, 0.20f);
    }

    if ((!parseable || firstCorrected || (!attestedTwoWhole && origChars >= 3 && origCost >= int(origChars) * 295)) &&
        n >= 2 && n <= MaxInput) {
        // 1. Palatal ü typed as 'v' after j/q/x/y (e.g. jvede -> juede, xveyvan -> xueyuan, qvanbu -> quanbu).
        if (!parseable) {
            bool hadPalatalV = false;
            std::memcpy(buf, raw, n);
            for (size_t i = 1; i < n; ++i) {
                if (buf[i] == 'v' && (buf[i - 1] == 'j' || buf[i - 1] == 'q' || buf[i - 1] == 'x' || buf[i - 1] == 'y')) {
                    buf[i] = 'u';
                    hadPalatalV = true;
                }
            }
            if (hadPalatalV) record(buf, n, EditKind::phonetic, 0.22f);
        }

        // 2. Uncontracted Hanyu Pinyin rimes after consonant initials (iou -> iu, uei -> ui, uen -> un).
        size_t m = 0;
        bool hadUncontracted = false;
        for (size_t i = 0; i < n; ) {
            const bool afterCons = (i > 0 && raw[i - 1] != 'a' && raw[i - 1] != 'e' && raw[i - 1] != 'i' &&
                                    raw[i - 1] != 'o' && raw[i - 1] != 'u' && raw[i - 1] != 'v');
            if (afterCons && i + 2 < n && raw[i] == 'i' && raw[i + 1] == 'o' && raw[i + 2] == 'u') {
                buf[m++] = 'i'; buf[m++] = 'u'; i += 3; hadUncontracted = true;
            } else if (afterCons && i + 2 < n && raw[i] == 'u' && raw[i + 1] == 'e' && raw[i + 2] == 'i') {
                buf[m++] = 'u'; buf[m++] = 'i'; i += 3; hadUncontracted = true;
            } else if (afterCons && i + 2 < n && raw[i] == 'u' && raw[i + 1] == 'e' && raw[i + 2] == 'n' &&
                       !(i + 3 < n && raw[i + 3] == 'g')) {
                buf[m++] = 'u'; buf[m++] = 'n'; i += 3; hadUncontracted = true;
            } else {
                buf[m++] = raw[i++];
            }
        }
        if (hadUncontracted) record(buf, m, EditKind::phonetic, 0.18f);
    }

    for (size_t i = lo; i < hi; i++) {
        const bool phon = isPhoneticInsertOrDelete(raw, n, i, raw[i], false);
        if (phoneticOnly && !phon) continue;
        bool rep = (i > 0 && raw[i] == raw[i - 1]) || (i + 1 < n && raw[i] == raw[i + 1]);
        // Protect intentional trailing modal particle 'o'/'a' after '...o'/'...a' (e.g. buyaoxianmuwo+o -> 不要羡慕我哦)
        if (parseable && !allowRepeatBypass && rep && i + 1 >= n - 1 && (raw[n - 1] == 'o' || raw[n - 1] == 'a'))
            rep = false;
        const bool insL = (i > 0 && isAdjacentKey(raw[i], raw[i - 1]));
        const bool insR = (i + 1 < n && isAdjacentKey(raw[i], raw[i + 1]));
        const bool ins = insL || insR;
        if (!phon && !rep && !ins && parseable) continue;
        // On unparseable full-head mixed pinyin (e.g. zheniyekande+j -> 这你也看得见),
        // never delete a non-adjacent trailing consonant initial (which truncates the final character!).
        const bool trailingMixedInitial = !parseable && (i + 1 == n) && !phon && !rep && !ins &&
                                          ((leftMask >> (n - 1)) & 1) && index.validInitial[raw[i] - 'a'];
        if (trailingMixedInitial) continue;
        EditKind kind = phon ? EditKind::phonetic : (rep ? EditKind::repeat : EditKind::insert);
        float qb = 0.0f;
        if (kind == EditKind::insert && ins) {
            qb = -0.14f;
            if (insL) qb = std::max(qb, qwertyAdjBonus(raw[i], raw[i - 1]) * 0.75f);
            if (insR) qb = std::max(qb, qwertyAdjBonus(raw[i], raw[i + 1]) * 0.75f);
        }
        std::memcpy(buf, raw, i);
        std::memcpy(buf + i, raw + i + 1, n - i - 1);
        record(buf, n - 1, kind, qb);
    }

    if (!phoneticOnly || unprotLetterMask) {
        for (size_t i = lo; i + 1 < hi && i + 1 < n; i++) {
            if (phoneticOnly && !(((unprotLetterMask >> i) & 3ULL))) continue;
            if (raw[i] == raw[i + 1]) continue;
            std::memcpy(buf, raw, n);
            std::swap(buf[i], buf[i + 1]);
            record(buf, n, EditKind::swap, qwertySwapBonus(raw[i], raw[i + 1]));
        }

        for (size_t i = lo; i < hi; i++) {
            if (phoneticOnly && !((unprotLetterMask >> i) & 1ULL)) continue;
            std::memcpy(buf, raw, n);
            for (const char *p = adjacentKeys(raw[i]); *p; ++p) {
                buf[i] = *p;
                record(buf, n, EditKind::adjacent, qwertyAdjBonus(raw[i], *p));
            }
        }
    }

    const size_t insHi = std::min(n, hi);
    for (size_t i = lo; i <= insHi; i++) {
        std::memcpy(buf, raw, i);
        std::memcpy(buf + i + 1, raw + i, n - i);
        if (phoneticOnly) {
            for (char c : {'h', 'g'}) {
                if (isPhoneticInsertOrDelete(raw, n, i, c, true)) {
                    buf[i] = c;
                    record(buf, n + 1, EditKind::phonetic, 0.0f);
                }
            }
            const bool nearUnprot = (i < 63 && ((unprotLetterMask >> i) & 1ULL)) ||
                                    (i > 0 && i - 1 < 63 && ((unprotLetterMask >> (i - 1)) & 1ULL));
            if (nearUnprot) {
                for (char c : {'n', 'g', 'i', 'u', 'a', 'e', 'o', 'h'}) {
                    if (!isPhoneticInsertOrDelete(raw, n, i, c, true)) {
                        buf[i] = c;
                        record(buf, n + 1, EditKind::omit, qwertyOmitBonus(c));
                    }
                }
            }
            continue;
        }
        for (char c = 'a'; c <= 'z'; c++) {
            const bool phon = isPhoneticInsertOrDelete(raw, n, i, c, true);
            if (parseable && !phon && n > 26) continue;
            buf[i] = c;
            record(buf, n + 1, phon ? EditKind::phonetic : EditKind::omit, phon ? 0.0f : qwertyOmitBonus(c));
        }
    }

    if (!rawCands.empty()) {
        std::sort(rawCands.begin(), rawCands.end(), [](const RawRepair &a, const RawRepair &b) {
            if (a.spelling != b.spelling) return a.spelling < b.spelling;
            if (int(a.kind) != int(b.kind)) return int(a.kind) < int(b.kind);
            return a.qBonus > b.qBonus;
        });
        rawCands.erase(std::unique(rawCands.begin(), rawCands.end(), [](const RawRepair &a, const RawRepair &b) {
            return a.spelling == b.spelling;
        }), rawCands.end());
    }

    std::vector<RepairProposal> phonetics, fallbackPhonetics, twoStepPhonSeeds, keyboards;
    for (const auto &[cand, kind, qBonus] : rawCands) {
        const int cost = [literal fullPathCost:cand.c_str() length:int(cand.size())];
        if (cost == INT_MAX) continue;
        if (kind == EditKind::phonetic) {
            twoStepPhonSeeds.push_back({cand, kind, cost, 0.0f});
            const int maxPhonDelta = allowRepeatBypass ? 95
                                   : ((origChars > 10 && !hasLongCorrected) ? -45
                                                                            : ((!attestedTwoWhole && origChars >= 3) ? 100 : 40));
            if (parseable && origCost != INT_MAX && cost > origCost + maxPhonDelta) {
                if (!attestedTwoWhole && origChars >= 3 && (origChars <= 10 || hasLongCorrected) &&
                    origCost >= int(origChars) * (origChars >= 5 ? 280 : 270) &&
                    cost <= origCost + (allowRepeatBypass ? 145 : 138)) {
                    fallbackPhonetics.push_back({cand, kind, cost, -0.25f});
                }
                continue;
            }
            phonetics.push_back({cand, kind, cost, qBonus});
        } else {
            if (parseable && origCost != INT_MAX) {
                const int maxCost = (kind == EditKind::repeat) ? origCost + (allowRepeatBypass ? 500 : 350) :
                                    (kind == EditKind::swap)   ? origCost - 90 :
                                    (kind == EditKind::omit)   ? origCost - 155 : origCost - 240;
                if (cost > maxCost) {
                    const bool sameSylOmit = (kind == EditKind::omit && !attestedTwoWhole &&
                                              origChars >= 3 && origChars <= 12 &&
                                              ((hasOrphanVowel && cost <= origCost + 25) ||
                                               (qBonus > 0.0f && cost <= origCost - 85)) &&
                                              [literal syllables:@(cand.c_str())].count == origChars);
                    if (!sameSylOmit) continue;
                }
            }
            keyboards.push_back({cand, kind, cost, qBonus});
        }
    }

    auto rankByLex = [parseable](const RepairProposal &a, const RepairProposal &b) {
        const int extraA = (!parseable && a.kind == EditKind::phonetic && a.qwertyBonus < -0.20f) ? 55 : 0;
        const int extraB = (!parseable && b.kind == EditKind::phonetic && b.qwertyBonus < -0.20f) ? 55 : 0;
        const int sa = a.lexCost + lexBias(a.kind) + extraA - int(std::round(35.0f * a.qwertyBonus));
        const int sb = b.lexCost + lexBias(b.kind) + extraB - int(std::round(35.0f * b.qwertyBonus));
        return sa != sb ? sa < sb : a.spelling < b.spelling;
    };
    if (phonetics.empty() && !fallbackPhonetics.empty()) {
        std::sort(fallbackPhonetics.begin(), fallbackPhonetics.end(), rankByLex);
        phonetics.push_back(fallbackPhonetics.front());
    }
    // Multi-site classic phonetic confusable recall (2 retroflex z/c/s<->zh/ch/sh or nasal -n<->-ng confusions in one phrase/sentence).
    if (!twoStepPhonSeeds.empty() && n >= 4 && n <= 36 &&
        (!parseable || (!attestedTwoWhole && origChars >= 2 && origCost >= int(origChars) * 288))) {
        std::sort(twoStepPhonSeeds.begin(), twoStepPhonSeeds.end(), rankByLex);
        const size_t seedLim = std::min<size_t>(twoStepPhonSeeds.size(), 4);
        RepairProposal bestTwoPhon{{}, EditKind::phonetic, INT_MAX, -0.22f};
        char b2[MaxInput + 2];
        auto tryTwoPhon = [&](const char *s2, size_t len2) {
            if (len2 < 3 || len2 > MaxInput || (len2 == n && !std::memcmp(s2, raw, n))) return;
            if (!index.canParse(s2, len2)) return;
            const int c2 = [literal fullPathCost:s2 length:int(len2)];
            if (c2 == INT_MAX) return;
            if (parseable && origCost != INT_MAX && c2 > origCost - (origChars <= 2 ? 235 : 170)) return;
            if (!parseable && c2 > int(n) * 145) return;
            if (c2 < bestTwoPhon.lexCost) {
                Key k2(s2, len2);
                for (const auto &ep : phonetics) if (ep.spelling == k2) return;
                bestTwoPhon = {std::move(k2), EditKind::phonetic, c2, -0.22f};
            }
        };
        for (size_t si = 0; si < seedLim; ++si) {
            const Key &sp1 = twoStepPhonSeeds[si].spelling;
            const char *s1 = sp1.c_str();
            const size_t n1 = sp1.size();
            for (size_t j = 0; j < n1; ++j) {
                if (!isPhoneticInsertOrDelete(s1, n1, j, s1[j], false)) continue;
                std::memcpy(b2, s1, j);
                std::memcpy(b2 + j, s1 + j + 1, n1 - j - 1);
                tryTwoPhon(b2, n1 - 1);
            }
            if (n1 + 1 <= MaxInput) {
                for (size_t j = 0; j <= n1; ++j) {
                    for (char c : {'h', 'g'}) {
                        if (!isPhoneticInsertOrDelete(s1, n1, j, c, true)) continue;
                        std::memcpy(b2, s1, j);
                        b2[j] = c;
                        std::memcpy(b2 + j + 1, s1 + j, n1 - j);
                        tryTwoPhon(b2, n1 + 1);
                    }
                }
            }
        }
        if (bestTwoPhon.lexCost != INT_MAX &&
            (phonetics.empty() || bestTwoPhon.lexCost + 45 < phonetics.front().lexCost)) {
            phonetics.push_back(std::move(bestTwoPhon));
        }
    }
    // Tier-2 dialectal initial confusables (n<->l, r<->l, f<->h, hu<->f), active even when an unrelated +-h/+-g candidate exists.
    if (phonetics.size() < 2 &&
        (!parseable || (!attestedTwoWhole && origChars >= 2 &&
                        origCost >= int(origChars) * (phonetics.empty() ? 305 : 315)))) {
        auto isPhonVowel = [](char c) {
            return c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u' || c == 'v';
        };
        RepairProposal bestInit{{}, EditKind::phonetic, INT_MAX, -0.36f};
        auto offerInit = [&](const char *candBuf, size_t candLen) {
            if (candLen < 2 || candLen > MaxInput || (candLen == n && !std::memcmp(candBuf, raw, n))) return;
            if (!index.canParse(candBuf, candLen)) return;
            const int c = [literal fullPathCost:candBuf length:int(candLen)];
            if (c == INT_MAX) return;
            if (parseable && origCost != INT_MAX && c > origCost - (origChars <= 2 ? 320 : 250)) return;
            if (!parseable && c > int(n) * 150) return;
            if (c < bestInit.lexCost) bestInit = {Key(candBuf, candLen), EditKind::phonetic, c, -0.36f};
        };
        for (size_t i = lo; i < hi && i + 1 < n; ++i) {
            if (parseable && !((leftMask >> i) & 1)) continue;
            if (!parseable && i > 0 && !((leftMask >> i) & 1) &&
                (raw[i - 1] == 'z' || raw[i - 1] == 'c' || raw[i - 1] == 's')) continue;
            const char ch = raw[i], nx = raw[i + 1];
            if (!isPhonVowel(nx)) continue;
            if (ch == 'n') {
                std::memcpy(buf, raw, n); buf[i] = 'l'; offerInit(buf, n);
            } else if (ch == 'l') {
                std::memcpy(buf, raw, n); buf[i] = 'n'; offerInit(buf, n);
                if (nx != 'v') { buf[i] = 'r'; offerInit(buf, n); }
            } else if (ch == 'r' && nx != 'v') {
                std::memcpy(buf, raw, n); buf[i] = 'l'; offerInit(buf, n);
            } else if (ch == 'f' && (nx == 'a' || nx == 'e' || nx == 'o' || nx == 'u') &&
                       !(i > 0 && (raw[i - 1] == 'z' || raw[i - 1] == 'c' || raw[i - 1] == 's'))) {
                std::memcpy(buf, raw, n); buf[i] = 'h'; offerInit(buf, n);
                if (nx == 'a' && n + 1 <= MaxInput) {
                    std::memcpy(buf, raw, i); buf[i] = 'h'; buf[i + 1] = 'u';
                    std::memcpy(buf + i + 2, raw + i + 1, n - i - 1); offerInit(buf, n + 1);
                } else if (nx == 'e' && i + 2 < n) {
                    if (raw[i + 2] == 'i' || (raw[i + 2] == 'n' && !(i + 3 < n && raw[i + 3] == 'g'))) {
                        std::memcpy(buf, raw, n); buf[i] = 'h'; buf[i + 1] = 'u'; offerInit(buf, n);
                    } else if (raw[i + 2] == 'n' && i + 3 < n && raw[i + 3] == 'g') {
                        std::memcpy(buf, raw, n); buf[i] = 'h'; buf[i + 1] = 'o'; offerInit(buf, n);
                    }
                }
            } else if (ch == 'h' && (nx == 'a' || nx == 'e' || nx == 'o' || nx == 'u') &&
                       !(i > 0 && (raw[i - 1] == 'z' || raw[i - 1] == 'c' || raw[i - 1] == 's'))) {
                std::memcpy(buf, raw, n); buf[i] = 'f'; offerInit(buf, n);
                if (nx == 'u' && i + 2 < n) {
                    if (raw[i + 2] == 'a') {
                        std::memcpy(buf, raw, i); buf[i] = 'f';
                        std::memcpy(buf + i + 1, raw + i + 2, n - i - 2); offerInit(buf, n - 1);
                    } else if (raw[i + 2] == 'i' || (raw[i + 2] == 'n' && !(i + 3 < n && raw[i + 3] == 'g'))) {
                        std::memcpy(buf, raw, n); buf[i] = 'f'; buf[i + 1] = 'e'; offerInit(buf, n);
                    }
                } else if (nx == 'o' && i + 3 < n && raw[i + 2] == 'n' && raw[i + 3] == 'g') {
                    std::memcpy(buf, raw, n); buf[i] = 'f'; buf[i + 1] = 'e'; offerInit(buf, n);
                }
            }
        }
        if (bestInit.lexCost != INT_MAX) phonetics.push_back(bestInit);
    }
    // Keyboard umlaut omission: bare syllable `lu -> lv` or `nu -> nv` (e.g. falu -> 法律, gailu -> 概率, xiaolu -> 效率).
    if (phonetics.size() < 3 &&
        (!parseable || hasContext || (!attestedTwoWhole && origChars >= 2 && origCost >= int(origChars) * 285))) {
        RepairProposal bestUmlaut{{}, EditKind::phonetic, INT_MAX, -0.10f};
        for (size_t i = 0; i + 1 < n; ++i) {
            if ((raw[i] != 'l' && raw[i] != 'n') || raw[i + 1] != 'u') continue;
            if (i + 2 < n && (raw[i + 2] == 'a' || raw[i + 2] == 'o' || raw[i + 2] == 'e')) continue;
            if (parseable && (!((leftMask >> i) & 1) || !((rightMask >> (i + 2)) & 1))) continue;
            std::memcpy(buf, raw, n);
            buf[i + 1] = 'v';
            if (!index.canParse(buf, n)) continue;
            const int c = [literal fullPathCost:buf length:int(n)];
            if (c == INT_MAX) continue;
            if (parseable && origCost != INT_MAX) {
                const int maxAllowed = hasContext ? (origCost + (origChars <= 2 ? 140 : -110))
                                                  : (origCost - (origChars <= 2 ? 260 : 185));
                if (c > maxAllowed) continue;
            } else if (!parseable && c > int(n) * 150) {
                continue;
            }
            if (c < bestUmlaut.lexCost) bestUmlaut = {Key(buf, n), EditKind::phonetic, c, -0.10f};
        }
        if (bestUmlaut.lexCost != INT_MAX) phonetics.push_back(std::move(bestUmlaut));
    }

    // 1-Keyboard + 1-Phonetic dual slip chaining (e.g. zudao -> zidao -> zhidao, womrnchifang -> womenchifan):
    // Only when !firstCorrected and all 1-edit keyboard repairs are severely fragmented, test 1 classic phonetic edit.
    if (!parseable && !firstCorrected && !keyboards.empty() && n >= 4 && n <= 40) {
        std::sort(keyboards.begin(), keyboards.end(), rankByLex);
        if (keyboards.front().lexCost >= int(keyboards.front().spelling.size()) * 165) {
            const size_t kSeedLim = std::min<size_t>(keyboards.size(), 2);
            RepairProposal bestKbPhon{{}, EditKind::adjacent, INT_MAX, -0.22f, true};
            char kpBuf[MaxInput + 2];
            for (size_t ki = 0; ki < kSeedLim; ++ki) {
                const Key &ks = keyboards[ki].spelling;
                const char *ksRaw = ks.c_str();
                const size_t kn = ks.size();
                const int baseKCost = keyboards[ki].lexCost;
                const EditKind kKind = keyboards[ki].kind;
                const float kQb = keyboards[ki].qwertyBonus - 0.22f;
                auto tryKbPhon = [&](const char *s2, size_t len2) {
                    if (len2 < 3 || len2 > MaxInput || (len2 == n && !std::memcmp(s2, raw, n))) return;
                    if (!index.canParse(s2, len2)) return;
                    const int c2 = [literal fullPathCost:s2 length:int(len2)];
                    if (c2 == INT_MAX || c2 + 280 > baseKCost || c2 > int(len2) * 126) return;
                    const int penCost = c2 + 240;
                    if (penCost < bestKbPhon.lexCost) bestKbPhon = {Key(s2, len2), kKind, penCost, kQb, true};
                };
                for (size_t j = 0; j < kn; ++j) {
                    if (isPhoneticInsertOrDelete(ksRaw, kn, j, ksRaw[j], false)) {
                        std::memcpy(kpBuf, ksRaw, j);
                        std::memcpy(kpBuf + j, ksRaw + j + 1, kn - j - 1);
                        tryKbPhon(kpBuf, kn - 1);
                    }
                    if ((ksRaw[j] == 'n' || ksRaw[j] == 'l') && j + 1 < kn &&
                        (ksRaw[j + 1] == 'a' || ksRaw[j + 1] == 'e' || ksRaw[j + 1] == 'i' ||
                         ksRaw[j + 1] == 'o' || ksRaw[j + 1] == 'u' || ksRaw[j + 1] == 'v')) {
                        std::memcpy(kpBuf, ksRaw, kn);
                        kpBuf[j] = (ksRaw[j] == 'n') ? 'l' : 'n';
                        tryKbPhon(kpBuf, kn);
                    }
                }
                if (kn + 1 <= MaxInput) {
                    for (size_t j = 0; j <= kn; ++j) {
                        for (char c : {'h', 'g'}) {
                            if (isPhoneticInsertOrDelete(ksRaw, kn, j, c, true)) {
                                std::memcpy(kpBuf, ksRaw, j);
                                kpBuf[j] = c;
                                std::memcpy(kpBuf + j + 1, ksRaw + j, kn - j);
                                tryKbPhon(kpBuf, kn + 1);
                            }
                        }
                    }
                }
            }
            if (bestKbPhon.lexCost != INT_MAX) keyboards.push_back(std::move(bestKbPhon));
        }
    }

    // Bidirectional-Anchor 2-Edit Solver: when !parseable, !firstCorrected, and NO 1-edit repair can parse the input
    // (two separated keyboard/phonetic slips in one phrase/sentence, including wideDualGap), heal the
    // left break around `unparseMaxL` first, then heal the remaining right break around `s1_minR .. s1_maxL`!
    if (!parseable && !firstCorrected && phonetics.empty() && keyboards.empty() && (wideDualGap || (n >= 5 && n <= 48))) {
        struct MidSeed {
            Key s1;
            EditKind kind1;
            float qb1;
            size_t maxL1;
            size_t minR1;
            int gain;
        };
        std::vector<MidSeed> mids;
        mids.reserve(32);
        const size_t w1Lo = (unparseMaxL > 4) ? (unparseMaxL - 4) : 0;
        const size_t w1Hi = std::min(n, unparseMaxL + 2);
        auto offerMid = [&](const char *b1, size_t len1, EditKind k1, float qb1) {
            if (len1 < 4 || len1 > MaxInput) return;
            uint64_t l1 = 0, r1 = 0;
            index.reachMasks(b1, len1, l1, r1);
            if ((l1 >> len1) & 1ULL) return;
            const size_t mL1 = 63 - size_t(__builtin_clzll(l1));
            const size_t mR1 = size_t(__builtin_ctzll(r1));
            if (mL1 < unparseMaxL + 2 || mR1 > mL1 + 12) return;
            const int gain = int(mL1) - int(mR1);
            Key ks1(b1, len1);
            for (const auto &ex : mids) if (ex.s1 == ks1) return;
            mids.push_back({std::move(ks1), k1, qb1, mL1, mR1, gain});
        };

        char b1[MaxInput + 2];
        for (size_t i = w1Lo; i < w1Hi; ++i) {
            const bool phon = isPhoneticInsertOrDelete(raw, n, i, raw[i], false);
            const bool rep = (i > 0 && raw[i] == raw[i - 1]) || (i + 1 < n && raw[i] == raw[i + 1]);
            const bool ins = (i > 0 && isAdjacentKey(raw[i], raw[i - 1])) || (i + 1 < n && isAdjacentKey(raw[i], raw[i + 1]));
            std::memcpy(b1, raw, i);
            std::memcpy(b1 + i, raw + i + 1, n - i - 1);
            offerMid(b1, n - 1, phon ? EditKind::phonetic : (rep ? EditKind::repeat : EditKind::insert), ins ? -0.05f : -0.18f);

            if (i + 1 < n && raw[i] != raw[i + 1]) {
                std::memcpy(b1, raw, n);
                std::swap(b1[i], b1[i + 1]);
                offerMid(b1, n, EditKind::swap, qwertySwapBonus(raw[i], raw[i + 1]));
            }
            std::memcpy(b1, raw, n);
            for (const char *p = adjacentKeys(raw[i]); *p; ++p) {
                b1[i] = *p;
                offerMid(b1, n, EditKind::adjacent, qwertyAdjBonus(raw[i], *p));
            }
        }
        if (n + 1 <= MaxInput) {
            for (size_t i = w1Lo; i <= w1Hi; ++i) {
                std::memcpy(b1, raw, i);
                std::memcpy(b1 + i + 1, raw + i, n - i);
                for (char c = 'a'; c <= 'z'; ++c) {
                    const bool phon = isPhoneticInsertOrDelete(raw, n, i, c, true);
                    b1[i] = c;
                    offerMid(b1, n + 1, phon ? EditKind::phonetic : EditKind::omit, phon ? 0.0f : qwertyOmitBonus(c));
                }
            }
        }

        if (!mids.empty()) {
            std::sort(mids.begin(), mids.end(), [](const MidSeed &a, const MidSeed &b) {
                if (a.gain != b.gain) return a.gain > b.gain;
                return a.qb1 > b.qb1;
            });
            if (mids.size() > 7) mids.resize(7);

            std::vector<RawRepair> dualRaw;
            dualRaw.reserve(48);
            char b2[MaxInput + 2];
            for (const auto &ms : mids) {
                const char *s1 = ms.s1.c_str();
                const size_t n1 = ms.s1.size();
                const size_t w2Lo = std::max(unparseMaxL, (ms.minR1 > 5) ? (ms.minR1 - 5) : 0);
                const size_t w2Hi = std::min(n1, ms.maxL1 + 3);
                if (w2Lo >= w2Hi) continue;
                auto rec2 = [&](const char *s2, size_t len2, EditKind k2, float qb2) {
                    if (len2 < 4 || len2 > MaxInput || (len2 == n && !std::memcmp(s2, raw, n))) return;
                    if (!index.canParse(s2, len2)) return;
                    const EditKind combKind = (ms.kind1 == EditKind::phonetic && k2 == EditKind::phonetic)
                                                  ? EditKind::phonetic
                                                  : ((k2 == EditKind::omit || ms.kind1 == EditKind::omit) ? EditKind::omit : EditKind::adjacent);
                    dualRaw.push_back({Key(s2, len2), combKind, 0.5f * (ms.qb1 + qb2) - 0.16f});
                };
                for (size_t j = w2Lo; j < w2Hi; ++j) {
                    const bool phon = isPhoneticInsertOrDelete(s1, n1, j, s1[j], false);
                    const bool rep = (j > 0 && s1[j] == s1[j - 1]) || (j + 1 < n1 && s1[j] == s1[j + 1]);
                    std::memcpy(b2, s1, j);
                    std::memcpy(b2 + j, s1 + j + 1, n1 - j - 1);
                    rec2(b2, n1 - 1, phon ? EditKind::phonetic : (rep ? EditKind::repeat : EditKind::insert), -0.10f);

                    if (j + 1 < n1 && s1[j] != s1[j + 1]) {
                        std::memcpy(b2, s1, n1);
                        std::swap(b2[j], b2[j + 1]);
                        rec2(b2, n1, EditKind::swap, qwertySwapBonus(s1[j], s1[j + 1]));
                    }
                    std::memcpy(b2, s1, n1);
                    for (const char *p = adjacentKeys(s1[j]); *p; ++p) {
                        b2[j] = *p;
                        rec2(b2, n1, EditKind::adjacent, qwertyAdjBonus(s1[j], *p));
                    }
                }
                if (n1 + 1 <= MaxInput) {
                    for (size_t j = w2Lo; j <= w2Hi; ++j) {
                        std::memcpy(b2, s1, j);
                        std::memcpy(b2 + j + 1, s1 + j, n1 - j);
                        for (char c = 'a'; c <= 'z'; ++c) {
                            const bool phon = isPhoneticInsertOrDelete(s1, n1, j, c, true);
                            b2[j] = c;
                            rec2(b2, n1 + 1, phon ? EditKind::phonetic : EditKind::omit, phon ? 0.0f : qwertyOmitBonus(c));
                        }
                    }
                }
            }
            if (!dualRaw.empty()) {
                std::sort(dualRaw.begin(), dualRaw.end(), [](const RawRepair &a, const RawRepair &b) {
                    return a.spelling != b.spelling ? a.spelling < b.spelling : a.qBonus > b.qBonus;
                });
                dualRaw.erase(std::unique(dualRaw.begin(), dualRaw.end(), [](const RawRepair &a, const RawRepair &b) {
                    return a.spelling == b.spelling;
                }), dualRaw.end());
                for (const auto &[cand, kind, qb] : dualRaw) {
                    const int cost = [literal fullPathCost:cand.c_str() length:int(cand.size())];
                    if (cost == INT_MAX || cost > int(cand.size()) * 112) continue;
                    if (kind == EditKind::phonetic) phonetics.push_back({cand, kind, cost, qb, true});
                    else keyboards.push_back({cand, kind, cost, qb, true});
                }
            }
        }
    }

    if (phonetics.empty() && keyboards.empty()) return {};
    std::sort(phonetics.begin(), phonetics.end(), rankByLex);
    std::sort(keyboards.begin(), keyboards.end(), rankByLex);

    std::vector<RepairProposal> result;
    if (!parseable) {
        std::vector<RepairProposal> nonOmits, omits;
        for (const auto &p : phonetics) nonOmits.push_back(p);
        for (const auto &k : keyboards) {
            if (k.kind == EditKind::omit) omits.push_back(k);
            else nonOmits.push_back(k);
        }
        std::sort(nonOmits.begin(), nonOmits.end(), rankByLex);
        std::sort(omits.begin(), omits.end(), rankByLex);
        const size_t nMain = std::min<size_t>(nonOmits.size(), 4);
        const size_t nOmit = std::min<size_t>(omits.size(), 2);
        result.insert(result.end(), nonOmits.begin(), nonOmits.begin() + nMain);
        result.insert(result.end(), omits.begin(), omits.begin() + nOmit);
        std::sort(result.begin(), result.end(), rankByLex);
        if (result.size() > 6) result.resize(6);
    } else {
        const size_t np = std::min<size_t>(phonetics.size(), 3);
        const size_t nk = std::min<size_t>(keyboards.size(), 3);
        result.reserve(np + nk);
        result.insert(result.end(), phonetics.begin(), phonetics.begin() + np);
        result.insert(result.end(), keyboards.begin(), keyboards.begin() + nk);
    }
    return result;
}

inline NSArray<Candidate *> *promote(NSArray<Candidate *> *list, NSUInteger consumed,
                                    NSString *winner, Source source, NSUInteger slot = 0) {
    if (!winner || ([winner isEqual:list.firstObject.text] && list.firstObject.consumed == consumed)) return list;
    for (Candidate *item in list) {
        if (![item.text isEqual:winner]) continue;
        if (item.consumed != consumed) return list;
        return placeCandidate(list, winner, consumed, slot);
    }
    Candidate *item = [Candidate new];
    item.text = winner;
    item.consumed = consumed;
    item.corrected = source == Source::edit;
    item.composedInitials = source == Source::beam;
    NSMutableArray *ranked = [list mutableCopy];
    [ranked insertObject:item atIndex:slot];
    return ranked;
}

// ==================== v2 Joint Pinyin+Hanzi End-to-End Unified Ranker ====================

inline double jointEditPrior(EditKind k, bool parseable) {
    if (parseable) {
        switch (k) {
            case EditKind::repeat:   return  0.00;
            case EditKind::phonetic: return -0.40;
            case EditKind::swap:     return -0.80;
            case EditKind::insert:   return -1.40;
            case EditKind::adjacent: return -1.80;
            case EditKind::omit:     return -2.40;
        }
    }
    switch (k) {
        case EditKind::repeat:   return  2.00;
        case EditKind::phonetic: return  1.85;
        case EditKind::swap:     return  1.75;
        case EditKind::insert:   return  1.35;
        case EditKind::adjacent: return  1.35;
        case EditKind::omit:     return  0.55;
    }
}

template<class Append>
inline void bigramAbbrevProposals(const qp_readings::Transitions &table, const Parts &parts,
                                  const Readings &index, unichar begin, Append add) {
    const int n = int(parts.size());
    if (n < 2 || n > int(maxParts)) return;
    constexpr int kBeam0 = 84, kBeam = 28, kBreadth = 104, kOut = 4;
    struct BPath { int cost; unichar text[maxParts]; };
    BPath paths[2][kBeam0]{};
    int live = 1;
    for (int i = 0; i < n; ++i) {
        auto it = index.tokens.find(parts[i]);
        if (it == index.tokens.end() || it->second.empty()) return;
        const auto &allowed = it->second;
        const int choices = std::min<int>(int(allowed.size()), (parts[i][0] == '*') ? kBreadth : 28);
        unichar candChars[kBreadth];
        for (int j = 0; j < choices; ++j) candChars[j] = index.chars[allowed[j]];

        auto *src = paths[i % 2], *dst = paths[(i + 1) % 2];
        // At step 0 (before any char-to-char bigram is seen), retain all `choices` starters so step 1 ranks by true bigram!
        const int capBeam = (i == 0) ? kBeam0 : kBeam;
        int kept = 0;
        unichar previous[kBeam0];
        int costs[kBeam0][kBreadth], rows = 0;
        for (int a = 0; a < live; ++a) {
            const auto &path = src[a];
            unichar prev = i ? path.text[i - 1] : begin;
            int row = 0;
            while (row < rows && previous[row] != prev) ++row;
            if (row == rows) {
                previous[rows++] = prev;
                for (int j = 0; j < choices; ++j) costs[row][j] = table.cost(prev, candChars[j]);
            }
            int first = 0;
            if (i + 1 == n)
                first = int(std::min_element(costs[row], costs[row] + choices) - costs[row]);
            for (int j = first; j < choices; ++j) {
                int cost = path.cost + costs[row][j];
                if (kept < capBeam || cost < dst[capBeam - 1].cost) {
                    int k = kept < capBeam ? kept++ : capBeam - 1;
                    while (k && dst[k - 1].cost > cost) { dst[k] = dst[k - 1]; --k; }
                    dst[k] = path;
                    dst[k].text[i] = candChars[j];
                    dst[k].cost = cost;
                }
                if (i + 1 == n) break;
            }
        }
        live = kept;
        if (!live) return;
    }
    for (int i = 0; i < std::min(live, kOut); ++i) {
        NSString *w = [NSString stringWithCharacters:paths[n % 2][i].text length:n];
        if (acceptable(w)) add(w, i);
    }
}

inline bool hasAccidentalInteriorAscii(NSString *s, NSString *input = nil) {
    if (!s.length || s.length > 12) return false;
    NSUInteger asciiRun = 0, maxAsciiRun = 0;
    bool seenAscii = false, hanAfterAscii = false, hasUpper = false, hasLower = false;
    for (NSUInteger i = 0; i < s.length; ++i) {
        unichar c = [s characterAtIndex:i];
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')) {
            if (c >= 'A' && c <= 'Z') hasUpper = true;
            else hasLower = true;
            ++asciiRun;
            maxAsciiRun = std::max(maxAsciiRun, asciiRun);
            seenAscii = true;
        } else if (c >= 0x4e00 && c <= 0x9fff) {
            if (seenAscii) hanAfterAscii = true;
            asciiRun = 0;
        } else {
            return false;
        }
    }
    if (!seenAscii || !hanAfterAscii) return false;
    if (maxAsciiRun <= 2) return true;
    if (!hasUpper && maxAsciiRun <= 6) return true;
    if (hasUpper && !hasLower && maxAsciiRun == 3 && input.length >= 14) {
        if (input.length >= 16) return true;
        for (NSUInteger i = 1; i < input.length; ++i) {
            if ([input characterAtIndex:i] == [input characterAtIndex:i - 1]) return true;
        }
    }
    return false;
}

inline bool hasLongCorrectedCandidate(NSArray<Candidate *> *items, NSUInteger keyLen) {
    for (Candidate *c in items) {
        if (c.corrected && !c.personalName && c.consumed == keyLen &&
            c.text.length > 10 && c.text.length <= 16 && han(c.text))
            return true;
    }
    return false;
}

inline NSArray<Candidate *> *rankJoint(const Channel &channel, Model &net, LocalRank *localModel,
                                       Engine *literal, NSString *context, NSString *input,
                                       NSArray<Candidate *> *items, NSArray<Candidate *> *base,
                                       bool allowEdits, std::unique_ptr<SearchState> *cache) {
    auto cancelled = [&]() { return net.prefix && net.prefix->abandoned.load(std::memory_order_relaxed); };
    Candidate *first = base.firstObject;
    const bool full = first.consumed == input.length;
    if (!literal || first.personalName || first.modelName || first.customWord || cancelled()) return base;
    const bool interiorAscii = full && !first.rawLetters && !han(first.text) && hasAccidentalInteriorAscii(first.text, input);
    const bool hasLongCorrected = allowEdits && (!full || (first.text.length > 10 && first.text.length <= 16)) &&
                                  hasLongCorrectedCandidate(items, input.length);
    const NSUInteger maxFirstLen = hasLongCorrected ? 16 : 10;
    if (full && !first.rawLetters && !interiorAscii && (!han(first.text) || first.text.length > maxFirstLen)) return base;

    const Key key = input.UTF8String;
    const size_t n = key.size();
    if (n < 3 || n > (hasLongCorrected ? 48u : 42u)) return base;

    const auto &index = channel.index;
    uint64_t leftMask = 0, rightMask = 0;
    index.reachMasks(key.c_str(), n, leftMask, rightMask);
    const bool parseable = ((leftMask >> n) & 1) != 0;

    bool hasRepeat = false, hasVowel = false, hasDigraph = false;
    for (size_t i = 0; i < n; ++i) {
        if (i > 0 && key[i] == key[i - 1]) hasRepeat = true;
        if (i + 1 < n && key[i + 1] == 'h' && (key[i] == 'z' || key[i] == 'c' || key[i] == 's')) hasDigraph = true;
        char c = key[i];
        if (c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u' || c == 'v') hasVowel = true;
    }
    const char lastCh = key.back();
    const bool hasTrailingPrefixVowel = (n >= 4 && n <= 9 && (lastCh == 'a' || lastCh == 'e' || lastCh == 'o'));

    // Protect ALL clean 2-character full-pinyin words (unless repeated letter like nihaao);
    // for unparseable 2-char outputs, unlock stitched fallbacks, repeated letters, and zh/ch/sh 1-edit mis-repairs (shji->设计).
    if (full && !first.rawLetters && first.text.length <= 2) {
        const bool unlockTwo = !parseable && ((first.sentencePrefixLength > 0 && !first.shortFullWord) || hasRepeat || (hasVowel && hasDigraph && first.corrected));
        if (!unlockTwo) return base;
    }

    auto paths = (!parseable && (!first.corrected || (hasVowel && hasDigraph)) && n <= 35)
                     ? segments(key, index, hasVowel, 3)
                     : std::vector<Path>{};

    // Protect <=4-char pure abbreviations (1 letter == 1 char, or vowelless), while allowing
    // 3-4 char mixed-pinyin candidates (hasVowel && first.text.length < n, e.g. xtenglil->心疼丽丽, zyixw->注意希望)
    // to compete under the Joint model (with extra threshold protection when short.qps matched whole-phrase)!
    bool wholeShortMixed = false;
    if (!parseable && full && !first.rawLetters && !first.corrected &&
        first.text.length <= 4 && index.matches(first.text, key, true)) {
        const bool digraphOverSplit = hasVowel && hasDigraph && !paths.empty() &&
                                      paths.front().second.size() < first.text.length;
        const bool interiorRepeatTypo = hasVowel && hasRepeat && first.text.length < n;
        const bool stitchedRepeatAbbrev = !hasVowel && hasRepeat && first.sentencePrefixLength > 0;
        const bool mixedThreeFour = hasVowel && first.text.length >= 3 && first.text.length < n;
        const bool ctxTwoMixed = hasVowel && context.length > 0 && first.text.length == 2 && first.text.length < n;
        const bool stitchedTwoMixed = hasVowel && first.text.length == 2 && first.text.length < n &&
                                      first.sentencePrefixLength > 0;
        if ((mixedThreeFour || (hasVowel && first.text.length == 2 && !context.length)) && first.sentencePrefixLength == 0)
            wholeShortMixed = true;
        if (!digraphOverSplit && !interiorRepeatTypo && !stitchedRepeatAbbrev &&
            !mixedThreeFour && !ctxTwoMixed && !stitchedTwoMixed)
            return base;
    }

    if (parseable && !allowEdits) return base;

    NSString *original = (full && !first.rawLetters && han(first.text)) ? first.text : nil;
    NSMutableOrderedSet<NSString *> *pool = [NSMutableOrderedSet orderedSetWithCapacity:24];
    std::vector<Source> sources;
    std::vector<double> priors;
    std::vector<bool> isPhoneticEdit;

    const NSUInteger maxJointCandLen = (!parseable || hasLongCorrected || (original && original.length > 10)) ? 16 : 10;
    auto addWord = [&](NSString *w, Source src, double prior, bool phon = false) {
        const NSUInteger cap = (src == Source::beam) ? 34 : 18;
        if (!w || w.length < 2 || w.length > maxJointCandLen || !han(w) || pool.count >= cap) return;
        NSUInteger existing = [pool indexOfObject:w];
        if (existing == NSNotFound) {
            [pool addObject:w];
            sources.push_back(src);
            priors.push_back(prior);
            isPhoneticEdit.push_back(phon);
        } else if (prior > priors[existing]) {
            priors[existing] = prior;
            sources[existing] = src;
            isPhoneticEdit[existing] = isPhoneticEdit[existing] || phon;
        }
    };

    if (original && original.length >= 2)
        addWord(original, first.corrected ? Source::edit : Source::direct, 0.0);

    // 1. Direct & display whole-input candidates
    if (!parseable) {
        NSMutableOrderedSet<NSString *> *direct = [NSMutableOrderedSet orderedSetWithCapacity:16];
        NSUInteger shown = 0;
        for (Candidate *item in QPCandidatesForDisplay(base, input.length)) {
            if (item.consumed == input.length && !item.rawLetters && !item.personalName && han(item.text))
                [direct addObject:item.text];
            if (++shown == PageSize) break;
        }
        for (NSString *w in QPCompleteCandidates(literal, input, items, 10))
            if (han(w)) [direct addObject:w];
        for (NSUInteger j = 0; j < std::min<NSUInteger>(direct.count, PageSize); ++j) {
            NSString *w = direct[j];
            const bool okLen = (w.length >= 3 || (hasVowel && (!original || original.length == 2) && w.length == 2));
            if (okLen && (!original || w.length == original.length))
                addWord(w, Source::direct, -0.32 * std::log1p(double(j)) - 0.55);
        }
    }

    // 2. Trailing vowel syllable-prefix completions ONLY for unparseable mixed pinyin
    if (!parseable && hasTrailingPrefixVowel) {
        static const char *kSufA[] = {"n", "ng", nullptr};
        static const char *kSufE[] = {"n", "ng", nullptr};
        static const char *kSufO[] = {"ng", "u", nullptr};
        const char **sufs = (lastCh == 'a') ? kSufA : (lastCh == 'e') ? kSufE : kSufO;
        for (const char **sp = sufs; *sp; ++sp) {
            Key ext = key + *sp;
            if (!index.canParse(ext.c_str(), ext.size())) continue;
            NSString *q = @(ext.c_str());
            for (Candidate *c in [literal lookup:q]) {
                if (c.consumed == ext.size() && !c.sentencePrefixLength && !c.composedInitials &&
                    c.text.length == 2) {
                    addWord(c.text, Source::direct, parseable ? -0.40 : 0.60);
                    break;
                }
            }
        }
    }

    // 3. 1-edit lexical repair candidates (2..10 chars)
    bool hasStrongEditKind = false, hasParseablePhonetic = false;
    int parseOrigCost = INT_MAX;
    const unichar ctxLast = context.length ? [context characterAtIndex:context.length - 1] : 0;
    if (allowEdits && !cancelled()) {
        const bool trailingModalVowel = (lastCh == 'a' || lastCh == 'o' || lastCh == 'e');
        const bool repeatBypass = parseable && hasRepeat && !trailingModalVowel;
        auto proposals = proposeRepairs(key, index, literal, parseable, leftMask, rightMask,
                                        repeatBypass, original ? original.length : 0, &parseOrigCost);
        for (size_t idx = 0; idx < proposals.size() && pool.count < 18; ++idx) {
            if (cancelled()) return base;
            const auto &prop = proposals[idx];
            if (!parseable && prop.kind != EditKind::omit) hasStrongEditKind = true;
            if (parseable && prop.kind == EditKind::phonetic) hasParseablePhonetic = true;
            const double ev = jointEditPrior(prop.kind, parseable);
            const NSUInteger perProp = parseable ? 3 : (idx < 2 ? 4 : 3);
            NSString *query = @(prop.spelling.c_str());
            NSArray<Candidate *> *looked = [literal lookup:query];
            NSMutableOrderedSet<NSString *> *propWords =
                [NSMutableOrderedSet orderedSetWithArray:QPCompleteCandidates(literal, query, looked, perProp)];
            if (maxJointCandLen > 12 && propWords.count < perProp) {
                for (Candidate *c in looked) {
                    if (c.consumed == query.length && !c.personalName && c.text.length > 12 &&
                        c.text.length <= maxJointCandLen && han(c.text))
                        [propWords addObject:c.text];
                    if (propWords.count >= perProp) break;
                }
            }
            NSUInteger j = 0;
            for (NSString *s in propWords) {
                if (s.length >= 2 && s.length <= maxJointCandLen && index.matches(s, prop.spelling, false)) {
                    addWord(s, Source::edit, ev - 0.70 * std::log1p(double(j)), prop.kind == EditKind::phonetic);
                    ++j;
                }
            }
            // Supplement top-2 repair proposals immediately (before idx=2..5 fill pool to 18!)
            // with 0.015ms pairs.qpl bigram-optimal readings (skipping already well-supported >=5-char clean sentences)!
            const bool skipCleanLongBigram = parseable && !hasRepeat && original && original.length >= 5 &&
                                             parseOrigCost <= int(original.length) * 270;
            if (!skipCleanLongBigram && idx < 2 && localModel && localModel.pairs && pool.count < 18) {
                NSArray<NSString *> *sounds = [literal syllables:query];
                const int m = int(sounds.count);
                if (m >= 3 && m <= 10) {
                    qp_readings::Letters parts[10];
                    bool okLetters = true;
                    for (int si = 0; si < m; ++si) {
                        if (!qp_readings::letters(literal, localModel, sounds[si], parts[si])) {
                            okLetters = false;
                            break;
                        }
                    }
                    if (okLetters) {
                        int bAdded = 0;
                        qp_readings::prefixes(qp_readings::Transitions(localModel.pairs), parts, m, ctxLast,
                                              [&](const unichar *chars) {
                            if (bAdded >= 2) return;
                            NSString *bs = [NSString stringWithCharacters:chars length:m];
                            if (acceptable(bs) && index.matches(bs, prop.spelling, false)) {
                                addWord(bs, Source::edit, ev - 0.25 - 0.55 * std::log1p(double(bAdded)),
                                        prop.kind == EditKind::phonetic);
                                ++bAdded;
                            }
                        });
                    }
                }
            }
        }
        if (!parseable || hasLongCorrected || (first.sentencePrefixLength > 0 && (!original || parseOrigCost >= int(original.length) * 295))) {
            bool hasPhonOpt = false;
            for (bool ph : isPhoneticEdit) if (ph) { hasPhonOpt = true; break; }
            if (!hasPhonOpt || hasLongCorrected) {
                for (Candidate *c in items) {
                    if (!c.corrected || c.consumed != input.length || c.personalName ||
                        c.text.length < 3 || c.text.length > maxJointCandLen || !han(c.text)) continue;
                    if ((original && [c.text isEqual:original]) || [pool containsObject:c.text]) continue;
                    int twoLex = INT_MAX;
                    if (matchTwoClassicPhonetic(key, c.text, index, literal, &twoLex) &&
                        (!parseable || parseOrigCost == INT_MAX || twoLex <= parseOrigCost - 180)) {
                        if (parseable) hasParseablePhonetic = true;
                        const double twoEv = !parseable ? 1.55 : ((hasLongCorrected && parseOrigCost < INT_MAX && twoLex + 360 <= parseOrigCost) ? -0.10 : -0.55);
                        addWord(c.text, Source::edit, twoEv, true);
                        break;
                    }
                }
            }
        }
    }

    if (cancelled() || (paths.empty() && (pool.count == 0 || (original && pool.count == 1 && [pool.firstObject isEqual:original]))))
        return base;

    // When a strong 1-edit keyboard/phonetic repair exists on an unparseable typo, cap mixed paths to 2 (or 1)
    // so 3rd-path mixed hallucinations neither slow down typos nor overwrite valid 1-edit repairs!
    if (cancelled()) return base;
    if (hasStrongEditKind && paths.size() > 2) paths.resize(2);

    // Detect pure initial-only abbreviation paths (even when containing 'a'/'e'/'o' like ojyzznsb or wmxagm)!
    const bool pureInitialsPath = !paths.empty() &&
        std::all_of(paths.front().second.begin(), paths.front().second.end(),
                    [](const Key &p) { return !p.empty() && p[0] == '*'; });
    const bool useJointScoring = hasVowel && !pureInitialsPath;

    NSMutableDictionary<NSString *, NSNumber *> *keyMap = [NSMutableDictionary dictionaryWithCapacity:32];
    NSMutableDictionary<NSString *, NSNumber *> *lmMap = [NSMutableDictionary dictionaryWithCapacity:32];

    auto ensureKeyScores = [&]() -> bool {
        if (!useJointScoring || pool.count == 0) return true;
        NSMutableArray<NSString *> *missing = [NSMutableArray array];
        for (NSString *w in pool) if (!keyMap[w]) [missing addObject:w];
        if (!missing.count) return true;
        NSArray<NSNumber *> *vals = net.scores(missing, context ?: @"", input, true);
        if (vals.count != missing.count || cancelled()) return false;
        for (NSUInteger i = 0; i < missing.count; ++i) keyMap[missing[i]] = vals[i];
        return true;
    };

    NSString *rawOrig = (parseable && original && items.firstObject.consumed == input.length &&
                         !items.firstObject.rawLetters && han(items.firstObject.text) &&
                         items.firstObject.text.length == original.length &&
                         ![items.firstObject.text isEqual:original])
                            ? items.firstObject.text
                            : nil;

    auto ensureLmScores = [&]() -> bool {
        if (pool.count == 0) return true;
        NSMutableArray<NSString *> *missing = [NSMutableArray array];
        if (parseable || !useJointScoring || pool.count <= 8) {
            for (NSString *w in pool) if (!lmMap[w]) [missing addObject:w];
        } else {
            // Evaluate pure-LM fluency on original + top 6 edit/direct finalists + top 4 beam finalists + phonetic edits!
            std::vector<std::pair<double, NSUInteger>> editOrder, beamOrder;
            for (NSUInteger i = (original ? 1 : 0); i < pool.count; ++i) {
                double ks = keyMap[pool[i]] ? keyMap[pool[i]].doubleValue : -10.0;
                if (sources[i] == Source::beam) beamOrder.push_back({0.55 * ks + priors[i], i});
                else editOrder.push_back({0.85 * ks + priors[i], i});
            }
            std::sort(editOrder.rbegin(), editOrder.rend());
            std::sort(beamOrder.rbegin(), beamOrder.rend());
            std::vector<bool> keep(pool.count, false);
            if (original) keep[0] = true;
            for (size_t r = 0; r < std::min<size_t>(7, editOrder.size()); ++r) keep[editOrder[r].second] = true;
            for (size_t r = 0; r < std::min<size_t>(7, beamOrder.size()); ++r) keep[beamOrder[r].second] = true;
            for (NSUInteger i = 0; i < pool.count; ++i) if (isPhoneticEdit[i]) keep[i] = true;
            for (NSUInteger i = 0; i < pool.count; ++i)
                if (keep[i] && !lmMap[pool[i]]) [missing addObject:pool[i]];
        }
        if (hasParseablePhonetic && rawOrig && !lmMap[rawOrig] && ![missing containsObject:rawOrig])
            [missing addObject:rawOrig];
        if (!missing.count) return true;
        const bool reusePurePrefix = parseable && original && (context.length + original.length + 2 <= 44);
        Prefix *savedPrefix = net.prefix;
        if (!reusePurePrefix) net.prefix = nullptr;
        NSArray<NSNumber *> *vals = net.scores(missing, context ?: @"", nil, false);
        if (!reusePurePrefix) net.prefix = savedPrefix;
        if (vals.count != missing.count || cancelled()) return false;
        for (NSUInteger i = 0; i < missing.count; ++i) lmMap[missing[i]] = vals[i];
        return true;
    };

    uint64_t origProtectedMask = 0;
    if (parseable && original && original.length >= 2 && original.length <= 24) {
        NSArray<NSString *> *origSounds = [literal syllables:input compoundWords:&origProtectedMask];
        if (origSounds.count != original.length) origProtectedMask = 0;
    }
    auto breaksProtectedCompound = [&](NSString *cand) -> bool {
        if (!origProtectedMask || !original || cand.length != original.length) return false;
        for (NSUInteger ci = 0; ci < original.length; ++ci) {
            if (((origProtectedMask >> ci) & 1ULL) && [cand characterAtIndex:ci] != [original characterAtIndex:ci])
                return true;
        }
        return false;
    };

    // Fast Pure-LM short-circuit on ~88% of clean parseable inputs (skips Joint keyScore pass when no edit is even remotely close),
    // while letting genuine borderline phonetic/typo repairs (>= 0.85) proceed to full Joint keyScore disambiguation!
    if (parseable && original && pool.count > 1) {
        if (!ensureLmScores()) return base;
        const bool strongCleanLex = !hasRepeat && (key[0] != 'a' && key[0] != 'e' && key[0] != 'o') &&
                                    (parseOrigCost < int(original.length) * 315);
        NSUInteger refLen = original.length;
        for (NSUInteger i = 1; i < pool.count; ++i)
            if (sources[i] == Source::edit) refLen = std::min(refLen, pool[i].length);
        const NSUInteger maxScaleLen = (hasLongCorrected && refLen > 10) ? 12 : 8;
        const double scale = std::pow(double(std::clamp<NSUInteger>(refLen, 3, maxScaleLen)), 0.80);
        const double lmPrior = lmMap[original].doubleValue;
        const double phonLmPrior = (rawOrig && lmMap[rawOrig] && lmMap[rawOrig].doubleValue < -5.6)
                                       ? std::min(lmPrior, 0.55 * lmPrior + 0.45 * lmMap[rawOrig].doubleValue)
                                       : lmPrior;
        double maxUpper = -INFINITY;
        for (NSUInteger i = 1; i < pool.count; ++i) {
            NSString *w = pool[i];
            if (!lmMap[w]) continue;
            const double lmVal = lmMap[w].doubleValue;
            if (sources[i] == Source::edit && lmVal < -7.5) continue;
            const bool brokeCompound = !hasRepeat && breaksProtectedCompound(w);
            const double baseLm = (isPhoneticEdit[i] && !brokeCompound) ? phonLmPrior : lmPrior;
            const double compoundGuard = brokeCompound ? 0.40 : 0.0;
            maxUpper = std::max(maxUpper, (lmVal - baseLm) * scale + priors[i] - compoundGuard);
        }
        if (maxUpper < (strongCleanLex ? 2.0 : 0.85)) return base;
    }

    auto evaluatePool = [&](double &outTopGain, NSUInteger &outBestIdx, double &outBestEditLm) -> bool {
        outTopGain = -INFINITY;
        outBestIdx = 0;
        outBestEditLm = -INFINITY;
        if (pool.count == 0 || (original && pool.count == 1 && [pool.firstObject isEqual:original])) return true;
        if (!ensureKeyScores() || !ensureLmScores()) return false;

        NSUInteger refLen = original ? original.length : 8;
        for (NSUInteger i = 0; i < pool.count; ++i) {
            if (sources[i] == Source::edit) refLen = std::min(refLen, pool[i].length);
        }
        if (refLen == 8 && !paths.empty()) refLen = paths.front().second.size();
        const double minClamp = parseable ? 3 : 2;
        const NSUInteger maxScaleLen = (hasLongCorrected && refLen > 10) ? 12 : 8;
        const double scale = std::pow(double(std::clamp<NSUInteger>(refLen, NSUInteger(minClamp), maxScaleLen)), 0.80);

        const double lmPrior = original ? lmMap[original].doubleValue : -7.25;
        const double phonLmPrior = (original && rawOrig && lmMap[rawOrig] && lmMap[rawOrig].doubleValue < -5.6)
                                       ? std::min(lmPrior, 0.55 * lmPrior + 0.45 * lmMap[rawOrig].doubleValue)
                                       : lmPrior;
        auto normKeyScore = [&](NSString *w) -> double {
            double rawKs = keyMap[w].doubleValue;
            if (w.length == refLen) return rawKs;
            return rawKs * std::pow(double(w.length + 1), eosLengthAlpha - 1.0) *
                   std::pow(double(refLen + 1), 1.0 - eosLengthAlpha);
        };
        const double origKey = (useJointScoring && original) ? normKeyScore(original) : 0.0;
        double peakEditKey = -INFINITY, peakBeamKey = -INFINITY;
        if (useJointScoring && !original) {
            for (NSUInteger i = 0; i < pool.count; ++i) {
                const double nk = normKeyScore(pool[i]);
                if (sources[i] == Source::beam) peakBeamKey = std::max(peakBeamKey, nk);
                else peakEditKey = std::max(peakEditKey, nk);
            }
        }

        const bool strongCleanLex = (parseable && !hasRepeat && (key[0] != 'a' && key[0] != 'e' && key[0] != 'o') &&
                                     original && parseOrigCost < int(original.length) * 315);
        for (NSUInteger i = (original ? 1 : 0); i < pool.count; ++i) {
            NSString *w = pool[i];
            NSNumber *lmObj = lmMap[w];
            if (!lmObj) continue;
            const double lmVal = lmObj.doubleValue;
            if (sources[i] == Source::edit && lmVal > outBestEditLm) outBestEditLm = lmVal;
            if (sources[i] == Source::edit && lmVal < (parseable ? -7.5 : -7.6)) continue;
            double gain;
            if (original) {
                const bool parsePhon = parseable && isPhoneticEdit[i];
                const bool brokeCompound = parseable && !hasRepeat && breaksProtectedCompound(w);
                const double baseLm = (parsePhon && !brokeCompound) ? phonLmPrior : lmPrior;
                const bool isMixedBeam = (sources[i] == Source::beam);
                const double lmWeight = (!useJointScoring || parsePhon || strongCleanLex || isMixedBeam) ? scale : 0.85 * scale;
                gain = (lmVal - baseLm) * lmWeight + priors[i] - (brokeCompound ? 0.40 : 0.0);
                if (useJointScoring) {
                    double kDelta = normKeyScore(w) - origKey;
                    if (brokeCompound) {
                        gain += 0.65 * std::clamp(kDelta, -0.80, 0.10);
                    } else if (strongCleanLex) {
                        kDelta = std::clamp(kDelta, -0.25, 0.0);
                        gain += 0.40 * kDelta;
                    } else if (isMixedBeam) {
                        gain += 0.35 * std::max(-0.40, kDelta);
                    } else {
                        if (parsePhon) kDelta = std::max(-0.20, kDelta);
                        gain += (sources[i] == Source::edit ? (parsePhon ? 0.65 : 0.85) : 0.65) * kDelta;
                    }
                }
            } else {
                gain = (lmVal - lmPrior) * scale + priors[i];
                if (useJointScoring) {
                    if (sources[i] == Source::beam) {
                        // Compare mixed-pinyin beam candidates against peakBeamKey (never penalized by 1-edit full-pinyin peakEditKey!)
                        if (std::isfinite(peakBeamKey))
                            gain += 0.45 * (normKeyScore(w) - peakBeamKey);
                    } else {
                        const double refPeak = std::isfinite(peakEditKey) ? peakEditKey : peakBeamKey;
                        gain += 0.85 * (normKeyScore(w) - refPeak);
                    }
                }
            }
            if (gain > outTopGain) {
                outTopGain = gain;
                outBestIdx = i;
            }
        }
        return true;
    };

    double topGain = -INFINITY, bestEditLm = -INFINITY;
    NSUInteger bestIdx = 0;
    bool skipBeam = false;
    if (hasStrongEditKind && !paths.empty()) {
        // Check prefix-cached keyScores FIRST so we don't wipe net.prefix before runConstrainedJointBeam
        // unless an edit candidate is clearly dominant enough to skip beam!
        bool worthPreEval = !useJointScoring;
        if (useJointScoring && ensureKeyScores()) {
            if (original) {
                const double origKey = keyMap[original].doubleValue;
                for (NSUInteger i = 1; i < pool.count; ++i)
                    if (sources[i] == Source::edit && 0.85 * (keyMap[pool[i]].doubleValue - origKey) + priors[i] >= 1.0) { worthPreEval = true; break; }
            } else {
                for (NSUInteger i = 0; i < pool.count; ++i)
                    if (sources[i] == Source::edit && priors[i] >= 0.65) { worthPreEval = true; break; }
            }
        }
        if (worthPreEval) {
            if (!evaluatePool(topGain, bestIdx, bestEditLm)) return base;
            skipBeam = sources[bestIdx] == Source::edit &&
                       ((topGain >= 3.0 && bestEditLm >= -4.8) || (topGain >= 4.5 && bestEditLm >= -5.65));
        }
    } else if (paths.empty()) {
        if (hasStrongEditKind || pool.count > (original ? 1u : 0u)) {
            if (!evaluatePool(topGain, bestIdx, bestEditLm)) return base;
            skipBeam = hasStrongEditKind && sources[bestIdx] == Source::edit &&
                       ((topGain >= 3.0 && bestEditLm >= -4.8) || (topGain >= 4.5 && bestEditLm >= -5.65));
        }
    }

    const size_t beforeBeam = pool.count;
    if (!skipBeam && !cancelled()) {
        if (!paths.empty()) {
            const double beamBase = hasStrongEditKind ? 0.65 : 0.85;
            if (localModel && localModel.pairs) {
                qp_readings::Transitions table(localModel.pairs);
                for (const auto &p : paths) {
                    bigramAbbrevProposals(table, p.second, index, ctxLast, [&](NSString *s, int rankIdx) {
                        addWord(s, Source::beam, 0.55 * p.first + beamBase - 0.06 * double(rankIdx));
                    });
                }
            }
            if (useJointScoring) {
                // Combine Joint Pinyin+Hanzi constrained beam (reusing exact <eos> jointSc directly into keyMap!)
                // AND Pure-LM SearchState (reusing avgScore directly into lmMap!),
                // then evaluatePool picks the winner with zero redundant forward passes!
                runConstrainedJointBeam(net, context ?: @"", input, paths, index, [&](NSString *s, double pathCost, double jointSc) {
                    addWord(s, Source::beam, 0.55 * pathCost + beamBase);
                    if ([pool containsObject:s]) keyMap[s] = @(jointSc);
                });
                std::unique_ptr<SearchState> transient;
                auto &state = cache ? *cache : transient;
                if (!state) state = std::make_unique<SearchState>();
                const size_t purePathsCap = hasStrongEditKind ? 1 : paths.size();
                std::vector<Path> purePaths(paths.begin(), paths.begin() + purePathsCap);
                state->run(purePaths, index, net, [&](NSString *s, double avgScore, double pathCost) {
                    addWord(s, Source::beam, 0.55 * pathCost + beamBase);
                    if (!context.length && [pool containsObject:s]) lmMap[s] = @(avgScore);
                });
            } else {
                std::unique_ptr<SearchState> transient;
                auto &state = cache ? *cache : transient;
                if (!state) state = std::make_unique<SearchState>();
                const size_t purePathsCap = hasStrongEditKind ? 1 : paths.size();
                std::vector<Path> purePaths(paths.begin(), paths.begin() + purePathsCap);
                state->run(purePaths, index, net, [&](NSString *s, double avgScore, double pathCost) {
                    addWord(s, Source::beam, 0.55 * pathCost + beamBase);
                    if (!context.length && [pool containsObject:s]) lmMap[s] = @(avgScore);
                });
            }
        } else if (!parseable && allowEdits && !hasStrongEditKind && pool.count <= (original ? 1u : 0u) && n >= 5 && n <= 28) {
            runJointBeam(net, context ?: @"", input, std::min<size_t>(8, n), [&](NSString *s, double /*beamScore*/) {
                if (s.length >= 3 && s.length <= 8) addWord(s, Source::edit, 0.50);
            });
        }
        if (pool.count > beforeBeam || lmMap.count < pool.count) {
            if (!evaluatePool(topGain, bestIdx, bestEditLm)) return base;
        }
    }

    const double promoteThresh = wholeShortMixed ? 2.65 : 2.0;
    return topGain >= promoteThresh ? promote(base, input.length, pool[bestIdx], sources[bestIdx]) : base;
}

// ==================== Entry Point (dispatches v2 Joint vs v1 Legacy) ====================

inline NSArray<Candidate *> *rank(const Channel &channel, Model &net, LocalRank *localModel,
                                 Engine *literal, NSString *context, NSString *input,
                                 NSArray<Candidate *> *items, NSArray<Candidate *> *base,
                                 bool allowEdits, std::unique_ptr<SearchState> *cache) {
    if (net.joint) {
        return rankJoint(channel, net, localModel, literal, context, input, items, base, allowEdits, cache);
    }

    auto cancelled = [&]() { return net.prefix && net.prefix->abandoned.load(std::memory_order_relaxed); };
    Candidate *first = base.firstObject;
    const bool full = first.consumed == input.length;
    if (!literal || first.personalName || first.modelName || first.customWord || cancelled()) return base;
    const bool interiorShortAscii = full && !first.rawLetters && hasAccidentalInteriorAscii(first.text, input);
    const bool hasLongCorrected = allowEdits && (!full || (first.text.length > 10 && first.text.length <= 16)) &&
                                  hasLongCorrectedCandidate(items, input.length);
    const NSUInteger maxFirstLen = 16;
    if (full && !first.rawLetters && !interiorShortAscii && (!han(first.text) || first.text.length > maxFirstLen)) return base;

    const Key key = input.UTF8String;
    const size_t n = key.size();
    if (n < 3 || n > 54u) return base;
    const auto &index = channel.index;
    uint64_t leftMask = 0, rightMask = 0;
    index.reachMasks(key.c_str(), n, leftMask, rightMask);
    const int literalFullCost = (((leftMask >> n) & 1) != 0) ? [literal fullPathCost:key.c_str() length:int(n)] : INT_MAX;
    const bool parseable = literalFullCost != INT_MAX;

    if (parseable && full && !first.rawLetters && !interiorShortAscii) {
        if (first.text.length <= 1) return base;
        if (first.text.length == 2 && !first.sentencePrefixLength && !context.length &&
            literalFullCost < 720)
            return base;
    }

    bool hasVowel = false, hasDigraph = false, hasRepeat = false;
    for (size_t i = 0; i < n; ++i) {
        const char c = key[i];
        if (c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u' || c == 'v') hasVowel = true;
        if (i > 0 && c == key[i - 1]) hasRepeat = true;
        if (i > 0 && c == 'h' && (key[i - 1] == 'z' || key[i - 1] == 'c' || key[i - 1] == 's')) hasDigraph = true;
    }

    auto paths = (!parseable && (!first.corrected || (hasVowel && hasDigraph)) && n <= 38)
                     ? segments(key, index, hasVowel, 5)
                     : std::vector<Path>{};

    bool wholeShortMixed = false;
    if (!parseable && full && !first.rawLetters && !first.corrected &&
        first.text.length <= 4 && index.matches(first.text, key, true)) {
        const bool digraphOverSplit = hasVowel && hasDigraph && !paths.empty() &&
                                      paths.front().second.size() < first.text.length;
        const bool interiorRepeatTypo = hasVowel && hasRepeat && first.text.length < n;
        const bool stitchedRepeatAbbrev = !hasVowel && hasRepeat && first.sentencePrefixLength > 0;
        const bool mixedThreeFour = hasVowel && first.text.length >= 3 && first.text.length < n;
        const bool ctxTwoMixed = hasVowel && context.length > 0 && first.text.length == 2 && first.text.length < n;
        const bool stitchedTwoMixed = hasVowel && first.text.length == 2 && first.text.length < n &&
                                      first.sentencePrefixLength > 0;
        if ((mixedThreeFour || (hasVowel && first.text.length == 2 && !context.length)) && first.sentencePrefixLength == 0)
            wholeShortMixed = true;
        if (!digraphOverSplit && !interiorRepeatTypo && !stitchedRepeatAbbrev &&
            !mixedThreeFour && !ctxTwoMixed && !stitchedTwoMixed)
            return base;
    }
    auto isVowelCh = [](char c) {
        return c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u' || c == 'v';
    };
    const bool stitchedPureMixed = !parseable && full && !first.rawLetters && !first.corrected &&
                                   first.sentencePrefixLength > 0 && hasVowel && n >= 5;
    const bool leadingAbbrevMixed = stitchedPureMixed &&
                                    !isVowelCh(key[0]) && !isVowelCh(key[1]) &&
                                    !(key[1] == 'h' && (key[0] == 'z' || key[0] == 'c' || key[0] == 's') && isVowelCh(key[2]));
    if (parseable && full && !first.rawLetters && first.text.length <= 4 && index.matches(first.text, key, true))
        return base;
    if (parseable && !allowEdits) return base;

    NSString *original = (full && !first.rawLetters && han(first.text)) ? first.text : nil;
    struct RichOption {
        NSString *text;
        Source source;
        double evidence;
        bool isPhon;
        uint8_t subSrcBit;
        uint8_t editBit;
        int lexCost;
        float fullSylRatio;
        float qwertyBonus;
    };
    std::vector<RichOption> options;
    bool hasStrongEditKind = false;
    int parseOrigCost = INT_MAX;
    const unichar ctxLast = context.length ? [context characterAtIndex:context.length - 1] : 0;
    const char lastCh = key.back();
    const bool hasTrailingPrefixVowel = (lastCh == 'a' || lastCh == 'e' || lastCh == 'o') &&
                                        n >= 4 && n <= 12 && index.validInitial[key[n - 2] - 'a'];

    auto pathFullSylRatio = [&](const Parts &ps) -> float {
        size_t fullLets = 0;
        for (const auto &pt : ps) {
            if (!pt.empty() && pt[0] != '*') fullLets += pt.size();
        }
        return std::clamp(float(fullLets) / float(std::max<size_t>(1, n)), 0.0f, 1.0f);
    };
    const float topPathSylRatio = paths.empty() ? 0.0f : pathFullSylRatio(paths.front().second);

    auto pushOpt = [&](NSString *txt, Source src, double ev, bool isPhon = false,
                       uint8_t subBit = 1, uint8_t eBit = 0, int lCost = INT_MAX,
                       float sylRat = 0.0f, float qBonus = 0.0f) {
        options.push_back({txt, src, ev, isPhon, subBit, eBit, lCost, sylRat, qBonus});
    };

    if (!parseable) {
        NSMutableOrderedSet<NSString *> *direct = [NSMutableOrderedSet orderedSet];
        NSUInteger shown = 0;
        for (Candidate *item in QPCandidatesForDisplay(base, input.length)) {
            if (item.consumed == input.length && item.text.length <= 16 && han(item.text) &&
                !item.personalName) [direct addObject:item.text];
            if (++shown == PageSize) break;
        }
        for (NSString *word in QPCompleteCandidates(literal, input, items, 10))
            if (han(word)) [direct addObject:word];
        for (NSUInteger j = 0; j < std::min<NSUInteger>(direct.count, PageSize); j++) {
            NSString *word = direct[j];
            const bool exactMixed = hasVowel && index.matches(word, key, true);
            const bool correctedDeletionVsMixed = first.corrected && original && exactMixed &&
                                                  word.length == original.length + 1 && word.length >= 3;
            const bool okLen = (word.length >= 3 || (hasVowel && (!original || original.length == 2) && word.length == 2));
            if (okLen && (!original || word.length == original.length || correctedDeletionVsMixed)) {
                const double baseEv = correctedDeletionVsMixed ? 2.15
                                    : (exactMixed ? (wholeShortMixed ? 1.15 : 0.75) : -0.60);
                pushOpt(word, Source::direct, baseEv - .32 * std::log1p(double(j)),
                        false, 1, 0, INT_MAX, exactMixed ? std::max(0.75f, topPathSylRatio) : 0.0f);
            }
        }
        if (!hasVowel && n >= 4 && n <= 8 && first.composedInitials) {
            NSUInteger pj = 0;
            for (NSString *pw in [literal pureInitialPhrasesForInput:input limit:4]) {
                if ((!original || pw.length == original.length) && index.matches(pw, key, true)) {
                    pushOpt(pw, Source::direct, 0.35 - .22 * std::log1p(double(pj)), false, 1, 0, INT_MAX, 0.0f);
                    ++pj;
                }
            }
        }
        if (hasTrailingPrefixVowel) {
            static const char *kSufA[] = {"n", "ng", nullptr};
            static const char *kSufE[] = {"n", "ng", nullptr};
            static const char *kSufO[] = {"ng", "u", nullptr};
            const char **sufs = (lastCh == 'a') ? kSufA : (lastCh == 'e') ? kSufE : kSufO;
            for (const char **sp = sufs; *sp; ++sp) {
                Key ext = key + *sp;
                if (!index.canParse(ext.c_str(), ext.size())) continue;
                NSString *q = @(ext.c_str());
                for (Candidate *c in [literal lookup:q]) {
                    if (c.consumed == ext.size() && !c.sentencePrefixLength && !c.composedInitials &&
                        c.text.length == 2) {
                        pushOpt(c.text, Source::direct, 0.55, false, 1, 0, INT_MAX, 0.85f);
                        break;
                    }
                }
            }
        }
    } else if (full && first.corrected && !hasRepeat) {
        const int litCost = [literal fullPathCost:key.c_str() length:int(n)];
        int litAdded = 0;
        for (Candidate *c in items) {
            if (c.corrected || c.personalName || c.composedInitials || c.consumed != input.length ||
                c.text.length < 3 || c.text.length > 16 || !han(c.text))
                continue;
            if (litCost >= int(c.text.length) * 335 || !index.matches(c.text, key, false)) continue;
            pushOpt(c.text, Source::direct, 1.35 - 0.35 * double(litAdded), false, 1, 0, litCost, 1.0f);
            if (++litAdded >= 2) break;
        }
    }

    bool hasAnyEditProposal = false, hasAny1EditProposal = false;
    if (allowEdits && !cancelled()) {
        const bool repeatBypass = parseable && hasRepeat && !(lastCh == 'a' || lastCh == 'o' || lastCh == 'e');
        const bool attestedTwoWhole = parseable && !context.length && original && original.length == 2 &&
                                      !first.sentencePrefixLength;
        auto proposals = proposeRepairs(key, index, literal, parseable, leftMask, rightMask,
                                        repeatBypass, original ? original.length : 0, &parseOrigCost,
                                        attestedTwoWhole, hasLongCorrected, first.corrected, context.length > 0);
        hasAnyEditProposal = !proposals.empty();
        for (const auto &pr : proposals) {
            if (!pr.twoEdit) { hasAny1EditProposal = true; break; }
        }
        const int bestPropLex = proposals.empty() ? 0 : proposals.front().lexCost;
        for (size_t idx = 0; idx < proposals.size() && options.size() < 22; ++idx) {
            if (cancelled()) return base;
            const auto &prop = proposals[idx];
            const bool isPhon = (prop.kind == EditKind::phonetic);
            const uint8_t eBit = uint8_t(1u << unsigned(prop.kind));
            if (!parseable && !prop.twoEdit && prop.kind != EditKind::omit) hasStrongEditKind = true;
            // Mild lexical-plausibility decay for lower-ranked spelling proposals so rare multi-char parses
            // don't outscore strong 1-edit lexical words purely on unigram LM log-prob!
            const double lexLag = (!parseable && prop.lexCost > bestPropLex + 80)
                                      ? std::min(0.45, 0.0009 * double(prop.lexCost - bestPropLex - 80))
                                      : 0.0;
            const double ev = repairEvidence(prop.kind, parseable) - lexLag + 0.55 * double(prop.qwertyBonus) -
                              (prop.twoEdit ? 0.35 : 0.0);
            const NSUInteger perProp = parseable ? 3 : (idx < 2 ? 5 : 3);
            const NSUInteger maxCandLen = 16;
            NSString *query = @(prop.spelling.c_str());
            NSArray<Candidate *> *looked = [literal lookup:query];
            NSMutableOrderedSet<NSString *> *propWords =
                [NSMutableOrderedSet orderedSetWithArray:QPCompleteCandidates(literal, query, looked, perProp)];
            if (maxCandLen > 12 && propWords.count < perProp) {
                for (Candidate *c in looked) {
                    if (c.consumed == query.length && !c.personalName && c.text.length > 12 &&
                        c.text.length <= maxCandLen && han(c.text))
                        [propWords addObject:c.text];
                    if (propWords.count >= perProp) break;
                }
            }
            NSUInteger j = 0;
            for (NSString *s in propWords) {
                if (s.length < 2 || s.length > maxCandLen || !index.matches(s, prop.spelling, false)) continue;
                const bool allowParseableTwo = parseable && s.length == 2 && j == 0 &&
                                               (((first.sentencePrefixLength > 0 || first.corrected) &&
                                                 prop.lexCost < (isPhon ? 780 : 480) &&
                                                 parseOrigCost >= (isPhon ? 940 : 900) &&
                                                 prop.lexCost + 300 < parseOrigCost) ||
                                                (context.length > 0 && isPhon && prop.lexCost < 780));
                if (s.length >= 3 || (!parseable && s.length == 2) || allowParseableTwo) {
                    const bool leadingOrphanVowel = (n >= 4 && (key[0] == 'a' || key[0] == 'e' || key[0] == 'o'));
                    const double sameLenOmitBonus = (parseable && prop.kind == EditKind::omit &&
                                                     original && s.length == original.length)
                                                        ? (leadingOrphanVowel ? 0.65
                                                                              : ((prop.qwertyBonus > 0.0f && prop.lexCost + 115 <= parseOrigCost) ? 0.28 : 0.0))
                                                        : 0.0;
                    pushOpt(s, Source::edit, ev + sameLenOmitBonus - .65 * std::log1p(double(j)),
                            isPhon, 2, eBit, prop.lexCost, 1.0f, prop.qwertyBonus);
                }
                ++j;
            }
            if (((!parseable && idx == 0 && query.length >= 10) ||
                 (parseable && isPhon && idx < 2 && query.length >= 8 &&
                  (hasRepeat || first.corrected || !original || parseOrigCost >= int(original.length) * 305)))) {
                int altAdded = 0;
                const int altCap = (!parseable || idx > 0) ? 2 : 3;
                for (NSString *alt in [literal sentenceAlternatives:query excessCosts:nil pairs:(localModel ? localModel.pairs : nil)]) {
                    if (altAdded >= altCap) break;
                    if ([propWords containsObject:alt]) continue;
                    const NSUInteger minAltLen = !parseable ? 4 : 3;
                    if (alt.length >= minAltLen && alt.length <= maxCandLen && han(alt) &&
                        index.matches(alt, prop.spelling, false)) {
                        const double altPen = !parseable ? (.35 + .35 * double(altAdded)) : (.28 + .32 * double(altAdded));
                        pushOpt(alt, Source::edit, ev - altPen, isPhon, 2, eBit, prop.lexCost, 1.0f, prop.qwertyBonus);
                        ++altAdded;
                    }
                }
            }
            const bool skipCleanLongBigram = parseable && !hasRepeat && original && original.length >= 5 &&
                                             parseOrigCost <= int(original.length) * 270;
            if (!skipCleanLongBigram && idx < 2 && localModel && localModel.pairs && options.size() < 26) {
                uint64_t repCompMask = 0;
                NSArray<NSString *> *sounds = [literal syllables:query compoundWords:&repCompMask];
                const int m = int(sounds.count);
                if (m >= 3 && m <= 16) {
                    qp_readings::Letters parts[16];
                    bool okLetters = true;
                    for (int si = 0; si < m; ++si) {
                        if (!qp_readings::letters(literal, localModel, sounds[si], parts[si])) {
                            okLetters = false;
                            break;
                        }
                    }
                    if (okLetters) {
                        qp_readings::Transitions repTrans(localModel.pairs);
                        // Anchored unprotected single-site & final-character homophone refinement on top repair
                        if ((!parseable || isPhon) && idx == 0 && propWords.count > 0 && propWords.firstObject.length == NSUInteger(m)) {
                            unichar baseChars[16];
                            [propWords.firstObject getCharacters:baseChars range:NSMakeRange(0, m)];
                            struct HomCand { int delta; unichar text[16]; };
                            std::vector<HomCand> homs;
                            homs.reserve(8);
                            for (int pos = 0; pos < m; ++pos) {
                                if ((repCompMask & (1ULL << pos)) && pos + 1 < m) continue;
                                const unichar prev = pos ? baseChars[pos - 1] : ctxLast;
                                const unichar next = (pos + 1 < m) ? baseChars[pos + 1] : 0;
                                const int baseBi = repTrans.cost(prev, baseChars[pos]) + (next ? repTrans.cost(baseChars[pos], next) : 0);
                                const int lim = std::min(parts[pos].count, (pos + 1 == m) ? 14 : 16);
                                int bestD = -65;
                                unichar bestCh = 0;
                                for (int r = 0; r < lim; ++r) {
                                    const unichar alt = parts[pos].chars[r];
                                    if (alt == baseChars[pos]) continue;
                                    const int bi = repTrans.cost(prev, alt) + (next ? repTrans.cost(alt, next) : 0);
                                    const int d = bi - baseBi;
                                    if (d < bestD) { bestD = d; bestCh = alt; }
                                }
                                if (bestCh) {
                                    HomCand hc{bestD, {}};
                                    std::memcpy(hc.text, baseChars, size_t(m) * sizeof(unichar));
                                    hc.text[pos] = bestCh;
                                    homs.push_back(hc);
                                }
                            }
                            std::sort(homs.begin(), homs.end(), [](const HomCand &a, const HomCand &b) {
                                return a.delta < b.delta;
                            });
                            for (const auto &hc : homs) {
                                NSString *hs = [NSString stringWithCharacters:hc.text length:m];
                                if (![propWords containsObject:hs] && acceptable(hs) && index.matches(hs, prop.spelling, false)) {
                                    pushOpt(hs, Source::edit, ev - .40, isPhon, 4, eBit, prop.lexCost, 1.0f, prop.qwertyBonus);
                                    break;
                                }
                            }
                        }
                        int bAdded = 0;
                        qp_readings::prefixes(repTrans, parts, m, ctxLast,
                                              [&](const unichar *chars) {
                            if (bAdded >= 2) return;
                            NSString *bs = [NSString stringWithCharacters:chars length:m];
                            if (acceptable(bs) && index.matches(bs, prop.spelling, false)) {
                                pushOpt(bs, Source::edit, ev - .25 - .55 * std::log1p(double(bAdded)), isPhon, 4, eBit, prop.lexCost, 1.0f, prop.qwertyBonus);
                                ++bAdded;
                            }
                        });
                    }
                }
            }
        }
        if (cancelled()) return base;
        // Tier-3 fallback: exact 2-edit classic phonetic sentence candidate from Engine.m.
        if (!parseable || hasLongCorrected || (first.sentencePrefixLength > 0 && (!original || parseOrigCost >= int(original.length) * 295))) {
            bool hasPhonOpt = false;
            for (const auto &opt : options) if (opt.isPhon) { hasPhonOpt = true; break; }
            if (!hasPhonOpt || hasLongCorrected) {
                for (Candidate *c in items) {
                    if (!c.corrected || c.consumed != input.length || c.personalName ||
                        c.text.length < 3 || c.text.length > 16 || !han(c.text)) continue;
                    if (original && [c.text isEqual:original]) continue;
                    bool alreadyAdded = false;
                    for (const auto &opt : options) if ([opt.text isEqual:c.text]) { alreadyAdded = true; break; }
                    if (alreadyAdded) continue;
                    int twoLex = INT_MAX;
                    if (matchTwoClassicPhonetic(key, c.text, index, literal, &twoLex) &&
                        (!parseable || parseOrigCost == INT_MAX || twoLex <= parseOrigCost - 180)) {
                        hasAnyEditProposal = true;
                        const double twoEv = !parseable ? 1.55 : ((hasLongCorrected && parseOrigCost < INT_MAX && twoLex + 360 <= parseOrigCost) ? -0.10 : -0.55);
                        pushOpt(c.text, Source::edit, twoEv, true, 2,
                                uint8_t(1u << unsigned(EditKind::phonetic)), twoLex, 1.0f, -0.25f);
                        break;
                    }
                }
            }
        }
    }

    if (cancelled()) return base;
    if (hasStrongEditKind && paths.size() > 2) paths.resize(2);
    if (!paths.empty() && localModel && localModel.pairs) {
        const double beamBase = hasStrongEditKind ? 0.65 : 0.85;
        qp_readings::Transitions table(localModel.pairs);
        for (size_t pi = 0; pi < paths.size(); ++pi) {
            if (cancelled()) return base;
            const auto &p = paths[pi];
            const float sr = pathFullSylRatio(p.second);
            if (pi < 3 && p.second.size() >= 4 && p.second.size() <= 14) {
                NSMutableArray<NSString *> *nsParts = [NSMutableArray arrayWithCapacity:p.second.size()];
                for (const auto &pt : p.second) [nsParts addObject:@(pt.c_str())];
                int pRank = 0;
                for (NSString *phr in [literal mixedPhraseCandidatesForParts:nsParts contextLast:ctxLast pairs:localModel.pairs]) {
                    if (acceptable(phr) && index.matches(phr, key, true)) {
                        pushOpt(phr, Source::beam, 0.55 * p.first + beamBase + 0.14 - 0.06 * double(pRank), false, 8, 0, INT_MAX, sr);
                        ++pRank;
                    }
                }
            }
            bigramAbbrevProposals(table, p.second, index, ctxLast, [&](NSString *s, int rankIdx) {
                pushOpt(s, Source::beam, 0.55 * p.first + beamBase - 0.06 * double(rankIdx), false, 8, 0, INT_MAX, sr);
            });
        }
    }

    if ((paths.empty() && options.empty()) || cancelled()) return base;

    NSString *rawOrig = (parseable && original && items.firstObject.consumed == input.length &&
                         !items.firstObject.rawLetters && han(items.firstObject.text) &&
                         items.firstObject.text.length == original.length &&
                         ![items.firstObject.text isEqual:original])
                            ? items.firstObject.text
                            : nil;

    NSMutableOrderedSet<NSString *> *words = [NSMutableOrderedSet orderedSet];
    if (original) [words addObject:original];
    for (const auto &item : options) {
        if (words.count >= 40) break;
        [words addObject:item.text];
    }
    if (hasAnyEditProposal && rawOrig && ![words containsObject:rawOrig])
        [words addObject:rawOrig];
    if (paths.empty() && words.count <= (original ? 1u : 0u)) return base;

    uint64_t origProtectedMask = 0;
    if (parseable && original && original.length >= 2 && original.length <= 24) {
        NSArray<NSString *> *origSounds = [literal syllables:input compoundWords:&origProtectedMask];
        if (origSounds.count != original.length) origProtectedMask = 0;
    }
    auto breaksProtectedCompound = [&](NSString *cand) -> bool {
        if (!origProtectedMask || !original || cand.length != original.length) return false;
        for (NSUInteger ci = 0; ci < original.length; ++ci) {
            if (((origProtectedMask >> ci) & 1ULL) && [cand characterAtIndex:ci] != [original characterAtIndex:ci])
                return true;
        }
        return false;
    };

    struct ScoreParts { float comb, cAvg, eSc; };
    NSMutableDictionary<NSString *, NSValue *> *partMap = [NSMutableDictionary dictionaryWithCapacity:32];
    const bool v1UseEos = !net.joint && qp_native::v1EosBeta() > 0.0;
    auto putScores = [&](NSArray<NSString *> *arr, bool useEos) -> bool {
        if (!arr.count) return true;
        Floats vComb, vCAvg, vEos;
        if (!net.scoresWithParts(arr, context ?: @"", useEos, vComb, vCAvg, vEos)) return false;
        for (NSUInteger j = 0; j < arr.count; ++j) {
            ScoreParts sp{vComb[j], vCAvg[j], vEos[j]};
            partMap[arr[j]] = [NSValue valueWithBytes:&sp objCType:@encode(ScoreParts)];
        }
        return true;
    };
    auto hasScore = [&](NSString *s) -> bool { return s && partMap[s] != nil; };
    auto getScore = [&](NSString *s) -> ScoreParts {
        ScoreParts sp{-7.25f, -7.50f, -3.50f};
        if (s && partMap[s]) [partMap[s] getValue:&sp];
        return sp;
    };

    if (!putScores(words.array, v1UseEos) || cancelled()) return base;

    NSUInteger refLen = original ? original.length : 8;
    for (const auto &item : options) {
        if (hasScore(item.text) && item.source == Source::edit)
            refLen = std::min(refLen, item.text.length);
    }
    if (refLen == 8 && !paths.empty()) refLen = paths.front().second.size();
    const double minClamp = parseable ? 3 : 2;
    const NSUInteger maxScaleLen = ((!parseable || hasLongCorrected || parseOrigCost >= int(refLen) * 305) && refLen > 10) ? 12 : 8;
    const double scale = std::pow(double(std::clamp<NSUInteger>(refLen, NSUInteger(minClamp), maxScaleLen)), .80);

    const bool strongCleanLex = parseable && !hasRepeat && (key[0] != 'a' && key[0] != 'e' && key[0] != 'o') &&
                                original && parseOrigCost < int(original.length) * 295;
    const ScoreParts origSp = original ? getScore(original) : ScoreParts{-7.25f, -7.50f, -3.50f};
    const int64_t origTok1 = (original && original.length >= 1) ? net.ids[[original characterAtIndex:0]] : 1;
    const float origC1Sc = (origTok1 >= 4 && size_t(origTok1) < cutoff) ? index.rootScores[size_t(origTok1)] : -7.5f;
    const float origTwoC2GivenC1 = (original && original.length == 2) ? (2.0f * origSp.cAvg - origC1Sc) : -12.0f;
    const ScoreParts rawSp = (rawOrig && hasScore(rawOrig)) ? getScore(rawOrig) : origSp;
    const double prior = double(origSp.comb);
    const double phonPrior = (original && prior < -5.20 && !strongCleanLex && rawOrig && hasScore(rawOrig) &&
                              double(rawSp.comb) < -5.90)
                                 ? std::min(prior, 0.65 * prior + 0.35 * double(rawSp.comb))
                                 : prior;

    const bool originalMixed = !parseable && hasVowel && original && index.matches(original, key, true);
    const float origMixedComp = originalMixed ? index.mixedCompressionBonus(original, key) : 0.0f;

    // recordCand skips the incumbent. If the spelling search independently
    // found the same repair, compare both sides with their keyboard evidence.
    double repairEvidenceAtHead = 0.0;
    if (!context.length && !parseable && first.corrected && original.length == 2) {
        for (const auto &item : options) {
            if (item.source == Source::edit && [item.text isEqual:original])
                repairEvidenceAtHead = std::max(repairEvidenceAtHead, item.evidence);
        }
    }

    struct MergedCand {
        NSString *text;
        Source bestSource;
        double bestBaseGain;
        double bestEvidence;
        double bestGuard;
        double basePriorUsed;
        bool isPhon;
        uint8_t srcMask;
        uint8_t editMask;
        int bestLexCost;
        float bestSylRatio;
        float bestQwertyBonus;
        float mixedCompDelta;
        ScoreParts sp;
    };
    std::vector<MergedCand> merged;
    merged.reserve(32);

    double preBeamTop = -INFINITY, bestEditScore = -INFINITY;
    Source preBeamSource = Source::direct;

    auto recordCand = [&](NSString *s, ScoreParts sp, double evidence, Source kind, bool isPhon,
                          uint8_t subBit, uint8_t eBit, int lCost, float sylRat, float qBonus = 0.0f) {
        if (!s || (original && [s isEqual:original])) return;
        if (wholeShortMixed && original && !hasRepeat && !(kind == Source::edit && isPhon) &&
            !(hasVowel && hasDigraph && s.length < original.length)) {
            if (s.length != original.length) return;
            if (kind == Source::beam) evidence -= 1.35;
        }
        if (parseable && !hasRepeat && original && (eBit & (1u << unsigned(EditKind::omit))) &&
            s.length > original.length &&
            parseOrigCost < (original.length == 2 ? 1150 : int(original.length) * 360)) {
            return;
        }
        if (!parseable && hasStrongEditKind && bestEditScore >= -5.20 && kind == Source::beam && s.length > refLen) {
            evidence -= 0.65;
        }
        float compDelta = 0.0f;
        if (!parseable && hasVowel && (kind == Source::direct || kind == Source::beam) && index.matches(s, key, true)) {
            compDelta = index.mixedCompressionBonus(s, key) - origMixedComp;
            evidence += 0.50 * double(compDelta);
            if (!context.length && s.length == 2) {
                evidence += 1.05 * std::clamp(double(sp.eSc) + 2.65, -1.0, 0.8);
            }
            if (first.corrected && original && s.length == original.length + 1 && kind == Source::beam) {
                evidence += 1.25;
            }
        }
        const bool brokeCompound = parseable && !hasRepeat && breaksProtectedCompound(s);
        const bool fluentTwoClean = parseable && !isPhon && !hasRepeat && !context.length && original &&
                                    original.length == 2 &&
                                    (double(origSp.comb) >= -5.15 || double(origTwoC2GivenC1) >= -7.70);
        const double basePrior = (parseable && isPhon && !brokeCompound) ? phonPrior : prior;
        const double guard = (brokeCompound ? (isPhon ? 0.40 : 0.85) : 0.0) + (strongCleanLex && isPhon ? 0.18 : 0.0) +
                             (fluentTwoClean ? 1.35 : 0.0);
        const double gain = (double(sp.comb) - basePrior) * scale + evidence - guard;
        if (gain > preBeamTop) { preBeamTop = gain; preBeamSource = kind; }

        for (auto &mc : merged) {
            if ([mc.text isEqual:s]) {
                mc.srcMask |= subBit;
                mc.editMask |= eBit;
                mc.isPhon = mc.isPhon || isPhon;
                if (lCost < mc.bestLexCost) mc.bestLexCost = lCost;
                if (sylRat > mc.bestSylRatio) mc.bestSylRatio = sylRat;
                if (qBonus > mc.bestQwertyBonus) mc.bestQwertyBonus = qBonus;
                if (std::abs(compDelta) > std::abs(mc.mixedCompDelta)) mc.mixedCompDelta = compDelta;
                if (gain > mc.bestBaseGain) {
                    mc.bestBaseGain = gain;
                    mc.bestSource = kind;
                    mc.bestEvidence = evidence;
                    mc.bestGuard = guard;
                    mc.basePriorUsed = basePrior;
                }
                return;
            }
        }
        merged.push_back({s, kind, gain, evidence, guard, basePrior, isPhon, subBit, eBit, lCost, sylRat, qBonus, compDelta, sp});
    };

    for (const auto &item : options) {
        if (!hasScore(item.text)) continue;
        const ScoreParts sp = getScore(item.text);
        if (item.source == Source::edit && double(sp.comb) > bestEditScore) bestEditScore = double(sp.comb);
        if (item.source != Source::edit || double(sp.comb) >= -7.5) {
            recordCand(item.text, sp, item.evidence, item.source, item.isPhon,
                       item.subSrcBit, item.editBit, item.lexCost, item.fullSylRatio, item.qwertyBonus);
        }
    }

    const bool skipBeam = hasStrongEditKind && preBeamSource == Source::edit &&
                          ((bestEditScore >= -4.8 && preBeamTop >= 3.0) || (bestEditScore >= -5.65 && preBeamTop >= 4.5));
    if (!paths.empty() && !skipBeam && !cancelled()) {
        std::unique_ptr<SearchState> transient;
        auto &state = cache ? *cache : transient;
        if (!state) state = std::make_unique<SearchState>();
        const double beamBase = hasStrongEditKind ? 0.65 : 0.85;
        const size_t purePathsCap = hasStrongEditKind ? 1 : paths.size();
        std::vector<Path> purePaths(paths.begin(), paths.begin() + purePathsCap);
        struct BeamCand { NSString *word; float avg; double cost; float sylRat; };
        std::vector<BeamCand> beamCands;
        float bestBeamAvg = float(bestEditScore);
        std::vector<float> pathRatios(purePaths.size(), 0.0f);
        for (size_t pi = 0; pi < purePaths.size(); ++pi)
            pathRatios[pi] = pathFullSylRatio(purePaths[pi].second);
        state->runIndexed(purePaths, index, net, context ?: @"", [&](NSString *s, double score, double cost, size_t pi) {
            const float fsc = float(score);
            if (fsc > bestBeamAvg) bestBeamAvg = fsc;
            beamCands.push_back({s, fsc, cost, pathRatios[pi]});
        });
        if (cancelled()) return base;
        if (v1UseEos && !beamCands.empty()) {
            NSMutableOrderedSet<NSString *> *novelBeam = [NSMutableOrderedSet orderedSetWithCapacity:18];
            const float eosFloor = std::isfinite(bestBeamAvg) ? (bestBeamAvg - 2.10f) : -1e9f;
            for (const auto &bc : beamCands) {
                if (bc.avg >= eosFloor && !hasScore(bc.word)) {
                    [novelBeam addObject:bc.word];
                    if (novelBeam.count >= 18) break;
                }
            }
            if (novelBeam.count) putScores(novelBeam.array, true);
        }
        for (const auto &bc : beamCands) {
            ScoreParts sp = hasScore(bc.word) ? getScore(bc.word) : ScoreParts{bc.avg, bc.avg, -2.5f};
            recordCand(bc.word, sp, .55 * bc.cost + beamBase, Source::beam, false, 16, 0, INT_MAX, bc.sylRat);
        }
    }

    if (merged.empty()) return base;

    auto computeThresh = [&](NSString *cand, Source candSrc, float candComb) -> double {
        double thresh = wholeShortMixed ? 2.40 : 2.0;
        if (context.length > 0 && parseable && !hasRepeat) {
            thresh += (original && original.length > 10) ? 2.80 : 1.55;
        } else if (!context.length && parseable && !hasRepeat && !first.corrected &&
                   original && original.length > 10 && !hasLongCorrected) {
            thresh += 1.20;
        }
        if (!hasAny1EditProposal && (candSrc == Source::direct || candSrc == Source::beam) &&
            cand && (!original || cand.length == original.length)) {
            if (leadingAbbrevMixed && candComb >= -4.25f) thresh = 1.35;
            else if (stitchedPureMixed && candComb >= -4.05f) thresh = 1.48;
        }
        return thresh;
    };

    double topNetMargin = -INFINITY;
    bool keepRepair = false;
    NSString *winner = nil;
    Source winnerSource = Source::direct;
    const bool hasPairs = (localModel && localModel.pairs != nil);
    float origBiAvg = -7.5f, origBiWorst = -10.5f;
    std::vector<float> mcBiAvg(merged.size(), -7.5f), mcBiWorst(merged.size(), -10.5f);
    if (hasPairs) {
        qp_readings::Transitions trans(localModel.pairs);
        if (original) trans.scoreWord(original, ctxLast, origBiAvg, origBiWorst);
        for (size_t i = 0; i < merged.size(); ++i)
            trans.scoreWord(merged[i].text, ctxLast, mcBiAvg[i], mcBiWorst[i]);
    }

    for (size_t i = 0; i < merged.size(); ++i) {
        const auto &mc = merged[i];
        float bestOtherComb = origSp.comb;
        float bestOtherBiAvg = origBiAvg;
        float bestOtherBiWorst = origBiWorst;
        for (size_t j = 0; j < merged.size(); ++j) {
            if (j == i) continue;
            if (mc.isPhon && mc.bestQwertyBonus >= -0.10f && merged[j].isPhon && merged[j].bestQwertyBonus < -0.20f)
                continue;
            if (merged[j].sp.comb > bestOtherComb) bestOtherComb = merged[j].sp.comb;
            if (mcBiAvg[j] > bestOtherBiAvg) bestOtherBiAvg = mcBiAvg[j];
            if (mcBiWorst[j] > bestOtherBiWorst) bestOtherBiWorst = mcBiWorst[j];
        }
        const double thresh = computeThresh(mc.text, mc.bestSource, mc.sp.comb);
        const bool exactMixed = hasVowel && !parseable && index.matches(mc.text, key, true);
        const int refOrigLex = (parseOrigCost < INT_MAX) ? parseOrigCost : int(mc.text.length) * 340;
        const float lexAdv = (mc.bestLexCost < INT_MAX)
                                 ? std::clamp(float(refOrigLex - mc.bestLexCost) / 500.0f, -3.0f, 3.0f)
                                 : 0.0f;

        float feat[qp_variant_mlp::kInDim];
        feat[0]  = std::clamp(float((double(mc.sp.comb) - mc.basePriorUsed) * scale * 0.25), -4.0f, 4.0f);
        feat[1]  = std::clamp((mc.sp.cAvg - origSp.cAvg) * 0.40f, -4.0f, 4.0f);
        feat[2]  = std::clamp((mc.sp.eSc - origSp.eSc) * 0.35f, -4.0f, 4.0f);
        feat[3]  = std::clamp((mc.sp.eSc + 2.2f) * 0.40f, -4.0f, 4.0f);
        feat[4]  = std::clamp((mc.sp.comb + 5.0f) * 0.35f, -4.0f, 4.0f);
        feat[5]  = std::clamp((origSp.comb + 5.5f) * 0.35f, -4.0f, 4.0f);
        feat[6]  = std::clamp((rawSp.comb - origSp.comb) * 0.50f, -4.0f, 4.0f);
        feat[7]  = std::clamp((mc.sp.comb - bestOtherComb) * 0.40f, -4.0f, 4.0f);
        feat[8]  = std::clamp(float(mc.bestEvidence - mc.bestGuard - thresh) * 0.50f, -4.0f, 4.0f);
        feat[9]  = parseable ? 1.0f : 0.0f;
        feat[10] = original ? 1.0f : 0.0f;
        feat[11] = (mc.srcMask & 1) ? 1.0f : 0.0f;
        feat[12] = (mc.srcMask & 6) ? 1.0f : 0.0f;
        feat[13] = (mc.srcMask & 8) ? 1.0f : 0.0f;
        feat[14] = (mc.srcMask & 16) ? 1.0f : 0.0f;
        feat[15] = (__builtin_popcount(mc.srcMask) >= 2) ? 1.0f : 0.0f;
        feat[16] = (mc.editMask & 1) ? 1.0f : 0.0f;
        feat[17] = (mc.editMask & 2) ? 1.0f : 0.0f;
        feat[18] = (mc.editMask & 4) ? 1.0f : 0.0f;
        feat[19] = (mc.editMask & 24) ? 1.0f : 0.0f;
        feat[20] = (mc.editMask & 32) ? 1.0f : 0.0f;
        feat[21] = exactMixed ? 1.0f : 0.0f;
        feat[22] = mc.bestSylRatio;
        feat[23] = lexAdv;
        feat[24] = hasStrongEditKind ? 1.0f : 0.0f;
        feat[25] = std::clamp(float(int(mc.text.length) - int(refLen)), -2.0f, 2.0f) * 0.5f;
        feat[26] = (refLen <= 2 || mc.text.length <= 2 || (original && original.length <= 2)) ? 1.0f : 0.0f;
        feat[27] = first.corrected ? 1.0f : 0.0f;
        feat[28] = std::clamp(mc.bestQwertyBonus * 3.0f, -1.5f, 1.5f);
        feat[29] = std::clamp(mc.mixedCompDelta * 2.0f, -2.0f, 2.0f);
        feat[30] = hasPairs ? std::clamp((mcBiAvg[i] - bestOtherBiAvg) * 0.55f, -4.0f, 4.0f) : 0.0f;
        feat[31] = hasPairs ? std::clamp((mcBiWorst[i] - bestOtherBiWorst) * 0.35f, -4.0f, 4.0f) : 0.0f;
        feat[32] = std::clamp((float(refLen) - 4.0f) / 6.0f, -0.5f, 2.0f);
        feat[33] = (parseable && original && original.length > 0 && parseOrigCost < INT_MAX)
                       ? std::clamp((float(parseOrigCost) / float(original.length) - 275.0f) / 60.0f, -2.5f, 2.5f)
                       : 1.25f;
        feat[34] = (hasPairs && original && original.length >= 2)
                       ? std::clamp((-origBiWorst - 9.0f) * 0.25f, -2.5f, 2.5f)
                       : 0.0f;
        feat[35] = (hasPairs && original && original.length >= 2)
                       ? std::clamp((mcBiWorst[i] - origBiWorst) * 0.25f, -2.5f, 2.5f)
                       : 0.0f;
        feat[36] = (parseable && !hasRepeat && breaksProtectedCompound(mc.text)) ? 1.0f : 0.0f;
        feat[37] = (context.length > 0) ? 1.0f : ((original && original.length >= 5) ? -1.0f : 0.0f);

        const bool cleanInteriorBigrams = !context.length && parseable && !hasRepeat && !first.corrected &&
                                          original && original.length >= 3 && original.length <= 5 &&
                                          mc.editMask != 0 && hasPairs && origBiWorst >= -7.55f &&
                                          (mcBiWorst[i] - origBiWorst) < 1.65f;
        float residual = qp_variant_mlp::evalResidual(feat);
        if (first.corrected && !(exactMixed && original && mc.text.length > original.length)) {
            residual = 0.0f;
        } else if (parseable && !hasRepeat && residual > 0.0f &&
                   (mc.bestQwertyBonus < -0.20f ||
                    (mc.bestLexCost < INT_MAX && parseOrigCost < INT_MAX && mc.bestLexCost > parseOrigCost + 40) ||
                    (original && original.length <= 4 && !(mc.editMask & 1)) ||
                    cleanInteriorBigrams)) {
            residual = 0.0f;
        }
        const double extraCleanGuard = cleanInteriorBigrams ? 0.95 : 0.0;
        const double netMargin = (mc.bestBaseGain - thresh - extraCleanGuard) + double(residual);
        if (netMargin > topNetMargin) {
            topNetMargin = netMargin;
            winner = mc.text;
            winnerSource = mc.bestSource;
            // Preserve fluent, longer mixed spellings. If both readings match
            // the same abbreviation, that match alone cannot break the tie.
            const bool expansion = exactMixed && mc.bestSource == Source::direct &&
                                   mc.text.length > original.length && mc.sp.comb > origSp.comb;
            const double sharedBonus = originalMixed && exactMixed ? std::max(0.f, residual) : 0.0;
            keepRepair = repairEvidenceAtHead > 0 && !expansion &&
                         netMargin - sharedBonus < repairEvidenceAtHead;
        }
    }

    // Keep the challenger selectable even when it cannot displace the repair.
    if (topNetMargin >= 0.0)
        return promote(base, input.length, winner, winnerSource, keepRepair ? 1 : 0);
    if (first.corrected && winner && topNetMargin >= -0.75)
        return promote(base, input.length, winner, winnerSource, 1);
    return base;
}
} // namespace qp_variant
