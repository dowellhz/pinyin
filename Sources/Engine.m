#import "Engine.h"
#import "English.h"
#import "QPCharUtils.h"
#import "ShortEdits.h"
#include <math.h>

NSArray<Candidate *> *QPCandidatesForDisplay(NSArray<Candidate *> *ranked, NSUInteger inputLength) {
    Candidate *first = ranked.firstObject;
    if (ranked.count < 2 || first.consumed != inputLength || first.text.length < 5 ||
        first.customWord || first.personalName || !QPStringIsHan(first.text, 0))
        return ranked;

    // Show the best sentence once. Make its own opening words and character
    // easy to accept, then offer other readings of the start of the input.
    // Only move real decoder cuts. In particular, never infer a pinyin offset
    // from a character count or split an apostrophe-delimited syllable here.
    NSMutableArray<Candidate *> *prefixes = [NSMutableArray arrayWithCapacity:PageSize - 1];
    for (int pass = 0; pass < 2 && prefixes.count < PageSize - 1; ++pass) {
        for (Candidate *item in ranked) {
            if (!item.consumed || item.consumed >= inputLength) continue;
            if ([first.text hasPrefix:item.text] != (pass == 0)) continue;
            [prefixes addObject:item];
            if (prefixes.count == PageSize - 1) break;
        }
    }
    if (!prefixes.count) return ranked;
    NSMutableArray<Candidate *> *result = [ranked mutableCopy];
    [result removeObjectsInArray:prefixes];
    [result insertObjects:prefixes atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(1, prefixes.count)]];
    return result;
}

static inline BOOL isHanPoolText(NSString *s) {
    return QPStringIsHan(s, 12);
}

NSArray<NSString *> *QPCompleteCandidates(Engine *engine, NSString *input,
                                          NSArray<Candidate *> *items, NSUInteger limit) {
    NSMutableOrderedSet<NSString *> *unique = [NSMutableOrderedSet orderedSet];
    for (Candidate *c in items) {
        if (c.consumed == input.length && !c.personalName && isHanPoolText(c.text))
            [unique addObject:c.text];
        if (unique.count >= limit) break;
    }
    if (unique.count < limit && items.firstObject.consumed == input.length &&
        items.firstObject.sentencePrefixLength) {
        for (NSString *s in [engine sentenceAlternatives:input]) {
            if (isHanPoolText(s)) [unique addObject:s];
            if (unique.count >= limit) break;
        }
    }
    return unique.array;
}

// See Tools/lexicon.py. Both macOS architectures are little-endian.
// Unaligned fields are read from packed records in the mapped file.
typedef struct __attribute__((packed)) {
    uint8_t keySize, textSize;
    uint16_t cost;
    uint64_t breaks;
    char data[];
} Row;

typedef struct {
    uint32_t start, end;
    uint64_t required;
} Matches;

typedef struct {
    int costs[MaxInput+1];
    int prev[MaxInput+1];
    const Row *best[MaxInput+1];
    Matches heads[MaxInput+1];
    Matches tail;
} Path;

static NSDictionary *smallJSON(NSString *path) {
    NSData *data=[NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (!data.length || data.length>65536) return nil;
    id obj=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
}

// Use the same no-context scores before and after the neural worker warms up.
// The cache contains the competing readings, without a winner or target flag.
static NSDictionary<NSString *,NSString *> *nameReadings(NSString *resources) {
    if (!resources.length) return nil;
    static NSMutableDictionary<NSString *, id> *sCache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sCache = [NSMutableDictionary dictionary]; });
    @synchronized(sCache) {
        id cached = sCache[resources];
        if (cached) return cached == NSNull.null ? nil : cached;
    }
    NSDictionary *file=smallJSON([resources stringByAppendingPathComponent:@"name-scores.json"]);
    if (![file[@"format"] isEqual:@"qingpin-name-v1"]) return nil;
    NSDictionary *meta=smallJSON([resources stringByAppendingPathComponent:@"Smart/model.json"]);
    NSString *graph=meta[@"graph"];
    NSDictionary *groups=file[@"readings"];
    if (![graph isKindOfClass:NSString.class] || graph.length!=64 || ![graph isEqual:file[@"graph"]] ||
        ![groups isKindOfClass:NSDictionary.class] || groups.count>64) return nil;
    NSMutableDictionary *winners=[NSMutableDictionary dictionary];
    NSCharacterSet *invalid=[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz"].invertedSet;
    for (NSString *key in groups) {
        NSDictionary *scores=groups[key];
        if (key.length<4 || key.length>24 || [key rangeOfCharacterFromSet:invalid].location!=NSNotFound ||
            ![scores isKindOfClass:NSDictionary.class] || scores.count<2 || scores.count>32) return nil;
        NSString *winner=nil;
        double best=-INFINITY, next=-INFINITY;
        for (NSString *word in scores) {
            NSNumber *score=scores[word];
            if (word.length<2 || word.length>4 || ![score isKindOfClass:NSNumber.class] ||
                !isfinite(score.doubleValue)) return nil;
            for (NSUInteger i=0; i<word.length; ++i) {
                unichar ch=[word characterAtIndex:i];
                if (ch<0x4e00 || ch>0x9fff) return nil;
            }
            if (score.doubleValue>best) {
                next=best;
                best=score.doubleValue;
                winner=word;
            } else next=MAX(next,score.doubleValue);
        }
        if (winner && best-next>=.25) winners[key]=winner;
    }
    NSDictionary *frozen = [winners copy];
    @synchronized(sCache) {
        sCache[resources] = frozen ?: NSNull.null;
    }
    return frozen;
}

static inline const Row *rowAt(const uint8_t *bytes, size_t fileLen, const uint32_t *offsets, uint32_t index) {
    size_t pos = offsets[index];
    if (__builtin_expect(pos + sizeof(Row) > fileLen, 0)) return NULL;
    const Row *r = (const Row *)(bytes + pos);
    if (__builtin_expect(pos + sizeof(Row) + r->keySize + r->textSize > fileLen, 0)) return NULL;
    return r;
}

// Narrow a sorted interval by one letter in pure inlined C (zero objc_msgSend in tight binary search).
static inline uint32_t lowerAt(const uint8_t *bytes, size_t fileLen, const uint32_t *offsets,
                               uint32_t lo, uint32_t hi, int depth, int ch) {
    while (lo < hi) {
        uint32_t mid = lo + ((hi - lo) >> 1);
        const Row *r = rowAt(bytes, fileLen, offsets, mid);
        if (__builtin_expect(!r, 0)) return hi;
        int c = depth < r->keySize ? (unsigned char)r->data[depth] : 0;
        if (c < ch) lo = mid + 1;
        else hi = mid;
    }
    return lo;
}

#if TARGET_OS_IOS || defined(QP_ENABLE_T9)
#include "T9SyllablePrior.h"
typedef struct {
    char py[8];
    char t9[8];
    uint8_t len;
    uint8_t initial;
    uint8_t slot;
    int16_t priorId;
} T9Sound;
#endif

@implementation Engine {
    English *_english;
    NSDictionary<NSString *,NSArray<NSString *> *> *_extra;
    NSDictionary<NSString *,NSNumber *> *_extraTies;
    NSDictionary<NSString *,NSString *> *_nameReadings;
    NSData *_file;
    NSData *_shortFile;
#if TARGET_OS_OSX
    NSData *_strokeFile;
#endif
    ShortIndex _short;
#if TARGET_OS_IOS || defined(QP_ENABLE_T9)
    T9Sound _t9Sounds[512];
    int _t9SoundCount;
#endif
    const uint8_t *_bytes;
    size_t _fileLen;
    const uint32_t *_offsets;
    uint32_t _count;
    uint32_t _alphaBounds[27];
    uint32_t _alphaExactEnd[26];
    uint32_t _digraphBounds[26][27];
    uint32_t _abbrBounds[27];
}

- (instancetype)initWithPath:(NSString *)path {
    if (!(self = [super init])) return nil;
    _file = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedAlways error:nil];
    _bytes = _file.bytes;
    _fileLen = _file.length;
    if (_fileLen < 8 || memcmp(_bytes, "QPY1", 4)) return nil;
    memcpy(&_count, _bytes + 4, 4);
    if (!_count || _count > (_fileLen-8)/4) return nil;
    _offsets = (const uint32_t *)(_bytes + 8);

    // Precompute O(1) 1st-letter and 2nd-letter prefix buckets (~3 KiB total) to skip top binary search levels.
    uint32_t a0 = lowerAt(_bytes, _fileLen, _offsets, 0, _count, 0, 'a');
    _alphaBounds[0] = a0;
    for (int c0 = 0; c0 < 26; ++c0) {
        uint32_t hi0 = lowerAt(_bytes, _fileLen, _offsets, _alphaBounds[c0], _count, 0, 'a' + c0 + 1);
        _alphaBounds[c0 + 1] = hi0;
        uint32_t exactEnd = lowerAt(_bytes, _fileLen, _offsets, _alphaBounds[c0], hi0, 1, 1);
        _alphaExactEnd[c0] = exactEnd;
        uint32_t d0 = lowerAt(_bytes, _fileLen, _offsets, exactEnd, hi0, 1, 'a');
        _digraphBounds[c0][0] = d0;
        for (int c1 = 0; c1 < 26; ++c1) {
            _digraphBounds[c0][c1 + 1] = lowerAt(_bytes, _fileLen, _offsets, _digraphBounds[c0][c1], hi0, 1, 'a' + c1 + 1);
        }
    }
    uint32_t tildeLo = lowerAt(_bytes, _fileLen, _offsets, _alphaBounds[26], _count, 0, '~');
    uint32_t tildeHi = lowerAt(_bytes, _fileLen, _offsets, tildeLo, _count, 0, '~' + 1);
    uint32_t tildeAfterExact = lowerAt(_bytes, _fileLen, _offsets, tildeLo, tildeHi, 1, 'a');
    _abbrBounds[0] = tildeAfterExact;
    for (int c0 = 0; c0 < 26; ++c0) {
        _abbrBounds[c0 + 1] = lowerAt(_bytes, _fileLen, _offsets, _abbrBounds[c0], tildeHi, 1, 'a' + c0 + 1);
    }

    NSString *resources = path.stringByDeletingLastPathComponent;
    _nameReadings=nameReadings(resources);
    _shortFile = [NSData dataWithContentsOfFile:[resources stringByAppendingPathComponent:@"short.qps"]
                                       options:NSDataReadingMappedAlways error:nil];
    _short = shortIndex(_shortFile.bytes, _shortFile.length);
