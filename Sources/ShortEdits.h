#pragma once

#include "ShortWords.h"

// Use the same keyboard geometry in both the word and syllable searches.
static const char *const adjacent[] = {
    "qwsz", "vghn", "xdfv", "serfcx", "wrsd", "drtgvc", "ftyhbv", "gyujnb",
    "uojk", "huikmn", "jiolm", "kop", "njk", "bhjm", "ipkl", "ol", "wa",
    "etdf", "awedxz", "ryfg", "yihj", "cfgb", "qeas", "zsdc", "tugh", "asx"
};

// QPS1 encodes a..z as 1..26, five bits per letter, last letter first
// from the low end. A stored syllable uses at most six letters. A typed
// syllable with a repeated letter can use seven, so it needs 64 bits.
static inline int shortLength(uint32_t code) {
    return code ? (32 - __builtin_clz(code) + 4) / 5 : 0;
}

// Zero means no eligible edit. Penalties use the same log scale as QPS1.
// Strip the common suffix, then require the entire remaining prefix to
// agree after exactly one edit. The shift is at most 30 bits.
static inline int shortPenalty(uint64_t typed, int n, uint32_t expected, int m) {
    uint64_t diff = typed ^ expected;
    if (!diff || m < n-1 || m > n+1) return 0;
    int suffix = __builtin_ctzll(diff) / 5;
    int shift = 5 * suffix;
    uint64_t x = typed >> shift, y = (uint64_t)expected >> shift;
    if (n == m) {
        if ((x >> 5) == (y >> 5)) {
            int a = x & 31, b = y & 31;
            return a && a <= 26 && b && b <= 26 && strchr(adjacent[a-1], 'a'+b-1) ? 5 : 0;
        }
        return (x >> 10) == (y >> 10) && (x & 31) == ((y >> 5) & 31) &&
               (y & 31) == ((x >> 5) & 31) ? 1 : 0;
    }
    uint64_t longer = n > m ? x : y, rest = n > m ? y : x;
    if ((longer >> 5) != rest) return 0;
    unsigned extra = longer & 31;
    uint64_t original = n > m ? typed : expected;
    if (suffix && ((original >> (shift-5)) & 31) == extra) return 1;
    // Only medial h in sh/ch/zh and final g in ang/eng/ing qualify.
    const unsigned base = 'a'-1;
    if (extra+base == 'h' && suffix &&
        (rest+base == 's' || rest+base == 'c' || rest+base == 'z')) return 1;
    if (extra+base == 'g' && !suffix && (rest & 31)+base == 'n') {
        unsigned prev = ((rest >> 5) & 31)+base;
        if (prev == 'a' || prev == 'e' || prev == 'i') return 1;
    }
    // Supply a missing key. Do not discard a different typed letter,
    // which can itself be the initial of the next word.
    return n < m ? 7 : 0;
}

enum { ShortRepairs = 4 };
typedef struct {
    const ShortWord *items[ShortRepairs];
    int scores[ShortRepairs];
    int count;
} ShortChoices;

// An exact group lookup checks both syllables. Keep a small, unique
// shortlist even when several splits or readings give the same text.
static void shortOffer(const ShortIndex *db, const ShortKey *left, const ShortKey *right,
                       int penalty, ShortChoices *out) {
    if (!left || !right || !left->key || !right->key || !left->value || !right->value ||
        left->value > 63 || right->value > 63) return;
    uint32_t initials = ((left->key >> ((shortLength(left->key)-1)*5)) << 5) |
                         (right->key >> ((shortLength(right->key)-1)*5));
    ShortList pair = {0};
    shortMatches(db, &pair, initials, 2, 0xfff, left->value | (right->value << 6));
    for (int i = 0; i < pair.count && i < 3; ++i) {
        int score = pair.scores[i] - penalty;
        if (score < 96 || (out->count == ShortRepairs && score <= out->scores[ShortRepairs-1])) break;
        const ShortWord *w = pair.items[i];
        int j = 0;
        while (j < out->count && memcmp(w->text, out->items[j]->text, 2*sizeof(uint16_t))) ++j;
        if (j < out->count && out->scores[j] >= score) continue;
        if (j == out->count) {
            if (j == ShortRepairs) --j;
            else ++out->count;
        }
        while (j && out->scores[j-1] < score) {
            out->scores[j] = out->scores[j-1];
            out->items[j] = out->items[j-1];
            --j;
        }
        out->scores[j] = score;
        out->items[j] = w;
    }
}

static void shortSide(const ShortIndex *db, const ShortKey *fixed, int first,
                      uint64_t value, int len, ShortChoices *out) {
    if (!fixed) return;
    for (uint32_t i = 0; i < db->soundCount; ++i) {
        const ShortKey *s = db->sounds+i;
        int n = shortLength(s->key);
        if (n < 1 || n > 6) continue;
        int penalty = shortPenalty(value, len, s->key, n);
        if (penalty) shortOffer(db, first ? fixed : s, first ? s : fixed, penalty, out);
    }
}

// A single edit leaves at least one syllable intact, except when two
// letters trade places across the boundary. Handle that swap separately.
static void shortRepairs(const ShortIndex *db, const char *key, int n, ShortChoices *out) {
    if (!db->words || n < 4 || n > 13 || db->soundCount > 512) return;
    uint64_t a = 0;
    for (int i = 1; i < n && i <= 7; ++i) {
        a = (a << 5) | (key[i-1]-'a'+1);
        if (n-i > 7) continue;
        uint64_t b = 0;
        for (int j = i; j < n; ++j) b = (b << 5) | (key[j]-'a'+1);
        if (i <= 6) shortSide(db, shortFind(db->sounds, db->soundCount, (uint32_t)a), 1, b, n-i, out);
        if (n-i <= 6) shortSide(db, shortFind(db->sounds, db->soundCount, (uint32_t)b), 0, a, i, out);
        if (i > 6 || n-i > 6 || key[i] == key[i-1]) continue;
        int shift = 5*(n-i-1);
        uint32_t diff = (uint32_t)((a & 31) ^ (b >> shift));
        const ShortKey *left = shortFind(db->sounds, db->soundCount, (uint32_t)a ^ diff);
        if (left) shortOffer(db, left, shortFind(db->sounds, db->soundCount,
                                                (uint32_t)b ^ (diff << shift)), 1, out);
    }
}
