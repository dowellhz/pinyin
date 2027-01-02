#pragma once
#include "VariantSearch.hpp"
#include <climits>

// Keyboard QWERTY geometry priors and 1..2-edit phonetic/typo candidate proposal.
namespace qp_variant {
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

    // On 11..16-char parseable sentences, 10+ clean compound chars dilute a single broken syllable's cost below 285/char.
    // Probe whether Viterbi fell back to an unusual non-grammatical single-character fragment; if none, exit immediately.
    uint64_t longBrokenLetterMask = 0;
    if (parseable && !(allowRepeatBypass && hasRepeat) && origChars > 10 && origChars <= 16 && n <= 48 &&
        origCost <= int(origChars) * (hasLongCorrected ? 265 : 285)) {
        if (origCost <= int(origChars) * 235) return {};
        uint64_t compMask = 0;
        NSArray<NSString *> *syls = [literal syllables:@(key.c_str()) compoundWords:&compMask];
        NSString *exactSent = (syls.count == origChars && compMask != ((1ULL << origChars) - 1ULL))
                                  ? [literal exactChinese:@(key.c_str())]
                                  : nil;
        if (exactSent.length == origChars) {
            static NSString *const kCommonFuncChars =
                @"的了在是把给和比就都也还又去来要能会说看想让被从到对跟向往着过吗呢吧啊嘛我你他她它这那有没不很更最再先才只真好大小多少上下里外前后个位次点些";
            std::array<size_t, 17> sylOff{};
            for (NSUInteger si = 0; si < origChars; ++si) sylOff[si + 1] = sylOff[si] + syls[si].length;
            for (NSUInteger si = 0; si < origChars; ++si) {
                if ((compMask >> si) & 1ULL) continue;
                NSString *chStr = [exactSent substringWithRange:NSMakeRange(si, 1)];
                if ([kCommonFuncChars containsString:chStr]) continue;
                const size_t mLo = sylOff[si > 0 ? (si - 1) : 0];
                const size_t mHi = std::min<size_t>(63, sylOff[std::min<NSUInteger>(origChars, si + 2)]);
                for (size_t k = mLo; k < mHi; ++k) longBrokenLetterMask |= (1ULL << k);
            }
        }
        if (!longBrokenLetterMask) return {};
    } else if (parseable && !(allowRepeatBypass && hasRepeat) && origChars > 10 &&
               origCost <= int(origChars) * (hasLongCorrected ? 265 : 285)) {
        return {};
    }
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

    uint64_t unprotLetterMask = longBrokenLetterMask;
    if (!unprotLetterMask && phoneticOnly && !attestedTwoWhole && origChars >= 3 && origChars <= 10 && n <= 26) {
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
} // namespace qp_variant