#if TARGET_OS_OSX
    _strokeFile = [NSData dataWithContentsOfFile:[resources stringByAppendingPathComponent:@"strokes.qps"]
                                         options:NSDataReadingMappedAlways error:nil];
#endif
#if TARGET_OS_IOS || defined(QP_ENABLE_T9)
    _t9SoundCount = 0;
    for (uint32_t si = 0; si < _short.soundCount && _t9SoundCount < 512; ++si) {
        uint32_t code = _short.sounds[si].key;
        uint32_t slot = _short.sounds[si].value;
        if (!code || !slot || slot > 63) continue;
        char rev[8];
        int slen = 0;
        while (code && slen < 7) {
            uint32_t v = code & 31u;
            if (v < 1 || v > 26) { slen = 0; break; }
            rev[slen++] = (char)('a' + v - 1);
            code >>= 5;
        }
        if (!slen || code) continue;
        T9Sound *ts = &_t9Sounds[_t9SoundCount++];
        ts->len = (uint8_t)slen;
        ts->slot = (uint8_t)slot;
        for (int k = 0; k < slen; ++k) {
            char ch = rev[slen - 1 - k];
            ts->py[k] = ch;
            static const char kDigitMap[26] = {
                '2','2','2', '3','3','3', '4','4','4',
                '5','5','5', '6','6','6', '7','7','7','7',
                '8','8','8', '9','9','9','9'
            };
            ts->t9[k] = kDigitMap[ch - 'a'];
        }
        ts->py[slen] = 0;
        ts->t9[slen] = 0;
        ts->initial = (uint8_t)(ts->py[0] - 'a' + 1);
        ts->priorId = (int16_t)t9PriorIdForSyllable(ts->py);
    }
    // Sort _t9Sounds longest-syllable-first so t9ShortWalkSeq explores fewer-syllable whole words (e.g. tang+ka) before 2+2+2 splits!
    for (int i = 1; i < _t9SoundCount; ++i) {
        T9Sound keyS = _t9Sounds[i];
        int j = i - 1;
        while (j >= 0 && _t9Sounds[j].len < keyS.len) {
            _t9Sounds[j + 1] = _t9Sounds[j];
            --j;
        }
        _t9Sounds[j + 1] = keyS;
    }
#endif
    return self;
}

- (const Row *)row:(uint32_t)index {
    return rowAt(_bytes, _fileLen, _offsets, index);
}

static NSString *word(const Row *row) {
    return [[NSString alloc] initWithBytes:row->data+row->keySize
                                  length:row->textSize encoding:NSUTF8StringEncoding];
}

static Candidate *append(NSMutableArray<Candidate *> *list, NSString *text, NSUInteger used) {
    if (!text.length) return nil;
    for (Candidate *c in list) {
        if ([c.text isEqualToString:text]) return nil;
    }
    Candidate *c = [Candidate new];
    c.text = text;
    c.consumed = used;
    [list addObject:c];
    return c;
}

- (void)collect:(Matches)range used:(int)used into:(NSMutableArray<Candidate *> *)out limit:(NSUInteger)limit {
    if (range.start >= range.end || out.count >= limit) return;
    if (range.end - range.start + out.count <= 16) {
        for (uint32_t i = range.start; i < range.end && out.count < limit; i++) {
            const Row *r = rowAt(_bytes, _fileLen, _offsets, i);
            if (r && (r->breaks & range.required) == range.required) append(out, word(r), used);
        }
        return;
    }
    NSMutableSet<NSString *> *seen = [NSMutableSet setWithCapacity:MIN(limit, (NSUInteger)(out.count + (range.end - range.start)))];
    for (Candidate *c in out) [seen addObject:c.text];
    for (uint32_t i = range.start; i < range.end && out.count < limit; i++) {
        const Row *r = rowAt(_bytes, _fileLen, _offsets, i);
        if (!r || (r->breaks & range.required) != range.required) continue;
        NSString *t = word(r);
        if (!t.length || [seen containsObject:t]) continue;
        [seen addObject:t];
        Candidate *c = [Candidate new];
        c.text = t;
        c.consumed = used;
        [out addObject:c];
    }
}

static NSString *shortText(const ShortWord *word) {
    NSUInteger length = word->text[3] ? 4 : (word->text[2] ? 3 : 2);
    return [NSString stringWithCharacters:word->text length:length];
}

static Candidate *insertShortWord(NSMutableArray<Candidate *> *out, const ShortWord *word,
                                  int used, NSUInteger position) {
    Candidate *item = append(out, shortText(word), used);
    if (item && position < out.count-1) {
        [out removeLastObject];
        [out insertObject:item atIndex:position];
    }
    return item;
}

// The short index uses 16 steps per natural log unit.
// The main dictionary uses 2000 - 135 - 100*log(1+weight) for a pair.
// Keep a direct word with at least the same minimum dictionary support.
enum { PairLogFloor = 7, PairFloor = PairLogFloor * 16,
       DirectPairCost = 2000 - 135 - PairLogFloor * 100 };

// Return the score of the chosen literal pair for comparison with repairs.
static int rankHomophones(NSMutableArray<Candidate *> *out, const ShortList *list,
                          const Row *direct, int cost) {
    if (!list->count || !out.count) return 0;
    NSString *preferred = shortText(list->items[0]);
    Candidate *first = out.firstObject;
    if ([preferred isEqual:first.text]) return list->scores[0];
    int j = 1;
    while (j < list->count && ![shortText(list->items[j]) isEqual:first.text]) ++j;
    if (j < list->count) {
        // Keep split readings available for contextual ranking. Between
        // two indexed whole words require a quarter log unit of evidence.
        if (!direct || list->scores[0] < list->scores[j] + 4) return list->scores[j];
    } else if (cost < (direct ? DirectPairCost : 950) || list->scores[0] < PairFloor) {
        // Missing from the short list does not imply a bad reading.
        // Override only a weak decoding with a well-attested pair.
        return 0;
    }
    for (NSUInteger i = 1; i < out.count; ++i) {
        Candidate *match = out[i];
        if (![match.text isEqual:preferred]) continue;
        // An insertion can complete a split but must not defeat an
        // existing direct word solely because the index covered it,
        // unless the direct word is weak and unindexed while short.qps is strong.
        if (direct && match.shortFullWord) {
            if (j < list->count || cost < 960 || list->scores[0] < 146)
                return j < list->count ? list->scores[j] : 0;
        }
        [out removeObjectAtIndex:i];
        // The preferred word can also have been produced as two
        // single characters. Its first character is no longer fixed.
        match.sentencePrefixLength = 0;
        [out insertObject:match atIndex:0];
        return list->scores[0];
    }
    return 0;
}

// An exact shortcut may also be a common abbreviation. Only let a strong
// reading of the same length displace a protected two- or three-Han word.
static BOOL keepShortcut(const Row *direct, NSString *first, const ShortList *list) {
    if (!direct || (direct->cost >= 450 && direct->textSize < 9)) return NO;
    NSUInteger length = first.length;
    if ((length != 2 && length != 3) || direct->cost < (length == 2 ? 300 : 450) ||
        list->scores[0] < 140 || !list->items[0]->text[length-1] || list->items[0]->text[length]) return YES;
    for (int j = 0; j < list->count; ++j)
        if ([shortText(list->items[j]) isEqual:first])
            return list->scores[0] < list->scores[j] + 12;
    return NO;
}

static inline BOOL hasAmbiguousSyllableSpan(const char *s, int len) {
    for (int i = 1; i < len; ++i) {
        char c = s[i];
        if (c != 'a' && c != 'e' && c != 'o') continue;
        char p = s[i - 1];
        if (p == 'n' || p == 'g' || p == 'r' ||
            p == 'a' || p == 'e' || p == 'i' || p == 'o' || p == 'u' || p == 'v')
            return YES;
    }
    return NO;
}

