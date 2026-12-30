#pragma once

#include <stdint.h>
#include <string.h>

// QPS1 is mapped read-only. The two sorted tables map a syllable to its
// slot within an initial, then an initials key to a range of ranked words.
// A word stores up to four 6-bit slots and an 8-bit score, highest first.
// For two characters, bits 16..23 hold a separate full-spelling score.
typedef struct {
    uint32_t key, value;
} ShortKey;

typedef struct {
    uint32_t reading;
    uint16_t text[4];
} ShortWord;

typedef struct {
    const ShortKey *sounds, *groups;
    const ShortWord *words;
    uint32_t soundCount, groupCount, wordCount;
} ShortIndex;

static ShortIndex shortIndex(const void *bytes, size_t size) {
    ShortIndex db = {0};
    if (size < 16 || memcmp(bytes, "QPS1", 4) || (uintptr_t)bytes % 4) return db;
    const uint32_t *header = bytes;
    uint32_t sounds = header[1], groups = header[2], words = header[3];
    if (!sounds || sounds > 26*63 || !groups || groups > words || words > 1000000 ||
        size != 16 + sizeof(ShortKey)*(sounds + groups) + sizeof(ShortWord)*words) return db;
    db.soundCount = sounds;
    db.groupCount = groups;
    db.wordCount = words;
    db.sounds = (const ShortKey *)(header + 4);
    db.groups = db.sounds + sounds;
    db.words = (const ShortWord *)(db.groups + groups);
    return db;
}

static const ShortKey *shortFind(const ShortKey *table, uint32_t count, uint32_t key) {
    uint32_t lo = 0, hi = count;
    while (lo < hi) {
        uint32_t mid = lo + (hi - lo)/2;
        if (table[mid].key < key) lo = mid+1;
        else hi = mid;
    }
    return lo < count && table[lo].key == key ? table + lo : NULL;
}

enum { ShortLimit = 16 };
typedef struct {
    const ShortWord *items[ShortLimit];
    uint8_t scores[ShortLimit];
    int count;
} ShortList;

static uint32_t shortGroup(const ShortIndex *db, uint32_t initials, const ShortWord **words) {
    const ShortKey *group = shortFind(db->groups, db->groupCount, initials);
    if (!group) return 0;
    uint32_t end = group+1 == db->groups+db->groupCount ? db->wordCount : group[1].value;
    if (end > db->wordCount || group->value >= end || end-group->value > 4096) return 0;
    *words = db->words + group->value;
    return end - group->value;
}

static int shortValidText(const ShortWord *word, int length) {
    int j = 0;
    while (j < length && word->text[j] >= 0x4e00 && word->text[j] <= 0x9fff) ++j;
    if (j != length) return 0;
    while (j < 4 && !word->text[j]) ++j;
    return j == 4;
}

static void shortMatches(const ShortIndex *db, ShortList *out, uint32_t initials,
                         int length, uint32_t mask, uint32_t slots) {
    const ShortWord *words = NULL;
    uint32_t count = shortGroup(db, initials, &words);
    int exact = length == 2 && mask == 0xfff;
    for (uint32_t i = 0; i < count; ++i) {
        const ShortWord *word = words + i;
        if ((word->reading & mask) != slots) continue;
        uint8_t score = word->reading >> (exact ? 16 : 24);
        if (out->count == ShortLimit && score <= out->scores[ShortLimit-1]) {
            if (exact) continue;
            break;
        }
        if (!shortValidText(word, length)) continue;
        int pos = 0;
        while (pos < out->count && out->scores[pos] >= score) ++pos;
        if (out->count < ShortLimit) ++out->count;
        memmove(out->items + pos+1, out->items + pos, (out->count-pos-1)*sizeof(word));
        memmove(out->scores + pos+1, out->scores + pos, out->count-pos-1);
        out->items[pos] = word;
        out->scores[pos] = score;
    }
}

// Enumerate input splits, never dictionary spellings. A one-letter segment
// is a wildcard within its initial. Longer segments must be exact syllables.
// For full pinyin, ends specifies the decoder's known syllable boundaries,
// including the final one. Never generate alternative abbreviations here.
static void shortWalk(const ShortIndex *db, ShortList *out, const char *key, int n,
                      int depth, uint32_t ends, uint32_t initials, uint32_t mask, uint32_t slots) {
    if (depth >= 4 || n > 6*(4-depth)) return;
    initials = (initials << 5) | (key[0] - 'a' + 1);
    uint32_t code = 0;
    for (int len = 1; len <= n && len <= 6; ++len) {
        code = (code << 5) | (key[len-1] - 'a' + 1);
        if (ends && len != __builtin_ctz(ends)) continue;
        uint32_t nextMask = mask, nextSlots = slots;
        if (ends || len > 1) {
            const ShortKey *s = shortFind(db->sounds, db->soundCount, code);
            if (!s || !s->value || s->value > 63) continue;
            nextMask |= 63u << (depth*6);
            nextSlots |= s->value << (depth*6);
        }
        if (len < n) {
            shortWalk(db, out, key+len, n-len, depth+1, (ends >> len) & ~1u,
                      initials, nextMask, nextSlots);
        } else if (depth) {
            shortMatches(db, out, initials, depth+1, nextMask, nextSlots);
        }
    }
}

// Enumerate alternative exact full-syllable splits (no 1-letter wildcards),
// skipping the primary segmentation bitmask already queried via shortWalk.
static inline void shortWalkFull(const ShortIndex *db, ShortList *out, const char *key, int n,
                          int depth, int pos, uint32_t skipEnds, uint32_t curEnds,
                          uint32_t initials, uint32_t mask, uint32_t slots) {
    if (depth >= 4 || n > 6*(4-depth)) return;
    initials = (initials << 5) | (key[0] - 'a' + 1);
    uint32_t code = 0;
    for (int len = 1; len <= n && len <= 6; ++len) {
        code = (code << 5) | (key[len-1] - 'a' + 1);
        const ShortKey *s = shortFind(db->sounds, db->soundCount, code);
        if (!s || !s->value || s->value > 63) continue;
        uint32_t nextEnds = curEnds | (1u << (pos + len));
        uint32_t nextMask = mask | (63u << (depth*6));
        uint32_t nextSlots = slots | (s->value << (depth*6));
        if (len < n) {
            shortWalkFull(db, out, key+len, n-len, depth+1, pos+len, skipEnds, nextEnds,
                          initials, nextMask, nextSlots);
        } else if (depth && nextEnds != skipEnds) {
            shortMatches(db, out, initials, depth+1, nextMask, nextSlots);
        }
    }
}