- (int)shortWords:(NSMutableArray<Candidate *> *)out key:(const char *)key length:(int)n
              path:(const Path *)path ends:(uint64_t)ends {
    if (!_short.words || n < 2 || n > (ends ? 24 : 19)) return 0;
    NSUInteger length = out.firstObject.text.length;
    if (ends && (!length || length > 5 || __builtin_popcountll(ends) != (int)length)) return 0;
    const Row *direct = path->prev[n] ? NULL : path->best[n];
    ShortList found = {0};
    if (!ends || (length >= 2 && length <= 4))
        shortWalk(&_short, &found, key, n, 0, (uint32_t)ends, 0, 0, 0);
    if (ends) {
        // A word may be missing in the compact lexicon. Keep it selectable
        // when a user goes from mixed to full spelling.
        // Keep the existing three-word budget for neural homophone scoring.
        for (int i = 0; i < MIN(3, found.count); ++i) {
            Candidate *added = insertShortWord(out, found.items[i], n, i+1);
            added.shortFullWord = YES;
#if TARGET_OS_OSX
            if (length == 2 && !added) {
                NSString *word = shortText(found.items[i]);
                NSUInteger slot = [out.firstObject.text isEqual:shortText(found.items[0])] ? i : i+1;
                if (!slot) continue;
                for (NSUInteger j = slot+1; j < out.count; ++j) {
                    Candidate *existing = out[j];
                    if (![existing.text isEqual:word] || existing.consumed != (NSUInteger)n) continue;
                    [out removeObjectAtIndex:j];
                    [out insertObject:existing atIndex:slot];
                    break;
                }
            }
#endif
        }
        int literal = length == 2 ? rankHomophones(out, &found, direct, path->costs[n]) : 0;
        // When the compact lexicon over-splits an interior vowel syllable
        // (e.g. fu+qi+an for fu+qian, xiu+xi+an+zhuang for xiu+xian+zhuang),
        // check exact full-syllable whole words in short.qps across alternate boundaries.
        if (!direct && length >= 2 && length <= 5 && n >= 4 && n <= 20 &&
            hasAmbiguousSyllableSpan(key, n)) {
            ShortList alt = {0};
            shortWalkFull(&_short, &alt, key, n, 0, 0, (uint32_t)ends, 0, 0, 0, 0);
            int altCap = (length == 2) ? 1 : 2;
            for (int i = 0; i < MIN(altCap, alt.count); ++i) {
                if (length == 2 && alt.scores[i] < PairFloor + 6) break;
                Candidate *ins = insertShortWord(out, alt.items[i], n, MIN((NSUInteger)(i + 1), out.count));
                if (ins) ins.shortFullWord = YES;
            }
            if (alt.count && alt.scores[0] >= PairFloor) {
                NSString *altTop = shortText(alt.items[0]);
                BOOL crossCutSameLen = (length == 2 && altTop.length == 2 && path->costs[n] >= 910 && alt.scores[0] >= 136);
                if (altTop.length >= 2 && (altTop.length < length || crossCutSameLen) &&
                    (alt.scores[0] >= 128 || path->costs[n] >= (int)altTop.length * 290)) {
                    for (NSUInteger i = 1; i < out.count; ++i) {
                        if ([out[i].text isEqual:altTop] && out[i].consumed == (NSUInteger)n) {
                            Candidate *w = out[i];
                            [out removeObjectAtIndex:i];
                            w.sentencePrefixLength = 0;
                            [out insertObject:w atIndex:0];
                            if (altTop.length == 2) literal = MAX(literal, (int)alt.scores[0]);
                            break;
                        }
                    }
                }
            }
        }
        // A final nasal can also begin the next word (ren + g vs reng).
        // A longer reading can fill free space after a single syllable.
        // Never push an exact character off the first page to make room.
        if (length < 4 && n > (int)length && n <= 19) {
            ShortList mixed = {0};
            shortWalk(&_short, &mixed, key, n, 0, 0, 0, 0, 0);
            int minimum = direct ? 153 : 128;
            for (int i = 0; i < mixed.count && mixed.scores[i] >= minimum; ++i) {
                if (!mixed.items[i]->text[length]) continue;
                Candidate *alternative = insertShortWord(out, mixed.items[i], n, length == 1 ? PageSize : 3);
                if (!alternative) continue;
                // Its additional syllables do not belong in a comparison
                // between exact homophones of the original spelling.
                alternative.composedInitials = YES;
                break;
            }
        }
        return literal;
    }
    if (!found.count) return 0;
    // Preserve strong shortcuts and keep the previous choice on the first page.
    BOOL keep = keepShortcut(direct, out.firstObject.text, &found);
    NSMutableArray<Candidate *> *top = [NSMutableArray arrayWithCapacity:PageSize];
    if (keep && out.count) [top addObject:out.firstObject];
    for (int i = 0; i < found.count && top.count < PageSize; ++i) {
        append(top, shortText(found.items[i]), n);
        if (!i && !keep && out.count && ![out.firstObject.text isEqual:top.firstObject.text])
            [top addObject:out.firstObject];
    }
    for (Candidate *c in top) {
        for (NSUInteger j = 0; j < out.count; ++j) {
            if ([out[j].text isEqual:c.text]) {
                [out removeObjectAtIndex:j];
                break;
            }
        }
    }
    [out insertObjects:top atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, top.count)]];
    return 0;
}

// Add all dictionary edges starting at one position. The second pass can
// also consume abbreviations. Full spellings always get the first pass.
- (void)extend:(Path *)path from:(int)start key:(const char *)key length:(int)n
        breaks:(uint64_t)breaks abbreviated:(BOOL)shortKey {
    const uint8_t *bytes = _bytes;
    const size_t fileLen = _fileLen;
    const uint32_t *offsets = _offsets;
    uint32_t lo = 0, hi = _count;
    uint64_t required = 0;
    int firstCh = (unsigned char)key[start];
    for (int end = start+1; end <= n && lo < hi; ++end) {
        int offset = end-start-1;
        int depth = offset + (shortKey ? 1 : 0);
        if (offset && (breaks & (1ULL << (end-1)))) {
            // Short keys don't have an explicit syllable boundary mask.
            if (shortKey) break;
            required |= 1ULL << offset;
        }
        int ch = (unsigned char)key[end-1];
        uint32_t next;
        if (offset == 0 && ch >= 'a' && ch <= 'z') {
            int c0 = ch - 'a';
            if (shortKey) {
                lo = _abbrBounds[c0];
                hi = _abbrBounds[c0 + 1];
                next = lowerAt(bytes, fileLen, offsets, lo, hi, 2, 1);
            } else {
                lo = _alphaBounds[c0];
                hi = _alphaBounds[c0 + 1];
                next = _alphaExactEnd[c0];
            }
        } else if (!shortKey && offset == 1 && firstCh >= 'a' && firstCh <= 'z' && ch >= 'a' && ch <= 'z') {
            int c0 = firstCh - 'a', c1 = ch - 'a';
            lo = _digraphBounds[c0][c1];
            hi = _digraphBounds[c0][c1 + 1];
            next = lowerAt(bytes, fileLen, offsets, lo, hi, 2, 1);
        } else {
            lo = lowerAt(bytes, fileLen, offsets, lo, hi, depth, ch);
            hi = lowerAt(bytes, fileLen, offsets, lo, hi, depth, ch+1);
            next = lowerAt(bytes, fileLen, offsets, lo, hi, depth+1, 1);
        }
        Matches range = {lo, next, required};
        if (!start && !shortKey) path->heads[end] = range;
        // Single-letter predictions are only meaningful at the end.
        if (!shortKey || offset || end == n) {
            for (uint32_t i = lo; i < next; ++i) {
                const Row *r = rowAt(bytes, fileLen, offsets, i);
                if (!r || (r->breaks & required) != required) continue;
                int cost = path->costs[start] + r->cost;
                if (shortKey) cost += offset ? 1300 : 2400;
                if (!path->best[end] || cost < path->costs[end]) {
                    path->best[end] = r;
                    path->costs[end] = cost;
                    path->prev[end] = start;
                    if (end == n) path->tail = range;
                }
                break;
            }
        }
        lo = next;
    }
}

static NSString *sentence(const Path *path, int end) {
    NSMutableString *result = [NSMutableString string];
    for (int i = end; i; i = path->prev[i]) {
        NSString *part = word(path->best[i]);
        if (!part) return nil;
        [result insertString:part atIndex:0];
    }
    return result;
}

- (void)decode:(Path *)path key:(const char *)key length:(int)n breaks:(uint64_t)breaks {
    for (int start = 0; start < n; ++start) {
        if (start && !path->best[start]) continue;
        [self extend:path from:start key:key length:n breaks:breaks abbreviated:NO];
    }
}

- (int)fullPathCost:(const char *)key length:(int)n {
    if (n <= 0 || n > MaxInput) return INT_MAX;
    Path path = {0};
    [self decode:&path key:key length:n breaks:0];
    return path.best[n] ? path.costs[n] : INT_MAX;
}

- (int)twoCharDirectCosts:(NSString *)input into:(NSMutableDictionary<NSString *, NSNumber *> *)outCosts {
    char key[MaxInput + 1] = {0};
    int rawEnd[MaxInput + 1] = {0};
    uint64_t breaks = 0;
    int n = parse(input, key, rawEnd, &breaks);
    if (n < 2 || n > 14 || breaks) return INT_MAX;
    Path path = {0};
    [self decode:&path key:key length:n breaks:0];
    if (!path.best[n]) return INT_MAX;
    if (outCosts) {
        Matches range = path.heads[n];
        uint32_t lim = MIN(range.end, range.start + 32);
        for (uint32_t i = range.start; i < lim; ++i) {
            const Row *r = [self row:i];
            if (!r || r->textSize != 6 || __builtin_popcountll(r->breaks) != 1) continue;
            NSString *w = word(r);
            if (w.length == 2) {
                NSNumber *cur = outCosts[w];
                if (!cur || (int)r->cost < cur.intValue) outCosts[w] = @(r->cost);
            }
        }
        if (_short.words) {
            uint64_t cuts = boundaries(&path, n);
            if (__builtin_popcountll(cuts) == 3) {
                ShortList found = {0};
                shortWalk(&_short, &found, key, n, 0, (uint32_t)(cuts & ~1ULL), 0, 0, 0);
                for (int i = 0; i < found.count; ++i) {
                    NSString *sw = shortText(found.items[i]);
                    if (sw.length != 2) continue;
                    int scCost = MAX(200, 1665 - (found.scores[i] * 100) / 16);
                    NSNumber *cur = outCosts[sw];
                    if (!cur || scCost < cur.intValue) outCosts[sw] = @(scCost);
                }
            }
        }
    }
    return path.costs[n];
}

- (void)twoCharShortExactScores:(NSString *)input into:(NSMutableDictionary<NSString *, NSNumber *> *)outScores {
    if (!outScores || !_short.words) return;
    char key[MaxInput + 1] = {0};
    int rawEnd[MaxInput + 1] = {0};
    uint64_t breaks = 0;
    int n = parse(input, key, rawEnd, &breaks);
    if (n < 2 || n > 14 || breaks) return;
    Path path = {0};
    [self decode:&path key:key length:n breaks:0];
    if (!path.best[n]) return;
    uint64_t cuts = boundaries(&path, n);
    if (__builtin_popcountll(cuts) != 3) return;
    ShortList found = {0};
    shortWalk(&_short, &found, key, n, 0, (uint32_t)(cuts & ~1ULL), 0, 0, 0);
    for (int i = 0; i < found.count; ++i) {
        NSString *sw = shortText(found.items[i]);
        if (sw.length == 2) outScores[sw] = @(found.scores[i]);
    }
}

static uint64_t boundaries(const Path *path, int n) {
    uint64_t cuts = 1ULL << n;
    for (int end = n; end; end = path->prev[end])
        cuts |= (path->best[end]->breaks | 1ULL) << path->prev[end];
    return cuts;
}

static int parse(NSString *input, char *key, int *rawEnd, uint64_t *breaks) {
    if (input.length > MaxInput) return 0;
    int n = 0;
    for (NSUInteger i = 0; i < input.length; ++i) {
        unichar ch = [input characterAtIndex:i];
        if (ch >= 'a' && ch <= 'z') key[n++] = (char)ch;
        else if (ch == '\'' && n) *breaks |= 1ULL << n;
        else return 0;
        rawEnd[n] = i+1;
    }
    return n;
}

#include "EngineLattice.inc"

- (NSArray<Candidate *> *)characters:(NSString *)syllable {
    if (!syllable.length || syllable.length > 6) return @[];
    const char *key = syllable.UTF8String;
    int n = (int)syllable.length;
    Path path = {0};
    [self extend:&path from:0 key:key length:n breaks:0 abbreviated:NO];
    Matches range = path.heads[n];
    NSMutableArray *out = [NSMutableArray array];
    for (uint32_t i = range.start; i < range.end; ++i) {
        const Row *r = [self row:i];
        if (r && !r->breaks && r->textSize == 3) append(out, word(r), n);
    }
    return out;
}

// Each edit replaces a complete initial or the end of a final. Validate
// against the decoded syllables, so a rule can't span two unrelated sounds.
typedef struct { const char *from, *to; BOOL initial; } Rule;
typedef struct { int at; const Rule *rule; } Edit;
typedef struct {
    int score, edits;
    BOOL single, wholeWord;
    NSString *__strong text;
    uint32_t homophoneIndex;
} Suggestion;

// Only elevate a repair over a fragmented reading. A literal whole word,
// including a single syllable or an exact abbreviation, keeps precedence.
static BOOL weakReading(const Path *path, int n, int repairCost) {
    if (!path->prev[n] || repairCost>1050 || path->costs[n]<repairCost+210) return NO;
    for (int i=n; i; i=path->prev[i]) {
        const Row *r=path->best[i];
        if (r->data[0]=='~' || (r->breaks && r->cost<700)) return NO;
    }
    return YES;
}

static const Rule rules[] = {
    {"sh","s",YES}, {"s","sh",YES}, {"zh","z",YES}, {"z","zh",YES},
    {"ch","c",YES}, {"c","ch",YES},
    {"eng","en",NO}, {"en","eng",NO}, {"ing","in",NO}, {"in","ing",NO},
    {"ang","an",NO}, {"an","ang",NO},
    {"ign","ing",NO}, {"agn","ang",NO}, {"egn","eng",NO}, {"ogn","ong",NO}
};

- (void)tryEdits:(Edit *)edits count:(int)count key:(const char *)key length:(int)n
          breaks:(uint64_t)breaks best:(Suggestion *)best {
    char changed[MaxInput+1] = {0};
    uint64_t required = 0, forbidden = 0, edited = 0;
    int end = 0;
    for (int i = 0, e = 0; i < n;) {
        if (end >= MaxInput) return;
        if (breaks & (1ULL << i)) required |= 1ULL << end;
        if (e == count || i != edits[e].at) {
            changed[end++] = key[i++];
            continue;
        }
        const Rule *r = edits[e++].rule;
        int before = (int)strlen(r->from), after = (int)strlen(r->to);
        if (end + after > MaxInput) return;
        for (int j = 1; j < before; ++j)
            if (breaks & (1ULL << (i+j))) return;
        required |= 1ULL << (r->initial ? end : end+after);
        for (int j = 1; j < after; ++j) forbidden |= 1ULL << (end+j);
        edited |= 1ULL << end;
        memcpy(changed+end,r->to,after);
        end += after;
        i += before;
    }
    Path path = {0};
    [self decode:&path key:changed length:end breaks:required];
    if (!path.best[end]) return;
    uint64_t cuts = boundaries(&path,end);
    if ((cuts & required) != required || (cuts & forbidden)) return;
    BOOL single = path.prev[end] == 0 && !path.best[end]->breaks;
    // In a sentence each change needs support from a dictionary phrase.
    // This rejects arbitrary concatenations of unrelated single characters.
    for (int i = end; !single && i; i = path.prev[i]) {
        int start = path.prev[i];
        if (!path.best[i]->breaks && (edited & ((1ULL << i)-(1ULL << start)))) return;
    }
    int score = path.costs[end] + 180*count;
    if (score >= best->score) return;
    best->score = score;
    best->edits = count;
    best->single = single;
    best->wholeWord = !single && path.prev[end] == 0;
    best->text = sentence(&path,end);
    best->homophoneIndex = path.tail.start;
}

// Unified deduplication and consumed-length handling for repair candidates.
// Replaces an existing matching candidate only when the repair consumes an
// extra trailing key (nasal g or repeated letter) or promotes an existing repair.
static BOOL insertRepair(NSMutableArray<Candidate *> *out, Candidate *choice, NSUInteger slot,
                         BOOL replaceTrailing, BOOL replaceCorrected) {
    for (NSUInteger i = 0; i < out.count; ++i) {
        Candidate *item = out[i];
        if (![item.text isEqual:choice.text]) continue;
        if (item == out.firstObject && item.consumed == choice.consumed) return NO;
        BOOL canReplace = (replaceTrailing && item.consumed + 1 == choice.consumed) ||
                          (replaceCorrected && item.corrected);
        if (!canReplace) return NO;
        [out removeObjectAtIndex:i];
        break;
    }
    choice.corrected = YES;
    [out insertObject:choice atIndex:MIN(slot, out.count)];
    return YES;
}

// A repair still has homophones. Offer one close alternative on the first
// page, without replacing a literal choice or duplicating a prefix.
static void addRepairReading(NSMutableArray<Candidate *> *out, NSString *text, int used) {
    Candidate *alt=append(out,text,used);
    alt.corrected=YES;
    if (alt && out.count>PageSize) {
        [out removeLastObject];
        [out insertObject:alt atIndex:PageSize-1];
    }
}

- (void)addHomophone:(uint32_t)index used:(int)used into:(NSMutableArray<Candidate *> *)out {
    if (index+1>=_count) return;
    const Row *a=[self row:index], *b=[self row:index+1];
    if (!a || !b || a->keySize!=b->keySize || b->cost>a->cost+80 ||
        a->breaks!=b->breaks || memcmp(a->data,b->data,a->keySize)) return;
    addRepairReading(out,word(b),used);
}

// Compare leading repairs with the same prior as unedited words. Treat a
// familiar sound confusion as more plausible than a keyboard slip. Both
// costs use sixteenths of a natural log unit. Return YES to retain the
// literal. Otherwise the repair may receive a better-supported reading.
enum { PhoneticPenalty = 12, KeyboardPenalty = 64 };
static BOOL preferLiteral(const ShortIndex *db, int score, int penalty, const Row *repair,
                          Candidate *choice, NSArray<Candidate *> *out) {
    if (!db->words || !repair || repair->textSize != 6 || repair->keySize > 12 ||
        repair->keySize < 2 || repair->breaks >= (1u << repair->keySize) ||
        __builtin_popcountll(repair->breaks) != 1) return NO;
    ShortList list = {0};
    shortWalk(db, &list, repair->data, repair->keySize, 0,
              repair->breaks | (1u << repair->keySize), 0, 0, 0);
    if (!list.count) return NO;
    if (score >= PairFloor && score + penalty >= list.scores[0]) return YES;
    // Change the reading only when both are indexed and one dominates.
    // The caller keeps the original reading selectable on the same page.
    if (list.scores[0] >= PairFloor && list.count >= 2 && list.scores[0] >= list.scores[1]+32) {
        NSString *top = shortText(list.items[0]);
        if ([top isEqual:choice.text]) return NO;
        for (Candidate *item in out) if ([top isEqual:item.text]) return NO;
        for (int i = 1; i < list.count; ++i) {
            if ([shortText(list.items[i]) isEqual:choice.text]) {
                choice.text = top;
                break;
            }
        }
    }
    return NO;
}

- (void)addCorrection:(NSMutableArray<Candidate *> *)out key:(const char *)key length:(int)n
               breaks:(uint64_t)breaks used:(int)used exact:(const Path *)path literal:(int)literal {
    // Bounded work even on incomplete or very long input. No expanded
    // dictionary and no recursive correction of predicted abbreviations.
    if (n < 2 || n > 32) return;
    Edit options[12];
    int count = 0;
    for (int i = 0; i < n && count < 12; ++i) {
        for (const Rule *r = rules; r < rules + sizeof(rules)/sizeof(*rules); ++r) {
            if (*r->from != key[i] || strncmp(key+i,r->from,strlen(r->from))) continue;
            if (r->initial && !key[i+strlen(r->from)]) continue;
            options[count++] = (Edit){i,r};
            break;
        }
    }
    Suggestion best = {.score = INT_MAX};
    for (int i = 0; i < count; ++i)
        [self tryEdits:&options[i] count:1 key:key length:n breaks:breaks best:&best];
    int budget = 12;
    for (int i = 0; i < count && budget; ++i) {
        for (int j = i+1; j < count && budget; ++j) {
            if (options[i].at + (int)strlen(options[i].rule->from) > options[j].at) continue;
            Edit pair[] = {options[i], options[j]};
            [self tryEdits:pair count:2 key:key length:n breaks:breaks best:&best];
            --budget;
        }
    }
    if (!best.text.length) return;
    if (!best.single && path->best[n] && best.score > path->costs[n]+375) return;
    Candidate *choice = [Candidate new];
    choice.text = best.text;
    choice.consumed = used;
    NSUInteger slot = 0;
    // Promote only a complete phrase with a clear cost advantage over a weak
    // full spelling. Keep exact common words, abbreviations and single sounds.
    BOOL abbreviation = path->best[n] && !path->prev[n] && path->best[n]->data[0] == '~';
    BOOL promote = !abbreviation && best.wholeWord &&
                   (weakReading(path,n,best.score) ||
                    (best.score<1000 && path->costs[n]>=950 && best.score+275<=path->costs[n]));
    if (!breaks && (promote || (!path->best[n] && best.wholeWord)) &&
        preferLiteral(&_short, literal, PhoneticPenalty * MAX(1, best.edits), [self row:best.homophoneIndex], choice, out))
        promote = NO;
    if (path->best[n] && !promote) {
        slot = !best.single && best.score <= path->costs[n]+100 ? 1 : PageSize-1;
        while (slot > 1 && (slot > out.count || out[slot-1].consumed != (NSUInteger)used)) --slot;
    }
    // A terminal nasal repair (e.g. pian + g) can already exist as a
    // partial prefix. Selecting the repaired word must consume the extra g.
    BOOL trailingG = best.wholeWord && key[n-1] == 'g' && !breaks;
    if (!insertRepair(out, choice, slot, trailingG, NO)) return;
    if (![choice.text isEqual:best.text]) addRepairReading(out,best.text,used);
    else if (best.wholeWord && slot<=1)
        [self addHomophone:best.homophoneIndex used:used into:out];
}

- (NSString *)exactChinese:(NSString *)input {
    char key[MaxInput+1] = {0};
    int rawEnd[MaxInput+1] = {0};
    uint64_t breaks = 0;
    int n = parse(input,key,rawEnd,&breaks);
    if (!n) return nil;
    Path path = {0};
    [self decode:&path key:key length:n breaks:breaks];
    return path.best[n] ? sentence(&path,n) : nil;
}

// Lower bound in the mapped table, shared by repair and name lookups.
- (uint32_t)firstIndex:(const char *)key length:(int)n {
    const uint8_t *bytes = _bytes;
    const size_t fileLen = _fileLen;
    const uint32_t *offsets = _offsets;
    uint32_t lo = 0, hi = _count;
    int skip = 0;
    if (n >= 1 && key[0] >= 'a' && key[0] <= 'z') {
        int c0 = key[0] - 'a';
        if (n == 1) return _alphaBounds[c0];
        if (key[1] >= 'a' && key[1] <= 'z') {
            int c1 = key[1] - 'a';
            lo = _digraphBounds[c0][c1];
            hi = _digraphBounds[c0][c1 + 1];
            skip = 2;
        } else {
            lo = _alphaBounds[c0];
            hi = _alphaBounds[c0 + 1];
            skip = 1;
        }
    }
    while (lo < hi) {
        uint32_t mid = lo + ((hi - lo) >> 1);
        const Row *r = rowAt(bytes, fileLen, offsets, mid);
        if (__builtin_expect(!r, 0)) return _count;
        int cmpLen = MIN(n, (int)r->keySize) - skip;
        int order = cmpLen > 0 ? memcmp(r->data + skip, key + skip, (size_t)cmpLen) : 0;
        if (order < 0 || (!order && r->keySize < n)) lo = mid + 1;
        else hi = mid;
    }
    return lo;
}

- (const Row *)frequentWord:(const char *)key length:(int)n {
    if (n >= 2 && key[0] >= 'a' && key[0] <= 'z' && key[1] >= 'a' && key[1] <= 'z') {
        uint32_t lo0 = _digraphBounds[key[0] - 'a'][key[1] - 'a'];
        uint32_t hi0 = _digraphBounds[key[0] - 'a'][key[1] - 'a' + 1];
        if (lo0 == hi0) return NULL;
    }
    uint32_t lo = [self firstIndex:key length:n];
    if (lo >= _count) return NULL;
    const Row *r = rowAt(_bytes, _fileLen, _offsets, lo);
    return r && r->keySize == n && r->breaks && r->cost <= 850 && !memcmp(r->data, key, n) ? r : NULL;
}

- (void)typingCorrection:(NSMutableArray<Candidate *> *)out key:(const char *)key
                  length:(int)n path:(const Path *)path full:(BOOL)full literal:(int)literal {
    if (n<4 || n>22 || (full && path->costs[n]<(path->prev[n] ? 850 : 700))) return;
    int best=INT_MAX, bestStart=0, bestEnd=0, budget=1400;
    const Row *winner=NULL;
    // Include short exact fragments on either side of the corrected word.
    for (int start=0; start<=n-4 && budget>0; ++start) {
        if (start && (!path->best[start] || path->costs[start]>=1500)) continue;
        for (int end=n; end>=start+4 && budget>0; --end) {
            if (end<n && start) break;
            Path suffix={0};
            if (end<n) {
                [self decode:&suffix key:key+end length:n-end breaks:0];
                if (!suffix.best[n-end] || suffix.costs[n-end]>=1500) continue;
            }
            int base=path->costs[start]+suffix.costs[n-end];
            if (base+350>=best) continue;
            int len=end-start;
            const char *part=key+start;
            char variant[MaxInput+1];
            for (int i=0; i<=len && budget>0; ++i) {
                memcpy(variant,part,i);
                for (int op=0; op<4 && budget>0; ++op) {
                    if ((op<3 && i==len) || (op==0 && i+1>=len)) continue;
                    int size=len+(op==3)-(op==1);
                    const char *options=op==3 ? "aeiouvnghrzywbcdfjklmpqstx" :
                                        op==2 ? adjacent[part[i]-'a'] : ".";
                    if (op==0) {
                        if (part[i]==part[i+1]) continue;
                        memcpy(variant+i,part+i,len-i);
                        variant[i]=part[i+1]; variant[i+1]=part[i];
                    } else if (op==1) memcpy(variant+i,part+i+1,len-i-1);
                    else if (op==2) memcpy(variant+i+1,part+i+1,len-i-1);
                    else memcpy(variant+i+1,part+i,len-i);
                    for (; *options && budget>0; ++options) {
                        if (op>=2) variant[i]=*options;
                        --budget;
                        const Row *r=[self frequentWord:variant length:size];
                        if (!r) continue;
                        int cost=base+r->cost+(op==0 ? 170 : op==1 && i && part[i]==part[i-1] ? 190 : 300);
                        if (cost<best) { best=cost; winner=r; bestStart=start; bestEnd=end; }
                    }
                }
            }
        }
    }
    if (!winner || (full && best>path->costs[n]+120)) return;
    NSString *prefix=sentence(path,bestStart);
    NSString *suffix=bestEnd<n ? [self exactChinese:@(key+bestEnd)] : @"";
    NSString *text=[NSString stringWithFormat:@"%@%@%@",prefix,word(winner),suffix];
    Candidate *choice=[Candidate new];
    choice.text=text;
    choice.consumed=n;
    BOOL whole=!bestStart && bestEnd==n;
    BOOL promote=whole && (full ? weakReading(path,n,best) :
                  best<925 && (!path->best[n] || path->prev[n] || path->costs[n]>=2200));
    if (whole && (promote || !out.count) &&
        preferLiteral(&_short, literal, KeyboardPenalty, winner, choice, out)) promote = NO;
    // Keep a good literal or abbreviation, and any strong phonetic fix.
    NSUInteger slot=promote && out.count && ![self frequentWord:key length:n] ? 0 : 1;
    if (!insertRepair(out, choice, slot, NO, NO)) return;
    if (![choice.text isEqual:text]) addRepairReading(out,text,n);
    else if (whole) [self addHomophone:[self firstIndex:winner->data length:winner->keySize] used:n into:out];
}

// A one-edit spelling can be absent from the main dictionary, or its
// best reading can already be further down the page. Only the fallback
// path of unrelated fragments may yield first place to this search.
- (void)shortAlternatives:(NSMutableArray<Candidate *> *)out key:(const char *)key length:(int)n
                     path:(const Path *)path full:(BOOL)full literal:(int)literal {
    if (!_short.words || !strpbrk(key,"aeiouv")) return;
    Candidate *first = out.firstObject;
    BOOL complete = first.consumed == (NSUInteger)n;
    BOOL correction = complete && first.corrected;
    if (!full && !correction && path->best[n] && !path->prev[n]) return;
    if ((full || correction) && out.count >= PageSize && out[PageSize-1].consumed == (NSUInteger)n) return;
    BOOL strong = full && (literal >= PairFloor || (!path->prev[n] && path->costs[n] < DirectPairCost));
    if (strong && path->costs[n] < 700) return;

    ShortChoices found = {0};
    shortRepairs(&_short,key,n,&found);
    int added = 0;
    for (int i = 0; i < found.count && added < (strong ? 1 : 2); ++i) {
        if (strong && found.scores[i] < MAX(144,literal+12)) break;
        BOOL promote = !i && !full && !correction && found.scores[i] >= PairFloor;
        if (added && (full || correction) && out.count >= PageSize &&
            out[PageSize-1].consumed == (NSUInteger)n) break;
        Candidate *choice = [Candidate new];
        choice.text = shortText(found.items[i]);
        choice.consumed = n;
        NSUInteger slot = promote ? 0 : (NSUInteger)(5+added);
        // Consume a repeated last key together with the word. Keep
        // other partial matches available for stepwise selection.
        BOOL repeat = promote && key[n-1] == key[n-2];
        if (!insertRepair(out, choice, slot, repeat, promote)) continue;
        ++added;
    }
}

// Context and name indexes live in small reserved ranges of the mapped lexicon.
- (Matches)tagged:(const char *)key length:(int)n marker:(char)marker limit:(int)limit {
    char tagged[MaxInput+1]={marker};
    memcpy(tagged+1,key,n);
    uint32_t start=[self firstIndex:tagged length:n+1], end=start;
    while (end<_count && end<start+limit) {
        const Row *r=[self row:end];
        if (!r || r->keySize!=n+1 || memcmp(r->data,tagged,n+1)) break;
        end++;
    }
    return (Matches){start,end,0};
}

- (NSString *)continuationForInput:(NSString *)input context:(NSString *)context {
    char key[MaxInput+1]={0};
    int rawEnd[MaxInput+1]={0};
    uint64_t breaks=0;
    int n=parse(input,key,rawEnd,&breaks);
    if (!context.length || !n || breaks) return nil;
    Matches matches=[self tagged:key length:n marker:'^' limit:16];
    // Longest matching context first. A row stores the complete collocation
    // and the number of characters already committed.
    for (uint32_t i=matches.end; i>matches.start; --i) {
        const Row *r=[self row:i-1];
        if (!r || !r->cost || r->cost>context.length) continue;
        NSString *text=word(r);
        if (r->cost<text.length && [context hasSuffix:[text substringToIndex:r->cost]])
            return [text substringFromIndex:r->cost];
    }
    return nil;
}

- (NSString *)placeForInput:(NSString *)input {
    char key[MaxInput+1]={0};
    int rawEnd[MaxInput+1]={0};
    uint64_t breaks=0;
    int n=parse(input,key,rawEnd,&breaks);
    if (!n || breaks) return nil;
    Matches places=[self tagged:key length:n marker:'}' limit:3];
    return places.start<places.end ? word([self row:places.start]) : nil;
}

static NSString *lookupMisreadNote(Engine *engine, const char *key, int n, NSString *targetWord) {
    if (n <= 0 || n > 62 || !targetWord.length) return nil;
    Matches m = [engine tagged:key length:n marker:'!' limit:8];
    for (uint32_t i = m.start; i < m.end; ++i) {
        NSString *entry = word([engine row:i]);
        NSRange tab = [entry rangeOfString:@"\t"];
        if (tab.location == targetWord.length && [entry hasPrefix:targetWord]) {
            return [entry substringFromIndex:tab.location + 1];
        }
    }
    return nil;
}

- (NSString *)annotatedTextForWord:(NSString *)targetWord input:(NSString *)input {
    if (!targetWord.length || targetWord.length > 16 || !input.length) return nil;
    char key[MaxInput+1] = {0};
    int n = 0;
    for (NSUInteger i = 0; i < input.length; ++i) {
        unichar ch = [input characterAtIndex:i];
        if (ch >= 'A' && ch <= 'Z') ch = (unichar)(ch - 'A' + 'a');
        if (ch >= 'a' && ch <= 'z') {
            if (n >= MaxInput) return nil;
            key[n++] = (char)ch;
        } else if (ch != '\'' && ch != ' ') {
            return nil;
        }
    }
    if (n < 2) return nil;
    NSString *direct = lookupMisreadNote(self, key, n, targetWord);
    if (direct) return direct;
    if (targetWord.length < 3) return nil;
    Path path = {0};
    [self decode:&path key:key length:n breaks:0];
    if (!path.best[n]) return nil;
    NSMutableString *spliced = nil;
    NSUInteger charEnd = targetWord.length;
    for (int end = n; end > 0; end = path.prev[end]) {
        int start = path.prev[end];
        NSString *seg = word(path.best[end]);
        if (!seg.length || seg.length > charEnd) return nil;
        NSRange segRange = NSMakeRange(charEnd - seg.length, seg.length);
        if ([[targetWord substringWithRange:segRange] isEqualToString:seg]) {
            NSString *note = lookupMisreadNote(self, key + start, end - start, seg);
            if (note.length) {
                if (!spliced) spliced = [targetWord mutableCopy];
                [spliced replaceCharactersInRange:segRange withString:note];
            }
        }
        charEnd = segRange.location;
    }
    return charEnd == 0 ? spliced : nil;
}

#if TARGET_OS_OSX
// Read the two indexes directly. A normal lookup also returns partial words,
// spelling corrections and mixed spellings unrelated to this segment.
- (NSArray<NSString *> *)segmentWordsForInitials:(NSString *)input {
    if (!input.length || input.length > 3) return @[];
    int n = (int)input.length;
    char key[4] = {0};
    uint32_t initials = 0;
    for (int i = 0; i < n; ++i) {
        unichar c = [input characterAtIndex:i];
        if (c < 'a' || c > 'z' || strchr("aeiouv", c)) return @[];
        key[i] = (char)c;
        initials = (initials << 5) | (c - 'a' + 1);
    }
    // With every initial unrestricted the mapped group is already in score order.
    const uint32_t segmentLimit = n == 2 ? 24 : 8;
    Matches m = [self tagged:key length:n marker:'~' limit:segmentLimit];
    const ShortWord *compact = NULL;
    uint32_t count = n == 1 ? 0 : shortGroup(&_short, initials, &compact);
    NSMutableOrderedSet<NSString *> *words = [NSMutableOrderedSet orderedSet];
    for (uint32_t i = 0; i < segmentLimit && words.count < segmentLimit; ++i) {
        if (m.start + i < m.end) {
            const Row *r = [self row:m.start + i];
            NSString *text = r && r->textSize == 3*n ? word(r) : nil;
            if (text.length == (NSUInteger)n && isHanPoolText(text)) [words addObject:text];
        }
        if (i < count && words.count < segmentLimit && shortValidText(compact + i, n))
            [words addObject:shortText(compact + i)];
    }
    return words.array;
}
#endif

- (NSArray<NSString *> *)pureInitialPhrasesForInput:(NSString *)input limit:(NSUInteger)limit {
    if (!limit) return @[];
    char key[MaxInput+1]={0};
    int rawEnd[MaxInput+1]={0};
    uint64_t breaks=0;
    int n=parse(input,key,rawEnd,&breaks);
    if (n<3 || n>8 || breaks || strpbrk(key,"aeiouv")) return @[];
    Matches m=[self tagged:key length:n marker:'@' limit:(int)MIN(limit, 16u)];
    if (m.start>=m.end) return @[];
    NSMutableArray<NSString *> *res=[NSMutableArray arrayWithCapacity:(NSUInteger)(m.end-m.start)];
    for (uint32_t i=m.start; i<m.end && res.count<limit; ++i) {
        const Row *r=[self row:i];
        if (!r || r->textSize!=3*n) continue;
        NSString *w=word(r);
        if (w.length==(NSUInteger)n && ![res containsObject:w]) [res addObject:w];
    }
    return res;
}

- (void)addNames:(NSMutableArray<Candidate *> *)out key:(const char *)key
          length:(int)n path:(const Path *)path {
    if (n<4 || n>24 || !path->prev[n]) return;
    uint64_t cuts=boundaries(path,n);
    NSUInteger slots=0;
    for (int i=MIN(12,n-1); i>=1 && slots<4; --i) {
        if (n-i>12 || !(cuts & (1ULL<<i))) continue;
        Matches family=[self tagged:key length:i marker:'{' limit:3];
        if (family.start==family.end) continue;
        Matches given=[self tagged:key+i length:n-i marker:'|' limit:3];
        for (uint32_t j=family.start; j<family.end && slots<4; ++j) {
            for (uint32_t k=given.start; k<given.end && slots<4; ++k) {
                NSString *surname=word([self row:j]), *name=word([self row:k]);
                if (!surname.length || !name.length) continue;
                NSString *text=[surname stringByAppendingString:name];
                if ([text isEqual:out.firstObject.text]) {
                    out.firstObject.personalName=YES;
                    ++slots;
                    continue;
                }
                Candidate *c=append(out,text,n);
                if (!c) {
                    for (Candidate *item in out)
                        if (item.consumed==(NSUInteger)n && [item.text isEqual:text]) { c=item; break; }
                    if (!c) continue;
                }
                c.personalName=YES;
                [out removeObjectIdenticalTo:c];
                // A two-character given name is stronger evidence than one
                // isolated character. Keep frequent full phrases in front.
                BOOL promote=!slots && name.length==2 && path->costs[n]>=1150 &&
                             path->heads[n].start==path->heads[n].end && out.firstObject.sentencePrefixLength;
                [out insertObject:c atIndex:MIN(promote ? 0 : slots+1,out.count)];
                ++slots;
            }
        }
    }
}

- (English *)english {
    if (!_english) _english = [English new];
    return _english;
}

// Include alternate word boundaries even when a whole abbreviation matches.
// Only inspect a bounded number of exact initials, never recurse into lookup.
- (NSArray<NSString *> *)initials:(const char *)key length:(int)n {
    Path path={0};
    [self extend:&path from:0 key:key length:n breaks:0 abbreviated:YES];
    NSMutableArray *words=[NSMutableArray array];
    for (uint32_t i=path.tail.start;i<path.tail.end && words.count<2;i++) {
        const Row *r=[self row:i];
        if (r && r->textSize==3*n) {
            NSString *text=word(r);
            if (text.length==(NSUInteger)n) [words addObject:text];
        }
    }
    return words;
}

static BOOL invalidVocabulary(NSError **error, NSString *message) {
    if (error) *error=[NSError errorWithDomain:@"QingPin.Vocabulary" code:1
                                     userInfo:@{NSLocalizedDescriptionKey:message}];
    return NO;
}

- (BOOL)loadVocabulary:(NSURL *)file error:(NSError **)error {
    NSDictionary *attr=[NSFileManager.defaultManager attributesOfItemAtPath:file.path error:error];
    if (!attr) return NO;
    if (![attr.fileType isEqual:NSFileTypeRegular] || attr.fileSize>512*1024)
        return invalidVocabulary(error,@"请选择不超过 512 KiB 的普通文本文件。");
    NSString *data=[NSString stringWithContentsOfURL:file encoding:NSUTF8StringEncoding error:error];
    if (!data) return NO;
    return [Engine parseVocabulary:data into:self error:error];
}

#if TARGET_OS_OSX
- (NSArray<NSString *> *)charactersForStrokes:(NSString *)query {
    enum { keySize = 24, stride = keySize+2, count = 20992 };
    if (!query.length || query.length > keySize*2 || _strokeFile.length != count*stride) return @[];
    static const char alphabet[] = "hspnz";
    uint8_t key[keySize] = {0};
    for (NSUInteger i=0; i<query.length; ++i) {
        unichar c = [query characterAtIndex:i];
        const char *digit = c && c < 128 ? strchr(alphabet,c) : NULL;
        if (!digit) return @[];
        key[i/2] |= (digit-alphabet+1) << ((i & 1) ? 0 : 4);
    }
    const uint8_t *data = _strokeFile.bytes;
    NSUInteger lo = 0, hi = count;
    while (lo < hi) {
        NSUInteger mid = (lo+hi)/2;
        if (memcmp(data+mid*stride,key,keySize)<0) lo = mid+1;
        else hi = mid;
    }
    NSMutableArray *matches = [NSMutableArray array];
    NSUInteger bytes = query.length/2;
    for (; lo<count && matches.count<96; ++lo) {
        const uint8_t *row = data+lo*stride;
        if (memcmp(row,key,bytes) || ((query.length & 1) && (row[bytes]&0xf0) != key[bytes])) break;
        unichar c = row[keySize] | row[keySize+1]<<8;
        if (c>=0x4e00 && c<=0x9fff) [matches addObject:[NSString stringWithCharacters:&c length:1]];
    }
    return matches;
}

- (NSString *)literalWordForSounds:(NSArray<NSString *> *)sounds {
    char key[MaxInput+1] = {0};
    int n = 0;
    uint64_t cuts = 0;
    for (NSString *sound in sounds) {
        if (!sound.length || sound.length > 6 || n + sound.length > MaxInput) return nil;
        if (n) cuts |= 1ULL << n;
        for (NSUInteger i = 0; i < sound.length; ++i) {
            unichar c = [sound characterAtIndex:i];
            if (c < 'a' || c > 'z') return nil;
            key[n++] = (char)c;
        }
    }
    if (!n) return nil;
    uint32_t start = [self firstIndex:key length:n];
    for (uint32_t i = start; i < _count && i-start < 32; ++i) {
        const Row *r = [self row:i];
        if (!r || r->keySize != n || memcmp(r->data,key,n)) break;
        if (r->breaks == cuts && r->textSize == 3*sounds.count) return word(r);
    }
    return nil;
}

+ (BOOL)validateVocabularyText:(NSString *)data error:(NSError **)error {
    return [self parseVocabulary:data into:nil error:error];
}
- (BOOL)loadVocabularyText:(NSString *)data error:(NSError **)error {
    if (!data || [data lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 512*1024)
        return invalidVocabulary(error,@"请选择不超过 512 KiB 的词表。");
    return [Engine parseVocabulary:data into:self error:error];
}
#endif

+ (BOOL)parseVocabulary:(NSString *)data into:(Engine *)engine error:(NSError **)error {
    NSMutableDictionary *index=[NSMutableDictionary dictionary];
    NSCharacterSet *letters=[NSCharacterSet characterSetWithRange:NSMakeRange('a',26)];
    NSCharacterSet *other=letters.invertedSet;
    NSCharacterSet *nonHan=[NSCharacterSet characterSetWithRange:NSMakeRange(0x4e00,0x5200)].invertedSet;
    NSCharacterSet *nonDigit=[NSCharacterSet characterSetWithRange:NSMakeRange('0',10)].invertedSet;
    NSMutableDictionary<NSString *,NSMutableDictionary<NSString *,NSNumber *> *> *weights=[NSMutableDictionary dictionary];
    NSUInteger line=0,count=0;
#if TARGET_OS_OSX
    NSMutableSet *groups = [NSMutableSet set];
    BOOL grouped = NO, disabled = NO;
    NSUInteger inactive = 0;
#endif
    for (NSString *row in [data componentsSeparatedByString:@"\n"]) {
        ++line;
        NSString *value=[row stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
#if TARGET_OS_OSX
        if ([value hasPrefix:@"#qp-group+ "] || [value hasPrefix:@"#qp-group- "]) {
            NSString *name = [value substringFromIndex:11];
            if (grouped || !name.length || name.length>32 || groups.count>=128 || [groups containsObject:name] ||
                [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound)
                return invalidVocabulary(error,@"分组名称为空、过长、重复，或已超过 128 组。");
            [groups addObject:name];
            grouped = YES;
            disabled = [value hasPrefix:@"#qp-group- "];
        } else if ([value isEqual:@"#qp-end"]) {
            if (!grouped) return invalidVocabulary(error,@"词库分组标记不匹配。");
            grouped = disabled = NO;
        }
#endif
        if (!value.length || [value hasPrefix:@"#"]) continue;
        if (++count>4096) return invalidVocabulary(error,@"扩展词库最多支持 4096 条。");
        if (value.length>512) return invalidVocabulary(error,@"单行长度超限。");
        NSArray<NSString *> *fields=[value componentsSeparatedByString:@"\t"];
        NSString *text=fields.firstObject;
        NSString *py=fields.count>1 ? [fields[1].lowercaseString stringByReplacingOccurrencesOfString:@"ü" withString:@"v"] : @"";
        NSArray<NSString *> *parts=[py componentsSeparatedByString:@" "];
        NSMutableString *shortKey=[NSMutableString string];
        NSString *full=[parts componentsJoinedByString:@""];
        for (NSString *part in parts) {
            if (!part.length || part.length>6 || [part rangeOfCharacterFromSet:other].location!=NSNotFound) break;
            [shortKey appendString:[part substringToIndex:1]];
        }
        NSString *weight=fields.count==3 ? fields[2] : @"1000000";
        if (fields.count<2 || fields.count>3 || !weight.length || weight.length>9 ||
            [weight rangeOfCharacterFromSet:nonDigit].location!=NSNotFound || !text.length || full.length>MaxInput || parts.count!=text.length ||
            shortKey.length!=parts.count || [text rangeOfCharacterFromSet:nonHan].location!=NSNotFound)
            return invalidVocabulary(error,[NSString stringWithFormat:@"第 %lu 行有误。每行写汉字、制表符和空格分隔的逐字拼音。",(unsigned long)line]);
#if TARGET_OS_OSX
        if (disabled) { ++inactive; continue; }
#endif
        if (!engine) continue;
        for (NSString *key in @[full,shortKey.copy]) {
            if (key.length==1 && ![key isEqual:full]) continue;
            if (!index[key]) {
                index[key]=[NSMutableOrderedSet orderedSet];
                weights[key]=[NSMutableDictionary dictionary];
            }
            // A different reading of the same word can have a different weight.
            NSNumber *old=weights[key][text];
            if (!old || old.integerValue<weight.integerValue) weights[key][text]=@(weight.integerValue);
            [index[key] addObject:text];
        }
    }
#if TARGET_OS_OSX
    if (grouped) return invalidVocabulary(error,@"缺少词库分组结束标记。");
    count -= inactive;
#endif
    NSMutableDictionary *ties=[NSMutableDictionary dictionary];
    for (NSString *key in index.allKeys) {
        NSDictionary *scores=weights[key];
        NSArray<NSString *> *words=[[index[key] array] sortedArrayWithOptions:NSSortStable usingComparator:
            ^NSComparisonResult(NSString *a,NSString *b) { return [scores[b] compare:scores[a]]; }];
        index[key]=words;
        NSUInteger count=1;
        while (count<words.count && [scores[words[count]] isEqual:scores[words.firstObject]]) ++count;
        if (count>1 && count<=PageSize) ties[key]=@(count);
    }
    if (engine) {
        engine->_extra = index;
        engine->_extraTies = ties;
        engine->_vocabularyCount = count;
    }
    return YES;
}

- (NSArray<Candidate *> *)lookup:(NSString *)input {
    char key[MaxInput+1] = {0};
    int rawEnd[MaxInput+1] = {0};
    uint64_t breaks = 0;
    int n = parse(input.lowercaseString, key, rawEnd, &breaks);
    if (!n) return @[];
    Path path = {0};
    [self decode:&path key:key length:n breaks:breaks];
    BOOL full = path.best[n] != NULL;
    if (!path.best[n]) {
        // Existing exact paths remain valid. If an abbreviation reaches a new
        // position, ordinary words can continue from that position as well.
        for (int start = 0; start < n; ++start) {
            if (start && !path.best[start]) continue;
            if (start) [self extend:&path from:start key:key length:n breaks:breaks abbreviated:NO];
            [self extend:&path from:start key:key length:n breaks:breaks abbreviated:YES];
        }
    }
    NSMutableArray<Candidate *> *out = [NSMutableArray array];
    Candidate *best = path.best[n] ? append(out, sentence(&path, n), rawEnd[n]) : nil;
    [self collect:path.heads[n] used:rawEnd[n] into:out limit:256];
    if (path.best[n] && out.count < PageSize) {
        NSString *prefix = sentence(&path, path.prev[n]);
        if (full) best.sentencePrefixLength = prefix.length;
        else best.composedInitials = prefix.length && best.text.length==input.length;
        Matches tail = path.tail;
        // Offer alternatives for the final word without retyping the prefix.
        for (uint32_t i = tail.start; i < tail.end && out.count < PageSize; ++i) {
            const Row *r = [self row:i];
            if (!r || (r->breaks & tail.required) != tail.required) continue;
            NSString *part = word(r);
            if (!part) continue;
            Candidate *alternative = append(out, [prefix stringByAppendingString:part], rawEnd[n]);
            if (full && prefix.length && alternative) {
                alternative.sentencePrefixLength = prefix.length;
            }
        }
    }
    if (!full && !breaks && n>=4 && n<=8 && best.text.length==(NSUInteger)n &&
        !strpbrk(key,"aeiou")) {
        for (int cut=2; cut<=n-2 && out.count<PageSize; ++cut) {
            NSArray *heads=[self initials:key length:cut];
            if (!heads.count) continue;
            NSArray *tails=[self initials:key+cut length:n-cut];
            for (NSString *head in heads) for (NSString *tail in tails) {
                if (out.count<PageSize)
                    append(out,[head stringByAppendingString:tail],n).composedInitials=YES;
            }
        }
    }
    // The best word already knows its syllable boundaries. Put cuts there
    // before ambiguous shorter prefixes (ni + hao before niha + o).
    uint64_t cuts = path.best[n] ? boundaries(&path, n) : 0;
    int literal = breaks ? 0 : [self shortWords:out key:key length:n path:&path ends:full ? (cuts & ~1ULL) : 0];
    // A mixed spelling found in the short index replaces the fallback
    // object. Check before any partial matches or repairs are appended.
    BOOL tryPair = !breaks && n >= 4 && n <= 13 &&
                   (full ? out.firstObject.text.length == 2 : out.firstObject == best);
    for (int pass = 0; pass < 2; ++pass) {
        for (int i = n-1; i && out.count < 80; --i) {
            BOOL preferred = (cuts & (1ULL << i)) != 0;
            if (preferred != (pass == 0)) continue;
            [self collect:path.heads[i] used:rawEnd[i] into:out limit:MIN(out.count+10, 80)];
        }
    }
    if (!_disableCorrections) {
        NSUInteger before = out.count;
        [self addCorrection:out key:key length:n breaks:breaks used:rawEnd[n] exact:&path literal:literal];
        // A literal reordering may have replaced the decoder's best object.
        // Only an actual phonetic repair should suppress a keyboard repair.
        if (!breaks && (before==out.count || (full && path.prev[n] && !out.firstObject.corrected)))
            [self typingCorrection:out key:key length:n path:&path full:full literal:literal];
        if (tryPair) [self shortAlternatives:out key:key length:n path:&path full:full literal:literal];
    }
    if (!full && !breaks && n>=3 && n<=8 && !strpbrk(key,"aeiouv")) {
        Matches pureInit=[self tagged:key length:n marker:'@' limit:6];
        if (pureInit.start<pureInit.end) {
            // Keep out[0] incumbent intact; insert '@' complete conversational phrases on page 1 (slots 1..4)
            // so SmartRanker / VariantRanker 8M LM promotes them only when neural fluency clearly wins!
            NSUInteger insPos = out.count > 0 ? 1 : 0;
            while (insPos < out.count && insPos < 3 &&
                   out[insPos].consumed == (NSUInteger)rawEnd[n] && !out[insPos].composedInitials && !out[insPos].corrected) {
                ++insPos;
            }
            int pAdded = 0;
            for (uint32_t idx = pureInit.start; idx < pureInit.end && pAdded < 4; ++idx) {
                const Row *r = [self row:idx];
                if (!r || r->textSize != 3 * n) continue;
                NSString *pw = word(r);
                if (pw.length != (NSUInteger)n) continue;
                BOOL exists = NO;
                for (Candidate *ec in out) {
                    if (ec.consumed == (NSUInteger)rawEnd[n] && [ec.text isEqualToString:pw]) { exists = YES; break; }
                }
                if (exists) continue;
                Candidate *pc = [Candidate new];
                pc.text = pw;
                pc.consumed = (NSUInteger)rawEnd[n];
                pc.composedInitials = (out.count > 0 && out.firstObject.composedInitials);
                [out insertObject:pc atIndex:MIN(insPos, out.count)];
                ++insPos;
                ++pAdded;
            }
        }
    }
    if (full && !breaks) [self addNames:out key:key length:n path:&path];
    if (!_disableEnglish && n>=2) {
        [self.english augment:out input:input fullPinyin:full decode:^NSString *(NSString *keyPart) {
            return [self exactChinese:keyPart];
        }];
    }
    NSString *preferred=_nameReadings[input];
    if (preferred) {
        // Only a complete literal spelling can use a cached prediction. Keep
        // all the original choices, including manually selectable prefixes.
        Candidate *match=nil;
        for (Candidate *c in out) if ([c.text isEqual:preferred]) { match=c; break; }
        if (match) [out removeObjectIdenticalTo:match];
        Candidate *name=[Candidate new];
        name.text=preferred;
        name.consumed=input.length;
        name.personalName=YES;
        name.modelName=YES;
        [out insertObject:name atIndex:0];
    }
#if TARGET_OS_OSX
    // Use spare slots before the prefix list for complete readings. Keep
    // the first partial choice accessible and never replace a repair.
    if (_short.words && !breaks && n >= 3 && n <= 16 && out.count &&
        out.firstObject.consumed == input.length && !out.firstObject.corrected &&
        !out.firstObject.personalName && out.firstObject.text.length >= 2 &&
        out.firstObject.text.length <= 4) {
        NSUInteger slot = 0;
        while (slot < out.count && slot < PageSize && out[slot].consumed == input.length) ++slot;
        if (slot < PageSize-1) {
            ShortList more = {0};
            shortWalk(&_short, &more, key, n, 0, 0, 0, 0, 0);
            for (int i = 0; i < more.count && slot < PageSize-1; ++i) {
                if (full && more.scores[i] < PairFloor) break;
                Candidate *alt = insertShortWord(out, more.items[i], rawEnd[n], slot);
                if (alt) {
                    alt.composedInitials = YES;
                    ++slot;
                }
            }
        }
    }
#endif
#if TARGET_OS_OSX
    // A four-initial phrase can compete with mixed input (including an
    // initial a/e/o). Keep the first two choices, then show exact matches
    // before shorter prefix alternatives, without inventing syllable cuts.
    if (n == 4 && !breaks && _short.words && out.count && !strpbrk(key,"iuv")) {
        uint32_t initials = 0;
        for (int i=0; i<n; ++i) initials = (initials << 5) | (key[i]-'a'+1);
        ShortList exact = {0};
        shortMatches(&_short, &exact, initials, n, 0, 0);
        NSUInteger slot = MIN(out.count, (NSUInteger)3);
        // Mixed readings keep their first three slots. Replace a partial
        // third choice only when the new candidate completes all four keys.
        if (slot == 3 && out[2].consumed < input.length) --slot;
        for (int i=0; i<exact.count && slot<PageSize; ++i) {
            NSString *text = shortText(exact.items[i]);
            NSUInteger j = 0;
            while (j < out.count && ![out[j].text isEqual:text]) ++j;
            if (j < slot) continue;
            Candidate *item = j == out.count ? append(out, text, n) : out[j];
            if (!item || item.consumed != (NSUInteger)n) continue;
            [out removeObjectAtIndex:j];
            [out insertObject:item atIndex:slot++];
        }
    }
#endif
    NSArray *extra=_extra[input];
    if (extra.count) {
        NSMutableArray<Candidate *> *merged=[NSMutableArray array];
        for (NSString *text in extra) {
            if (merged.count>=64) break;
            append(merged,text,input.length).customWord=YES;
        }
        merged.firstObject.customTieCount=_extraTies[input].unsignedCharValue;
        NSSet *seen=[NSSet setWithArray:[merged valueForKey:@"text"]];
        for (Candidate *item in out) if (![seen containsObject:item.text]) [merged addObject:item];
        return merged;
    }
    return out;
}

#include "EngineT9.inc"
@end
