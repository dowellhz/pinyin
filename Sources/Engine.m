#import "Engine.h"
#import "English.h"
#import "ShortEdits.h"
#include <math.h>

NSArray<Candidate *> *QPCandidatesForDisplay(NSArray<Candidate *> *ranked, NSUInteger inputLength) {
    Candidate *first = ranked.firstObject;
    if (ranked.count < 2 || first.consumed != inputLength || first.text.length < 5 ||
        first.customWord || first.personalName) return ranked;
    for (NSUInteger i = 0; i < first.text.length; ++i) {
        unichar ch = [first.text characterAtIndex:i];
        if (ch < 0x4e00 || ch > 0x9fff) return ranked;
    }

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

static BOOL isHanPoolText(NSString *s) {
    if (!s.length || s.length > 12) return NO;
    for (NSUInteger i = 0; i < s.length; ++i) {
        unichar ch = [s characterAtIndex:i];
        if (ch < 0x4e00 || ch > 0x9fff) return NO;
    }
    return YES;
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

// Search alternative multi-word segmentations across the full syllable lattice
// (including cross-boundary word splits like 游戏+安+活 -> 有+现货, 看到底+一半 -> 看到+第一版,
// 喝水+背 -> 和+水杯). Normal lookup and abbreviation paths don't pay for this search.
enum { BeamWidth=40, SentenceLimit=24 };
typedef struct {
    int cost;
    int rawCost;
    uint8_t chars;
    char text[3*SentenceLimit];
} Reading;
typedef struct {
    int count;
    Reading top[BeamWidth];
} Beam;

static inline uint16_t utf8CjkAt(const char *u8) {
    const unsigned char *p = (const unsigned char *)u8;
    return (uint16_t)(((p[0] & 0x0f) << 12) | ((p[1] & 0x3f) << 6) | (p[2] & 0x3f));
}

static int pairsByteCost(const void *bytes, NSUInteger byteLen, uint16_t prev, uint16_t next) {
    enum { kPairsChars = 0xa000 - 0x4e00 };
    const size_t minHeader = 8 + (size_t)(kPairsChars + 1) * 4 + (size_t)kPairsChars * 2;
    if (!bytes || byteLen < minHeader) return 72;
    int j = (int)next - 0x4e00, i = (int)prev - 0x4e00;
    if (j < 0 || j >= kPairsChars) return 180;
    const uint32_t *rows = (const uint32_t *)bytes + 2;
    const uint8_t *start = (const uint8_t *)(rows + kPairsChars + 1);
    const uint8_t *fallback = start + kPairsChars;
    const uint8_t *edges = fallback + kPairsChars;
    if (i < 0 || i >= kPairsChars) return start[j];
    uint32_t lo = rows[i], hi = rows[i + 1];
    const size_t maxEdges = (byteLen - minHeader) / 3;
    if (hi > maxEdges) return fallback[j];
    while (lo < hi) {
        uint32_t mid = lo + (hi - lo) / 2;
        const uint8_t *edge = edges + 3 * mid;
        int dest = edge[0] + 256 * edge[1];
        if (dest < j) lo = mid + 1;
        else if (dest > j) hi = mid;
        else return edge[2];
    }
    return fallback[j];
}

static void offerBytes(Beam *dest, const Reading *prefix, const char *utf8, int wchars, int wordCost,
                       const void *pairsBytes, NSUInteger pairsLen) {
    int nextChars = (int)prefix->chars + wchars;
    if (wchars <= 0 || nextChars > SentenceLimit) return;
    int rawCost = prefix->rawCost + wordCost;
    int cost = prefix->cost + wordCost;
    if (prefix->chars && wchars == 1 &&
        !memcmp(prefix->text + 3 * (prefix->chars - 1), utf8, 3)) {
        rawCost -= 120;
        cost -= 120;
    } else if (pairsBytes && prefix->chars > 0) {
        uint16_t prevCh = utf8CjkAt(prefix->text + 3 * (prefix->chars - 1));
        uint16_t nextCh = utf8CjkAt(utf8);
        int pCost = pairsByteCost(pairsBytes, pairsLen, prevCh, nextCh);
        int delta = (pCost - 72) * 2;
        if (delta < -95) delta = -95;
        else if (delta > 115) delta = 115;
        cost += delta;
    }
    if (dest->count == BeamWidth && cost >= dest->top[BeamWidth - 1].cost) return;
    Reading next = {.cost = cost, .rawCost = rawCost, .chars = (uint8_t)nextChars};
    memcpy(next.text, prefix->text, 3 * prefix->chars);
    memcpy(next.text + 3 * prefix->chars, utf8, 3 * wchars);
    int slot = 0;
    int sameLead = 0;
    const int leadBytes = (nextChars >= 5) ? 3 * (nextChars - 2) : 0;
    for (int i = 0; i < dest->count; i++) {
        if (dest->top[i].chars == next.chars &&
            !memcmp(dest->top[i].text, next.text, 3 * nextChars)) {
            if (cost >= dest->top[i].cost) return;
            memmove(dest->top + i, dest->top + i + 1, (dest->count - i - 1) * sizeof(Reading));
            --dest->count;
            break;
        }
        if (leadBytes > 0 && dest->top[i].chars == next.chars && cost >= dest->top[i].cost &&
            !memcmp(dest->top[i].text, next.text, (size_t)leadBytes)) {
            if (++sameLead >= 4 && dest->count >= 16) return;
        }
        if (cost >= dest->top[i].cost) slot = i + 1;
    }
    int last = MIN(dest->count, BeamWidth - 1);
    memmove(dest->top + slot + 1, dest->top + slot, (last - slot) * sizeof(Reading));
    dest->top[slot] = next;
    dest->count = last + 1;
}

static void offer(Beam *dest, const Reading *prefix, const Row *row, int wchars,
                  const void *pairsBytes, NSUInteger pairsLen) {
    offerBytes(dest, prefix, row->data + row->keySize, wchars, row->cost, pairsBytes, pairsLen);
}

- (NSArray<NSString *> *)sentenceAlternatives:(NSString *)input {
    return [self sentenceAlternatives:input excessCosts:nil pairs:nil];
}

- (NSArray<NSString *> *)sentenceAlternatives:(NSString *)input
                                 excessCosts:(NSMutableDictionary<NSString *,NSNumber *> *)costs {
    return [self sentenceAlternatives:input excessCosts:costs pairs:nil];
}

- (NSArray<NSString *> *)sentenceAlternatives:(NSString *)input
                                 excessCosts:(NSMutableDictionary<NSString *,NSNumber *> *)costs
                                       pairs:(NSData *)pairsData {
    const void *pairsBytes = pairsData.bytes;
    NSUInteger pairsLen = pairsData.length;
    char key[MaxInput+1]={0};
    int rawEnd[MaxInput+1]={0};
    uint64_t breaks=0;
    int n=parse(input,key,rawEnd,&breaks);
    if (!n || breaks) return @[];
    Path path={0};
    [self decode:&path key:key length:n breaks:0];
    if (!path.best[n] || !path.prev[n]) return @[];
    uint64_t cuts=boundaries(&path,n);
    int size=__builtin_popcountll(cuts)-1;
    if (size<3 || size>SentenceLimit) return @[];
    BOOL allCompounds = YES;
    BOOL hasAbbrev = NO;
    for (int end=n; end; end=path.prev[end]) {
        const Row *r=path.best[end];
        if (!r || !r->breaks || r->cost>DirectPairCost) allCompounds = NO;
        if (r && (r->data[0]=='~' || (r->keySize==1 && r->data[0]!='a' && r->data[0]!='e' && r->data[0]!='o')))
            hasAbbrev = YES;
    }
    if (size < 5) {
        pairsBytes = NULL;
        pairsLen = 0;
    }

    Beam beams[MaxInput+1]={0};
    beams[0].count=1;
    for (int start=0; start<n; ++start) {
        if (!beams[start].count) continue;
        Path suffix={0};
        [self extend:&suffix from:0 key:key+start length:n-start breaks:0 abbreviated:NO];
        for (int end=start+1; end<=n; ++end) {
            if (!hasAbbrev && _short.words && size <= 16 && (cuts & (1ULL << start)) && (cuts & (1ULL << end)) &&
                end - start >= 2 && end - start <= 22) {
                uint32_t subEnds = (uint32_t)((cuts >> start) & ((1ULL << (end - start + 1)) - 1) & ~1ULL);
                int subSylls = __builtin_popcount(subEnds);
                int pLim = MIN(size >= 5 ? 6 : 4, beams[start].count);
                if (subSylls >= 2 && subSylls <= 4) {
                    ShortList sub = {0};
                    shortWalk(&_short, &sub, key + start, end - start, 0, subEnds, 0, 0, 0);
                    int minScore = (size >= 5 ? PairFloor - 6 : PairFloor) + (subSylls - 2) * 10;
                    int subCap = (size >= 5) ? 4 : 2;
                    int addedSub = 0;
                    for (int si = 0; si < sub.count && addedSub < subCap && sub.scores[si] >= minScore; ++si) {
                        int wlen = sub.items[si]->text[3] ? 4 : (sub.items[si]->text[2] ? 3 : 2);
                        if (wlen != subSylls) continue;
                        char u8[12];
                        BOOL okCjk = YES;
                        for (int ci = 0; ci < wlen; ++ci) {
                            uint16_t ch = sub.items[si]->text[ci];
                            if (ch < 0x4e00 || ch > 0x9fff) { okCjk = NO; break; }
                            u8[3 * ci]     = (char)(0xe0 | (ch >> 12));
                            u8[3 * ci + 1] = (char)(0x80 | ((ch >> 6) & 63));
                            u8[3 * ci + 2] = (char)(0x80 | (ch & 63));
                        }
                        if (!okCjk) continue;
                        int adjScore = MAX(0, (int)sub.scores[si] - (wlen - 2) * 9);
                        int scCost = MAX(300, (2000 - 135 * (wlen - 1)) - (adjScore * 100) / 16);
                        for (int j = 0; j < pLim; ++j)
                            offerBytes(&beams[end], &beams[start].top[j], u8, wlen, scCost, pairsBytes, pairsLen);
                        ++addedSub;
                    }
                }
                if (((subSylls == 2 && end - start >= 4 && end - start <= 11) ||
                     (subSylls == 3 && end - start >= 4 && end - start <= 15)) &&
                    hasAmbiguousSyllableSpan(key + start, end - start)) {
                    ShortList alt = {0};
                    shortWalkFull(&_short, &alt, key + start, end - start, 0, 0, subEnds, 0, 0, 0, 0);
                    int addedAlt = 0;
                    for (int si = 0; si < alt.count && addedAlt < 2; ++si) {
                        int wlen = alt.items[si]->text[3] ? 4 : (alt.items[si]->text[2] ? 3 : 2);
                        if (wlen != subSylls && !(subSylls == 3 && size >= 5 && wlen == 2)) continue;
                        int minAltScore = PairFloor + 6 + (wlen - 2) * 10;
                        if (alt.scores[si] < minAltScore) break;
                        char u8[12];
                        BOOL okCjk = YES;
                        for (int ci = 0; ci < wlen; ++ci) {
                            uint16_t ch = alt.items[si]->text[ci];
                            if (ch < 0x4e00 || ch > 0x9fff) { okCjk = NO; break; }
                            u8[3 * ci]     = (char)(0xe0 | (ch >> 12));
                            u8[3 * ci + 1] = (char)(0x80 | ((ch >> 6) & 63));
                            u8[3 * ci + 2] = (char)(0x80 | (ch & 63));
                        }
                        if (!okCjk) continue;
                        int adjScore = MAX(0, (int)alt.scores[si] - (wlen - 2) * 9);
                        int scCost = MAX(320, (2000 - 135 * (wlen - 1)) - (adjScore * 100) / 16);
                        for (int j = 0; j < pLim; ++j)
                            offerBytes(&beams[end], &beams[start].top[j], u8, wlen, scCost, pairsBytes, pairsLen);
                        ++addedAlt;
                    }
                }
            } else if (!hasAbbrev && _short.words && size >= 5 && size <= 16 &&
                       ((cuts & (1ULL << start)) || (cuts & (1ULL << end))) &&
                       end - start >= 4 && end - start <= 10) {
                int aStart = MAX(0, start - 1);
                int aLen = MIN(n - aStart, end - aStart + 1);
                if (hasAmbiguousSyllableSpan(key + aStart, aLen)) {
                    ShortList alt = {0};
                    shortWalkFull(&_short, &alt, key + start, end - start, 0, 0, 0, 0, 0, 0, 0);
                    int pLim = MIN(4, beams[start].count);
                    int addedOff = 0;
                    for (int si = 0; si < alt.count && addedOff < 2; ++si) {
                        int wlen = alt.items[si]->text[3] ? 4 : (alt.items[si]->text[2] ? 3 : 2);
                        if (wlen != 2) continue;
                        if (alt.scores[si] < PairFloor + 6) break;
                        char u8[6];
                        BOOL okCjk = YES;
                        for (int ci = 0; ci < 2; ++ci) {
                            uint16_t ch = alt.items[si]->text[ci];
                            if (ch < 0x4e00 || ch > 0x9fff) { okCjk = NO; break; }
                            u8[3 * ci]     = (char)(0xe0 | (ch >> 12));
                            u8[3 * ci + 1] = (char)(0x80 | ((ch >> 6) & 63));
                            u8[3 * ci + 2] = (char)(0x80 | (ch & 63));
                        }
                        if (!okCjk) continue;
                        int scCost = MAX(320, 1865 - ((int)alt.scores[si] * 100) / 16);
                        for (int j = 0; j < pLim; ++j)
                            offerBytes(&beams[end], &beams[start].top[j], u8, 2, scCost, pairsBytes, pairsLen);
                        ++addedOff;
                    }
                }
            }
            Matches range=suffix.heads[end-start];
            if (range.start>=range.end) continue;
            int foundWords=0, foundChars=0;
            int wordLim = (end-start==2 && key[start]=='d' && key[start+1]=='u') ? 8 : (size >= 5 ? 10 : 6);
            int charLim = (size <= 4) ? 6 : 8;
            uint32_t scanEnd = MIN(range.end, range.start + (size <= 4 ? 22 : 52));
            for (uint32_t i=range.start; i<scanEnd && (foundWords<wordLim || foundChars<charLim); i++) {
                const Row *r=rowAt(_bytes, _fileLen, _offsets, i);
                if (!r || !r->textSize || (r->textSize % 3) != 0) continue;
                int wchars = r->textSize / 3;
                if (wchars == 1 && foundChars >= charLim) continue;
                if (wchars > 1 && foundWords >= wordLim) continue;
                if (__builtin_popcountll(r->breaks) != wchars - 1) continue;
                // Skip non-CJK rows (e.g. mixed ASCII/English entries) so UTF-8 3*wchars invariant holds
                BOOL allCjk = YES;
                const unsigned char *utf8 = (const unsigned char *)(r->data + r->keySize);
                for (int b = 0; b < r->textSize; b += 3) {
                    if (utf8[b] < 0xe4 || utf8[b] > 0xe9) { allCjk = NO; break; }
                }
                if (!allCjk) continue;
                if (wchars == 1) ++foundChars;
                else ++foundWords;
                int pLim = (wchars == 1 && foundChars > 3) ? MIN(2, beams[start].count) : beams[start].count;
                for (int j=0; j<pLim; j++)
                    offer(&beams[end], &beams[start].top[j], r, wchars, pairsBytes, pairsLen);
            }
        }
    }
    NSMutableArray *result=[NSMutableArray array];
    NSUInteger outCap = (size >= 5) ? 24 : 16;
    for (int i=0; i<beams[n].count && result.count<outCap; ++i) {
        int csize = (int)beams[n].top[i].chars;
        if (csize != size && !(!hasAbbrev && size >= 5 && csize == size - 1 && beams[n].top[i].rawCost <= path.costs[n] + 220))
            continue;
        NSString *text=[[NSString alloc] initWithBytes:beams[n].top[i].text length:3*csize encoding:NSUTF8StringEncoding];
        if (text.length==(NSUInteger)csize) {
            [result addObject:text];
            if (costs) {
                int excess = MAX(0, beams[n].top[i].rawCost - path.costs[n]);
                if (csize != size) {
                    costs[text] = @(excess);
                } else {
                    // An isolated syllable often needs the model's help. Only
                    // protect a common compound before an unchanged suffix.
                    const char *candidate=beams[n].top[i].text;
                    int right=size;
                    for (int end=n; end; end=path.prev[end]) {
                        const Row *r=path.best[end];
                        int left=right-r->textSize/3;
                        if (left<0) break;
                        if (memcmp(candidate+3*left,r->data+r->keySize,r->textSize)) {
                            if (size-right>=2 && r->breaks && r->cost<=750)
                                costs[text]=@(excess);
                            else if (size<=4 && allCompounds)
                                costs[text]=@(MAX(240, excess));
                            break;
                        }
                        right=left;
                    }
                }
            }
        }
    }
    return result;
}

enum { kMixBeam = 12 };
typedef struct {
    int cost;
    uint8_t hasPhrase;
    unichar text[16];
} MixNode;

static void offerMixNode(MixNode dp[][kMixBeam], int *dpCnt, int endPos, const MixNode *prev,
                         const unichar *seg, int segLen, int segCost, uint8_t isPhrase,
                         unichar ctxLast, const void *pairsBytes, NSUInteger pairsLen) {
    unichar prevLast = (endPos - segLen > 0) ? prev->text[endPos - segLen - 1] : ctxLast;
    int bCost = pairsBytes ? pairsByteCost(pairsBytes, pairsLen, prevLast, seg[0]) : 72;
    int nextCost = prev->cost + segCost + (bCost - 68) * 3;
    int cnt = dpCnt[endPos];
    if (cnt == kMixBeam && nextCost >= dp[endPos][kMixBeam - 1].cost) return;
    MixNode nxt = *prev;
    nxt.cost = nextCost;
    nxt.hasPhrase = (uint8_t)(prev->hasPhrase | isPhrase);
    for (int k = 0; k < segLen; ++k) nxt.text[endPos - segLen + k] = seg[k];
    int slot = 0;
    for (int i = 0; i < cnt; ++i) {
        if (!memcmp(dp[endPos][i].text, nxt.text, (size_t)endPos * sizeof(unichar))) {
            if (nextCost >= dp[endPos][i].cost) return;
            memmove(&dp[endPos][i], &dp[endPos][i + 1], (size_t)(cnt - i - 1) * sizeof(MixNode));
            --cnt;
            break;
        }
        if (nextCost >= dp[endPos][i].cost) slot = i + 1;
    }
    int last = MIN(cnt, kMixBeam - 1);
    if (slot < last) memmove(&dp[endPos][slot + 1], &dp[endPos][slot], (size_t)(last - slot) * sizeof(MixNode));
    dp[endPos][slot] = nxt;
    dpCnt[endPos] = last + 1;
}

- (NSArray<NSString *> *)mixedPhraseCandidatesForParts:(NSArray<NSString *> *)parts
                                           contextLast:(unichar)ctxLast
                                                 pairs:(NSData *)pairsData {
    const int m = (int)parts.count;
    if (!_short.words || m < 4 || m > 14) return @[];
    const void *pairsBytes = pairsData.bytes;
    NSUInteger pairsLen = pairsData.length;

    uint32_t initCodes[16] = {0};
    uint32_t fullSlots[16] = {0};
    uint8_t digraphReq[16] = {0};
    uint16_t singleChars[16][8];
    int singleCounts[16] = {0};
    uint64_t retroSlots[3] = {0};
    BOOL needRetroMask = NO;

    for (int i = 0; i < m; ++i) {
        const char *s = parts[(NSUInteger)i].UTF8String;
        if (!s || !s[0]) return @[];
        if (s[0] == '*') {
            char c0 = s[1];
            if (c0 < 'a' || c0 > 'z') return @[];
            initCodes[i] = (uint32_t)(c0 - 'a' + 1);
            fullSlots[i] = 0;
            BOOL isDigraph = (s[2] == 'h' && !s[3] && (c0 == 'z' || c0 == 'c' || c0 == 's'));
            if (isDigraph) {
                digraphReq[i] = (uint8_t)(c0 == 'z' ? 1 : (c0 == 'c' ? 2 : 3));
                needRetroMask = YES;
            }
            uint32_t lo = isDigraph ? _digraphBounds[c0 - 'a']['h' - 'a'] : _alphaBounds[c0 - 'a'];
            uint32_t hi = isDigraph ? _digraphBounds[c0 - 'a']['h' - 'a' + 1] : _alphaBounds[c0 - 'a' + 1];
            // Collect top frequent 1-char entries matching initial / digraph
            uint32_t scanLim = MIN(hi, lo + 240);
            for (uint32_t idx = lo; idx < scanLim && singleCounts[i] < 8; ++idx) {
                const Row *r = rowAt(_bytes, _fileLen, _offsets, idx);
                if (!r || r->textSize != 3 || r->breaks || r->data[0] != c0) continue;
                if (isDigraph && (r->keySize < 2 || r->data[1] != 'h')) continue;
                uint16_t ch = utf8CjkAt(r->data + r->keySize);
                if (ch < 0x4e00 || ch > 0x9fff) continue;
                BOOL dup = NO;
                for (int k = 0; k < singleCounts[i]; ++k) if (singleChars[i][k] == ch) { dup = YES; break; }
                if (!dup) singleChars[i][singleCounts[i]++] = ch;
            }
        } else {
            size_t slen = strlen(s);
            if (slen < 1 || slen > 6) return @[];
            if (s[0] < 'a' || s[0] > 'z') return @[];
            initCodes[i] = (uint32_t)(s[0] - 'a' + 1);
            uint32_t code = 0;
            for (size_t k = 0; k < slen; ++k) {
                if (s[k] < 'a' || s[k] > 'z') return @[];
                code = (code << 5) | (uint32_t)(s[k] - 'a' + 1);
            }
            const ShortKey *sk = shortFind(_short.sounds, _short.soundCount, code);
            if (!sk || !sk->value || sk->value > 63) return @[];
            fullSlots[i] = sk->value;
            for (Candidate *c in [self characters:parts[(NSUInteger)i]]) {
                if (c.text.length != 1) continue;
                unichar uch = [c.text characterAtIndex:0];
                if (uch >= 0x4e00 && uch <= 0x9fff) {
                    singleChars[i][singleCounts[i]++] = uch;
                    if (singleCounts[i] >= 8) break;
                }
            }
        }
    }

    if (needRetroMask) {
        for (uint32_t si = 0; si < _short.soundCount; ++si) {
            uint32_t code = _short.sounds[si].key;
            uint32_t slot = _short.sounds[si].value;
            if (!code || !slot || slot > 63) continue;
            uint32_t letters[8];
            int slen = 0;
            while (code && slen < 7) {
                letters[slen++] = code & 31u;
                code >>= 5;
            }
            if (slen >= 2 && letters[slen - 2] == (uint32_t)('h' - 'a' + 1)) {
                uint32_t c0 = letters[slen - 1];
                if (c0 == (uint32_t)('z' - 'a' + 1)) retroSlots[0] |= (1ULL << slot);
                else if (c0 == (uint32_t)('c' - 'a' + 1)) retroSlots[1] |= (1ULL << slot);
                else if (c0 == (uint32_t)('s' - 'a' + 1)) retroSlots[2] |= (1ULL << slot);
            }
        }
    }

    MixNode dp[17][kMixBeam];
    int dpCnt[17] = {0};
    memset(&dp[0][0], 0, sizeof(MixNode));
    dpCnt[0] = 1;

    for (int start = 0; start < m; ++start) {
        if (!dpCnt[start]) continue;
        const int pLim = MIN(8, dpCnt[start]);
        // 1. Multi-character (2..4) short.qps phrase transitions
        for (int len = 2; len <= 4 && start + len <= m; ++len) {
            uint32_t inits = 0, mask = 0, slots = 0;
            for (int k = 0; k < len; ++k) {
                inits = (inits << 5) | initCodes[start + k];
                if (fullSlots[start + k]) {
                    mask |= (63u << (k * 6));
                    slots |= (fullSlots[start + k] << (k * 6));
                }
            }
            ShortList slist = {0};
            shortMatches(&_short, &slist, inits, len, mask, slots);
            int addedPhr = 0;
            for (int wi = 0; wi < slist.count && addedPhr < 8; ++wi) {
                if (slist.scores[wi] < PairFloor) break;
                if (needRetroMask) {
                    BOOL retroOk = YES;
                    uint32_t rdg = slist.items[wi]->reading;
                    for (int k = 0; k < len; ++k) {
                        uint8_t rq = digraphReq[start + k];
                        if (rq) {
                            uint32_t sl = (rdg >> (k * 6)) & 63u;
                            if (!(retroSlots[rq - 1] & (1ULL << sl))) { retroOk = NO; break; }
                        }
                    }
                    if (!retroOk) continue;
                }
                unichar wbuf[4];
                BOOL ok = YES;
                for (int k = 0; k < len; ++k) {
                    uint16_t ch = slist.items[wi]->text[k];
                    if (ch < 0x4e00 || ch > 0x9fff) { ok = NO; break; }
                    wbuf[k] = ch;
                }
                if (!ok || (len < 4 && slist.items[wi]->text[len] != 0)) continue;
                int pCost = MAX(220, (1880 - 125 * (len - 2)) - ((int)slist.scores[wi] * 100) / 16);
                for (int j = 0; j < pLim; ++j) {
                    offerMixNode(dp, dpCnt, start + len, &dp[start][j], wbuf, len, pCost, 1,
                                 ctxLast, pairsBytes, pairsLen);
                }
                ++addedPhr;
            }
        }
        // 2. Single-character bridge transitions (up to 6 top chars)
        int cLim = MIN(6, singleCounts[start]);
        int bLim = MIN(5, dpCnt[start]);
        for (int ci = 0; ci < cLim; ++ci) {
            unichar ch = singleChars[start][ci];
            int cCost = 430 + ci * 22;
            for (int j = 0; j < bLim; ++j) {
                offerMixNode(dp, dpCnt, start + 1, &dp[start][j], &ch, 1, cCost, 0,
                             ctxLast, pairsBytes, pairsLen);
            }
        }
    }

    NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:6];
    for (int i = 0; i < dpCnt[m] && out.count < 6; ++i) {
        if (!dp[m][i].hasPhrase) continue;
        NSString *s = [NSString stringWithCharacters:dp[m][i].text length:(NSUInteger)m];
        if (s.length == (NSUInteger)m && ![out containsObject:s]) [out addObject:s];
    }
    return out;
}

- (NSArray<NSString *> *)syllables:(NSString *)input {
    return [self syllables:input longWords:NULL];
}

- (NSArray<NSString *> *)syllables:(NSString *)input longWords:(uint64_t *)mask {
    return [self syllables:input longWords:mask compoundWords:NULL];
}

- (NSArray<NSString *> *)syllables:(NSString *)input compoundWords:(uint64_t *)mask {
    return [self syllables:input longWords:NULL compoundWords:mask];
}

- (NSArray<NSString *> *)syllables:(NSString *)input longWords:(uint64_t *)longMask compoundWords:(uint64_t *)compMask {
    if (longMask) *longMask=0;
    if (compMask) *compMask=0;
    char key[MaxInput+1] = {0};
    int rawEnd[MaxInput+1] = {0};
    uint64_t breaks = 0;
    int n = parse(input, key, rawEnd, &breaks);
    if (!n) return @[];
    Path path = {0};
    [self decode:&path key:key length:n breaks:breaks];
    if (!path.best[n]) return @[];
    uint64_t cuts = boundaries(&path, n);
    uint64_t longStarts=0, compStarts=0;
    if (longMask || compMask) {
        int totalSylls = __builtin_popcountll(cuts) - 1;
        for (int end=n; end; end=path.prev[end]) {
            uint64_t inside=path.best[end]->breaks;
            if (__builtin_popcountll(inside)>=2) {
                if (totalSylls < 6 || __builtin_popcountll(inside) >= 3 || path.best[end]->cost <= 920)
                    longStarts|=(inside|1ULL)<<path.prev[end];
                compStarts|=(inside|1ULL)<<path.prev[end];
            } else if (inside && path.best[end]->cost<=640) {
                compStarts|=(inside|1ULL)<<path.prev[end];
            }
        }
    }
    NSMutableArray *parts = [NSMutableArray array];
    for (int i = 1, start = 0, from = 0; i <= n; ++i) {
        if (!(cuts & (1ULL << i))) continue;
        if (longMask && (longStarts & (1ULL<<from))) *longMask|=1ULL<<parts.count;
        if (compMask && (compStarts & (1ULL<<from))) *compMask|=1ULL<<parts.count;
        [parts addObject:[input substringWithRange:NSMakeRange(start,rawEnd[i]-start)]];
        start = rawEnd[i];
        from = i;
    }
    return parts;
}

static void upsertWordSpan(QPWordSpan *spans, int *count, int maxSpans,
                           uint8_t startSyl, uint8_t sylLen, uint16_t cost, const unichar *chars) {
    for (int i = 0; i < *count; ++i) {
        if (spans[i].startSyl == startSyl && spans[i].sylLen == sylLen &&
            !memcmp(spans[i].chars, chars, (size_t)sylLen * sizeof(unichar))) {
            if (cost < spans[i].cost) spans[i].cost = cost;
            return;
        }
    }
    if (*count >= maxSpans) return;
    QPWordSpan *dst = &spans[(*count)++];
    dst->startSyl = startSyl;
    dst->sylLen = sylLen;
    dst->cost = cost;
    memset(dst->chars, 0, sizeof(dst->chars));
    memcpy(dst->chars, chars, (size_t)sylLen * sizeof(unichar));
}

- (int)wordSpansForInput:(NSString *)input
                longMask:(uint64_t *)outLongMask
                compMask:(uint64_t *)outCompMask
               syllables:(NSArray<NSString *> * __autoreleasing *)outSyllables
                   spans:(QPWordSpan *)outSpans
                maxSpans:(int)maxSpans {
    if (outLongMask) *outLongMask = 0;
    if (outCompMask) *outCompMask = 0;
    if (outSyllables) *outSyllables = @[];
    char key[MaxInput + 1] = {0};
    int rawEnd[MaxInput + 1] = {0};
    uint64_t breaks = 0;
    int n = parse(input, key, rawEnd, &breaks);
    if (!n || breaks) return 0;
    Path path = {0};
    [self decode:&path key:key length:n breaks:0];
    if (!path.best[n]) return 0;
    uint64_t cuts = boundaries(&path, n);
    int totalSylls = __builtin_popcountll(cuts) - 1;
    if (totalSylls < 5 || totalSylls > 16) return 0;

    uint64_t longStarts = 0, compStarts = 0;
    for (int end = n; end; end = path.prev[end]) {
        uint64_t inside = path.best[end]->breaks;
        if (__builtin_popcountll(inside) >= 2) {
            if (totalSylls < 6 || __builtin_popcountll(inside) >= 3 || path.best[end]->cost <= 920)
                longStarts |= (inside | 1ULL) << path.prev[end];
            compStarts |= (inside | 1ULL) << path.prev[end];
        } else if (inside && path.best[end]->cost <= 640) {
            compStarts |= (inside | 1ULL) << path.prev[end];
        }
    }

    int sylPos[17] = {0};
    int sCnt = 0;
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:(NSUInteger)totalSylls];
    for (int i = 1, from = 0; i <= n && sCnt < 16; ++i) {
        if (!(cuts & (1ULL << i))) continue;
        if (outLongMask && (longStarts & (1ULL << from))) *outLongMask |= 1ULL << sCnt;
        if (outCompMask && (compStarts & (1ULL << from))) *outCompMask |= 1ULL << sCnt;
        NSString *sy = [[NSString alloc] initWithBytes:key + from length:(NSUInteger)(i - from) encoding:NSUTF8StringEncoding];
        if (!sy.length) return 0;
        [parts addObject:sy];
        sylPos[++sCnt] = i;
        from = i;
    }
    if (sCnt != totalSylls) return 0;
    if (outSyllables) *outSyllables = parts;
    if (!outSpans || maxSpans <= 0) return 0;

    int spanCount = 0;
    for (int s = 0; s + 2 <= sCnt && spanCount < maxSpans; ++s) {
        int start = sylPos[s];
        Path suffix = {0};
        [self extend:&suffix from:0 key:key + start length:n - start breaks:0 abbreviated:NO];
        int maxE = MIN(sCnt, s + 6);
        for (int e = s + 2; e <= maxE && spanCount < maxSpans; ++e) {
            int end = sylPos[e];
            int wLen = e - s;
            int spanBytes = end - start;
            if (spanBytes < 2) continue;

            // 1. Multi-character words from words.bin
            Matches range = suffix.heads[spanBytes];
            if (range.start < range.end) {
                int addedW = 0;
                uint32_t lim = MIN(range.end, range.start + 28);
                for (uint32_t idx = range.start; idx < lim && addedW < 5; ++idx) {
                    const Row *r = rowAt(_bytes, _fileLen, _offsets, idx);
                    if (!r || r->textSize != 3 * wLen || r->cost > 1180) continue;
                    if (__builtin_popcountll(r->breaks) != wLen - 1) continue;
                    unichar wChars[6];
                    BOOL okCjk = YES;
                    const char *u8 = r->data + r->keySize;
                    for (int k = 0; k < wLen; ++k) {
                        const unsigned char *p = (const unsigned char *)(u8 + 3 * k);
                        if (p[0] < 0xe4 || p[0] > 0xe9) { okCjk = NO; break; }
                        wChars[k] = utf8CjkAt(u8 + 3 * k);
                    }
                    if (!okCjk) continue;
                    upsertWordSpan(outSpans, &spanCount, maxSpans, (uint8_t)s, (uint8_t)wLen, r->cost, wChars);
                    ++addedW;
                }
            }

            // 2. Supplemental 2..4-char phrases from short.qps (exact cuts + cross-cut ambiguous spans like fangan -> 方案)
            if (_short.words && wLen >= 2 && wLen <= 4 && spanBytes <= 22) {
                uint32_t subEnds = (uint32_t)((cuts >> start) & ((1ULL << (spanBytes + 1)) - 1) & ~1ULL);
                ShortList sub = {0};
                shortWalk(&_short, &sub, key + start, spanBytes, 0, subEnds, 0, 0, 0);
                int minSc = (PairFloor - 6) + (wLen - 2) * 10;
                int addedS = 0;
                for (int si = 0; si < sub.count && addedS < 4 && sub.scores[si] >= minSc; ++si) {
                    int swLen = sub.items[si]->text[3] ? 4 : (sub.items[si]->text[2] ? 3 : 2);
                    if (swLen != wLen) continue;
                    unichar wChars[6];
                    BOOL okCjk = YES;
                    for (int k = 0; k < wLen; ++k) {
                        uint16_t ch = sub.items[si]->text[k];
                        if (ch < 0x4e00 || ch > 0x9fff) { okCjk = NO; break; }
                        wChars[k] = ch;
                    }
                    if (!okCjk) continue;
                    int adjScore = MAX(0, (int)sub.scores[si] - (wLen - 2) * 9);
                    int scCost = MAX(280, (2000 - 135 * (wLen - 1)) - (adjScore * 100) / 16);
                    upsertWordSpan(outSpans, &spanCount, maxSpans, (uint8_t)s, (uint8_t)wLen, (uint16_t)MIN(scCost, 1200), wChars);
                    ++addedS;
                }
                if (wLen <= 3 && spanBytes >= 4 && spanBytes <= 15 && hasAmbiguousSyllableSpan(key + start, spanBytes)) {
                    ShortList alt = {0};
                    shortWalkFull(&_short, &alt, key + start, spanBytes, 0, 0, subEnds, 0, 0, 0, 0);
                    int addedA = 0;
                    for (int si = 0; si < alt.count && addedA < 2; ++si) {
                        int swLen = alt.items[si]->text[3] ? 4 : (alt.items[si]->text[2] ? 3 : 2);
                        if (swLen != wLen) continue;
                        if (alt.scores[si] < PairFloor + 6 + (wLen - 2) * 10) break;
                        unichar wChars[6];
                        BOOL okCjk = YES;
                        for (int k = 0; k < wLen; ++k) {
                            uint16_t ch = alt.items[si]->text[k];
                            if (ch < 0x4e00 || ch > 0x9fff) { okCjk = NO; break; }
                            wChars[k] = ch;
                        }
                        if (!okCjk) continue;
                        int adjScore = MAX(0, (int)alt.scores[si] - (wLen - 2) * 9);
                        int scCost = MAX(300, (2000 - 135 * (wLen - 1)) - (adjScore * 100) / 16);
                        upsertWordSpan(outSpans, &spanCount, maxSpans, (uint8_t)s, (uint8_t)wLen, (uint16_t)MIN(scCost, 1200), wChars);
                        ++addedA;
                    }
                }
            }
        }
    }
    return spanCount;
}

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

#if TARGET_OS_IOS || defined(QP_ENABLE_T9)
#pragma mark - T9 9-Key Pinyin Lattice Decoder (iOS & T9 Bench)

static inline char t9DigitForLetter(char ch) {
    static const char kMap[26] = {
        '2','2','2', '3','3','3', '4','4','4',
        '5','5','5', '6','6','6', '7','7','7','7',
        '8','8','8', '9','9','9','9'
    };
    return (ch >= 'a' && ch <= 'z') ? kMap[ch - 'a'] : 0;
}

static inline BOOL t9PatternMatches(char pat, char letter) {
    if (pat >= 'a' && pat <= 'z') return pat == letter;
    return t9DigitForLetter(letter) == pat;
}

static inline int t9LettersForPattern(char pat, char out[5]) {
    if (pat >= 'a' && pat <= 'z') {
        out[0] = pat; out[1] = 0; return 1;
    }
    switch (pat) {
        case '2': memcpy(out, "abc", 4); return 3;
        case '3': memcpy(out, "def", 4); return 3;
        case '4': memcpy(out, "ghi", 4); return 3;
        case '5': memcpy(out, "jkl", 4); return 3;
        case '6': memcpy(out, "mno", 4); return 3;
        case '7': memcpy(out, "pqrs", 5); return 4;
        case '8': memcpy(out, "tuv", 4); return 3;
        case '9': memcpy(out, "wxyz", 5); return 4;
        default: out[0] = 0; return 0;
    }
}

static int parseT9(NSString *input, char *seq, int *rawEnd, uint64_t *breaks) {
    if (!input.length || input.length > MaxInput * 2) return 0;
    int n = 0;
    for (NSUInteger i = 0; i < input.length; ++i) {
        unichar ch = [input characterAtIndex:i];
        if (ch >= 'A' && ch <= 'Z') ch = (unichar)(ch - 'A' + 'a');
        if ((ch >= '2' && ch <= '9') || (ch >= 'a' && ch <= 'z')) {
            if (n >= MaxInput) return 0;
            seq[n++] = (char)ch;
        } else if (ch == '\'' && n) {
            if (n < 64) *breaks |= (1ULL << n);
        } else {
            return 0;
        }
        rawEnd[n] = (int)(i + 1);
    }
    seq[n] = 0;
    return n;
}

static BOOL isPureCjkRow(const Row *r, int *outChars) {
    if (!r || !r->textSize || (r->textSize % 3) != 0) return NO;
    const unsigned char *u = (const unsigned char *)(r->data + r->keySize);
    for (int b = 0; b < r->textSize; b += 3) {
        if (u[b] < 0xe4 || u[b] > 0xe9) return NO;
    }
    *outChars = r->textSize / 3;
    return YES;
}

static int formatRowPinyin(const Row *r, int matchLen, char *out, int cap) {
    int pos = 0;
    if (r->data[0] == '~') {
        int lim = MIN((int)r->keySize - 1, matchLen);
        for (int i = 0; i < lim && pos + 2 < cap; ++i) {
            if (i > 0) out[pos++] = ' ';
            out[pos++] = r->data[1 + i];
        }
    } else {
        int lim = MIN((int)r->keySize, matchLen);
        for (int i = 0; i < lim && pos + 2 < cap; ++i) {
            if (i > 0 && (r->breaks & (1ULL << i))) out[pos++] = ' ';
            out[pos++] = r->data[i];
        }
    }
    out[pos] = 0;
    return pos;
}

enum { T9BeamCap = 42, T9MaxHan = 40, T9MaxPy = 160 };

typedef struct {
    int cost;
    int16_t lastSylId;
    uint8_t chars;
    uint8_t pyLen;
    uint8_t abbreviated;
    char text[3 * T9MaxHan];
    char py[T9MaxPy];
} T9BeamItem;

typedef struct {
    int count;
    T9BeamItem top[T9BeamCap];
} T9BeamSlot;

static int t9SegmentPriorBonus(const char *pySeg, int pySegLen, int prevLastId, int *outLastId) {
    *outLastId = prevLastId;
    if (!pySeg || pySegLen <= 0) return 0;
    int cur = prevLastId;
    int bonus = 0;
    int i = 0;
    while (i < pySegLen) {
        while (i < pySegLen && pySeg[i] == ' ') ++i;
        int s = i;
        while (i < pySegLen && pySeg[i] != ' ') ++i;
        int slen = i - s;
        if (slen <= 0 || slen > 6) continue;
        char buf[8];
        memcpy(buf, pySeg + s, (size_t)slen);
        buf[slen] = 0;
        int sid = t9PriorIdForSyllable(buf);
        if (sid >= 0) {
            if (cur >= 0) {
                bonus += t9SyllableBigramBonus(cur, sid);
            }
            cur = sid;
        } else {
            cur = -1;
        }
    }
    *outLastId = cur;
    return bonus;
}

static void t9OfferBeam(T9BeamSlot *dest, const T9BeamItem *prefix,
                        const char *utf8, int wchars,
                        const char *pySeg, int pySegLen,
                        int edgeCost, uint8_t isAbbr) {
    int nextChars = (int)prefix->chars + wchars;
    int sep = (prefix->pyLen > 0 && pySegLen > 0) ? 1 : 0;
    int nextPyLen = (int)prefix->pyLen + sep + pySegLen;
    if (wchars <= 0 || nextChars > T9MaxHan || nextPyLen >= T9MaxPy) return;
    int prevLast = prefix->chars > 0 ? (int)prefix->lastSylId : -1;
    int nextLast = -1;
    int sylBonus = isAbbr ? 0 : t9SegmentPriorBonus(pySeg, pySegLen, prevLast, &nextLast);
    int stepPenalty = prefix->chars > 0 ? (wchars == 1 ? 85 : 45) : 0;
    if (prefix->chars > 0 && sylBonus > 0) {
        stepPenalty = MAX(10, stepPenalty - MIN(68, sylBonus * 3 / 2));
    }
    int cost = prefix->cost + edgeCost + stepPenalty;
    if (dest->count == T9BeamCap && cost >= dest->top[T9BeamCap - 1].cost) return;

    T9BeamItem next;
    next.cost = cost;
    next.lastSylId = (int16_t)nextLast;
    next.chars = (uint8_t)nextChars;
    next.pyLen = (uint8_t)nextPyLen;
    next.abbreviated = (uint8_t)(prefix->abbreviated | isAbbr);
    if (prefix->chars) memcpy(next.text, prefix->text, (size_t)(3 * prefix->chars));
    memcpy(next.text + 3 * prefix->chars, utf8, (size_t)(3 * wchars));
    if (prefix->pyLen) memcpy(next.py, prefix->py, prefix->pyLen);
    if (sep) next.py[prefix->pyLen] = ' ';
    if (pySegLen > 0) memcpy(next.py + prefix->pyLen + sep, pySeg, (size_t)pySegLen);
    next.py[nextPyLen] = 0;

    int slot = 0;
    int samePy = 0;
    for (int i = 0; i < dest->count; ++i) {
        if (dest->top[i].chars == next.chars &&
            !memcmp(dest->top[i].text, next.text, (size_t)(3 * nextChars))) {
            if (cost >= dest->top[i].cost) return;
            memmove(dest->top + i, dest->top + i + 1, (size_t)(dest->count - i - 1) * sizeof(T9BeamItem));
            --dest->count;
            break;
        }
        if (!next.abbreviated && dest->top[i].pyLen == next.pyLen && cost >= dest->top[i].cost &&
            !memcmp(dest->top[i].py, next.py, next.pyLen)) {
            if (++samePy >= 4 && dest->count >= 14) return;
        }
        if (cost >= dest->top[i].cost) slot = i + 1;
    }
    int last = MIN(dest->count, T9BeamCap - 1);
    if (slot < last) {
        memmove(dest->top + slot + 1, dest->top + slot, (size_t)(last - slot) * sizeof(T9BeamItem));
    }
    dest->top[slot] = next;
    dest->count = last + 1;
}

static void t9PushPhoneticEdit(char edits[][MaxInput + 2], int *editLens, int *editCount, const char *ebuf, int elen) {
    if (elen < 4 || elen > 24 || *editCount >= 22) return;
    for (int k = 0; k < *editCount; ++k) {
        if (editLens[k] == elen && !memcmp(edits[k], ebuf, (size_t)elen)) return;
    }
    memcpy(edits[*editCount], ebuf, (size_t)elen);
    edits[*editCount][elen] = 0;
    editLens[(*editCount)++] = elen;
}

static Candidate *t9UpsertCandidate(NSMutableArray<Candidate *> *list,
                                    NSMutableDictionary<NSString *, Candidate *> *byText,
                                    NSString *text, NSString *py, NSUInteger consumed,
                                    int cost, BOOL isAbbr) {
    if (!text.length) return nil;
    Candidate *existing = byText[text];
    if (existing) {
        if (consumed > existing.consumed || (consumed == existing.consumed && cost < existing.lexicalCost)) {
            existing.consumed = consumed;
            existing.lexicalCost = cost;
            if (py.length) existing.pinyin = py;
            existing.composedInitials = isAbbr;
        }
        return existing;
    }
    Candidate *c = [Candidate new];
    c.text = text;
    c.pinyin = py;
    c.consumed = consumed;
    c.lexicalCost = cost;
    c.composedInitials = isAbbr;
    byText[text] = c;
    [list addObject:c];
    return c;
}

- (void)t9OfferPrefixCompletion:(T9BeamSlot *)beams
                          start:(int)start
                            len:(int)len
                             lo:(uint32_t)lo
                             hi:(uint32_t)hi
                        spanReq:(uint64_t)spanReq {
    if (lo >= hi || !beams[start].count || len < 1 || len > 18) return;
    int pLim = MIN(3, beams[start].count);
    int bestCost1 = INT_MAX, bestCostMulti = INT_MAX;
    const Row *best1 = NULL, *bestMulti = NULL;
    int bestMultiChars = 0;
    uint32_t scanLim = MIN(hi, lo + 160);
    for (uint32_t idx = lo; idx < scanLim; ++idx) {
        const Row *r = rowAt(_bytes, _fileLen, _offsets, idx);
        int wchars = 0;
        if (!isPureCjkRow(r, &wchars) || r->keySize < len) continue;
        if (__builtin_popcountll(r->breaks) != wchars - 1) continue;
        uint64_t prefixMask = (len < 64) ? (((1ULL << len) - 1) & ~1ULL) : ~1ULL;
        if ((r->breaks & prefixMask & spanReq) != (spanReq & prefixMask)) continue;
        int prefixSylls = 1 + __builtin_popcountll(r->breaks & prefixMask);
        if (wchars == 1 && prefixSylls == 1 && len <= 6) {
            if (r->cost < bestCost1) { bestCost1 = r->cost; best1 = r; }
        } else if (wchars >= 2 && wchars <= 4 && prefixSylls == wchars && r->keySize <= len + 4) {
            int effCost = (int)r->cost + 35 * ((int)r->keySize - len);
            if (effCost < bestCostMulti) {
                bestCostMulti = effCost;
                bestMulti = r;
                bestMultiChars = wchars;
            }
        }
    }
    char pyBuf[64];
    if (best1) {
        int pyLen = formatRowPinyin(best1, len, pyBuf, (int)sizeof(pyBuf));
        int pen = (start == 0 && len == 1) ? 140 : 260;
        for (int j = 0; j < pLim; ++j) {
            t9OfferBeam(&beams[start + len], &beams[start].top[j],
                        best1->data + best1->keySize, 1, pyBuf, pyLen, best1->cost + pen, 1);
        }
    }
    if (bestMulti) {
        int pyLen = formatRowPinyin(bestMulti, len, pyBuf, (int)sizeof(pyBuf));
        int missing = MAX(1, (int)bestMulti->keySize - len);
        int pen = 110 + 35 * missing;
        for (int j = 0; j < pLim; ++j) {
            t9OfferBeam(&beams[start + len], &beams[start].top[j],
                        bestMulti->data + bestMulti->keySize, bestMultiChars, pyBuf, pyLen, bestMulti->cost + pen, 1);
        }
    }
}

- (void)t9EmitExactRange:(Matches)range
                   start:(int)start
                     end:(int)end
                totalLen:(int)n
                  rawEnd:(const int *)rawEnd
                   beams:(T9BeamSlot *)beams
              directFull:(NSMutableArray<Candidate *> *)directFull
              directSeen:(NSMutableDictionary<NSString *, Candidate *> *)directSeen
                prefixes:(NSMutableArray<NSMutableArray<Candidate *> *> *)prefixes {
    if (range.start >= range.end) return;
    int wordsTaken = 0, charsTaken = 0, directTaken = 0, prefTaken = 0;
    int pLim = MIN(6, beams[start].count);
    char pyBuf[T9MaxPy];
    BOOL formattedPy = NO;
    int pyLen = 0;
    NSString *nsPy = nil;

    uint32_t scanEnd = MIN(range.end, range.start + ((start == 0 && end == n) ? 48 : 28));
    for (uint32_t i = range.start; i < scanEnd; ++i) {
        const Row *r = rowAt(_bytes, _fileLen, _offsets, i);
        int wchars = 0;
        if (!isPureCjkRow(r, &wchars)) continue;
        if ((r->breaks & range.required) != range.required) continue;
        if (__builtin_popcountll(r->breaks) != wchars - 1) continue;

        if (!formattedPy) {
            pyLen = formatRowPinyin(r, end - start, pyBuf, (int)sizeof(pyBuf));
            formattedPy = YES;
        }
        if (start == 0 && end == n && directTaken < 24) {
            if (!nsPy) nsPy = [NSString stringWithUTF8String:pyBuf];
            NSString *w = word(r);
            if (w.length) {
                t9UpsertCandidate(directFull, directSeen, w, nsPy, (NSUInteger)rawEnd[n], r->cost, NO);
                ++directTaken;
            }
        } else if (start == 0 && end < n && prefTaken < 6 && end <= 12) {
            if (!nsPy) nsPy = [NSString stringWithUTF8String:pyBuf];
            NSString *w = word(r);
            if (w.length) {
                Candidate *pc = [Candidate new];
                pc.text = w;
                pc.pinyin = nsPy;
                pc.consumed = (NSUInteger)rawEnd[end];
                pc.lexicalCost = r->cost;
                [prefixes[(NSUInteger)end] addObject:pc];
                ++prefTaken;
            }
        }

        if (wchars == 1 && charsTaken >= 5) continue;
        if (wchars > 1 && wordsTaken >= 6) continue;
        if (wchars == 1) ++charsTaken;
        else ++wordsTaken;

        int beamParents = (wchars == 1 && charsTaken > 2) ? MIN(2, pLim) : pLim;
        for (int j = 0; j < beamParents; ++j) {
            t9OfferBeam(&beams[end], &beams[start].top[j],
                        r->data + r->keySize, wchars, pyBuf, pyLen, r->cost, 0);
        }
        // Supplement multi-word T9 sentence DP beams with calibrated 2-char words from short.qps
        if ((start > 0 || end < n) && wordsTaken == 1 && _short.words && wchars == 2 &&
            (end - start) >= 2 && (end - start) <= 12 && r->breaks < (1ULL << (end - start))) {
            ShortList slist = {0};
            shortWalk(&_short, &slist, r->data, end - start, 0,
                      (uint32_t)(r->breaks | (1ULL << (end - start))), 0, 0, 0);
            int slim = MIN(2, slist.count);
            for (int wi = 0; wi < slim; ++wi) {
                if (slist.scores[wi] < PairFloor) break;
                NSString *sw = shortText(slist.items[wi]);
                const char *su8 = sw.UTF8String;
                if (!su8 || sw.length != 2) continue;
                int scost = MAX(180, 1865 - (slist.scores[wi] * 100) / 16);
                for (int j = 0; j < MIN(3, pLim); ++j) {
                    t9OfferBeam(&beams[end], &beams[start].top[j],
                                su8, 2, pyBuf, pyLen, scost, 0);
                }
            }
        }
        if (wordsTaken >= 6 && charsTaken >= 5 && (start > 0 || end < n || directTaken >= 24)) break;
    }
}

- (void)t9WalkFullFrom:(int)start
                offset:(int)offset
               firstCh:(int)firstCh
                    lo:(uint32_t)lo
                    hi:(uint32_t)hi
              required:(uint64_t)required
                   seq:(const char *)seq
              totalLen:(int)n
                breaks:(uint64_t)breaks
                rawEnd:(const int *)rawEnd
                 beams:(T9BeamSlot *)beams
            directFull:(NSMutableArray<Candidate *> *)directFull
            directSeen:(NSMutableDictionary<NSString *, Candidate *> *)directSeen
              prefixes:(NSMutableArray<NSMutableArray<Candidate *> *> *)prefixes {
    int maxSpan = MIN(24, n - start);
    if (offset >= maxSpan || lo >= hi) return;

    if (offset >= 2 && (hi - lo) <= 16) {
        int pLim = MIN(5, beams[start].count);
        char pyBuf[T9MaxPy];
        for (uint32_t i = lo; i < hi; ++i) {
            const Row *r = rowAt(_bytes, _fileLen, _offsets, i);
            int wchars = 0;
            if (!isPureCjkRow(r, &wchars)) continue;
            int klen = r->keySize;
            if (klen <= offset || r->data[0] < 'a' || r->data[0] > 'z') continue;
            int matchLim = MIN(klen, maxSpan);
            BOOL match = YES;
            for (int k = offset; k < matchLim; ++k) {
                if (!t9PatternMatches(seq[start + k], r->data[k])) { match = NO; break; }
            }
            if (!match) continue;
            if (klen <= maxSpan) {
                int end = start + klen;
                uint64_t spanReq = (klen < 64)
                    ? ((breaks >> start) & ((1ULL << klen) - 1) & ~1ULL)
                    : ((breaks >> start) & ~1ULL);
                if ((r->breaks & spanReq) != spanReq) continue;
                if (__builtin_popcountll(r->breaks) != wchars - 1) continue;
                int pyLen = formatRowPinyin(r, klen, pyBuf, (int)sizeof(pyBuf));
                NSString *nsPy = nil;
                if (start == 0 && end == n) {
                    nsPy = [NSString stringWithUTF8String:pyBuf];
                    t9UpsertCandidate(directFull, directSeen, word(r), nsPy, (NSUInteger)rawEnd[n], r->cost, NO);
                } else if (start == 0 && end < n && end <= 12 && prefixes[(NSUInteger)end].count < 6) {
                    nsPy = [NSString stringWithUTF8String:pyBuf];
                    Candidate *pc = [Candidate new];
                    pc.text = word(r);
                    pc.pinyin = nsPy;
                    pc.consumed = (NSUInteger)rawEnd[end];
                    pc.lexicalCost = r->cost;
                    [prefixes[(NSUInteger)end] addObject:pc];
                }
                for (int j = 0; j < pLim; ++j) {
                    t9OfferBeam(&beams[end], &beams[start].top[j],
                                r->data + r->keySize, wchars, pyBuf, pyLen, r->cost, 0);
                }
            } else if (start + maxSpan == n && maxSpan <= 8 && (wchars == 1 || (wchars == 2 && klen <= maxSpan + 4))) {
                uint64_t spanReq = (breaks >> start) & ((1ULL << maxSpan) - 1) & ~1ULL;
                uint64_t prefMask = ((1ULL << maxSpan) - 1) & ~1ULL;
                if ((r->breaks & prefMask & spanReq) != (spanReq & prefMask)) continue;
                int prefSylls = 1 + __builtin_popcountll(r->breaks & prefMask);
                if (prefSylls == wchars) {
                    int pyLen = formatRowPinyin(r, maxSpan, pyBuf, (int)sizeof(pyBuf));
                    for (int j = 0; j < MIN(2, pLim); ++j) {
                        t9OfferBeam(&beams[n], &beams[start].top[j],
                                    r->data + r->keySize, wchars, pyBuf, pyLen, r->cost + 430, 1);
                    }
                }
            }
        }
        return;
    }

    uint64_t nextReq = required;
    if (offset > 0 && (breaks & (1ULL << (start + offset)))) {
        nextReq |= (1ULL << offset);
    }
    char letters[5];
    int lcount = t9LettersForPattern(seq[start + offset], letters);
    int end = start + offset + 1;

    for (int li = 0; li < lcount; ++li) {
        int ch = (unsigned char)letters[li];
        uint32_t subLo, subHi, exactEnd;
        if (offset == 0) {
            int c0 = ch - 'a';
            subLo = _alphaBounds[c0];
            subHi = _alphaBounds[c0 + 1];
            exactEnd = _alphaExactEnd[c0];
        } else if (offset == 1) {
            int c0 = firstCh - 'a', c1 = ch - 'a';
            subLo = _digraphBounds[c0][c1];
            subHi = _digraphBounds[c0][c1 + 1];
            if (subLo >= subHi) continue;
            exactEnd = lowerAt(_bytes, _fileLen, _offsets, subLo, subHi, 2, 1);
        } else {
            subLo = lowerAt(_bytes, _fileLen, _offsets, lo, hi, offset, ch);
            if (subLo >= hi) continue;
            subHi = lowerAt(_bytes, _fileLen, _offsets, subLo, hi, offset, ch + 1);
            if (subLo >= subHi) continue;
            exactEnd = lowerAt(_bytes, _fileLen, _offsets, subLo, subHi, offset + 1, 1);
        }

        if (subLo < exactEnd) {
            Matches exact = {subLo, exactEnd, nextReq};
            [self t9EmitExactRange:exact
                             start:start
                               end:end
                          totalLen:n
                            rawEnd:rawEnd
                             beams:beams
                        directFull:directFull
                        directSeen:directSeen
                          prefixes:prefixes];
        }
        if (end < n && offset + 1 < maxSpan && exactEnd < subHi) {
            [self t9WalkFullFrom:start
                          offset:offset + 1
                         firstCh:(offset == 0 ? ch : firstCh)
                              lo:exactEnd
                              hi:subHi
                        required:nextReq
                             seq:seq
                        totalLen:n
                          breaks:breaks
                          rawEnd:rawEnd
                           beams:beams
                      directFull:directFull
                      directSeen:directSeen
                        prefixes:prefixes];
        } else if (end == n && exactEnd < subHi && (offset + 1) <= 18) {
            [self t9OfferPrefixCompletion:beams
                                    start:start
                                      len:offset + 1
                                       lo:exactEnd
                                       hi:subHi
                                  spanReq:nextReq];
        }
    }
}

- (void)t9WalkAbbrFrom:(int)start
                offset:(int)offset
                    lo:(uint32_t)lo
                    hi:(uint32_t)hi
                   seq:(const char *)seq
              totalLen:(int)n
                breaks:(uint64_t)breaks
                rawEnd:(const int *)rawEnd
                 beams:(T9BeamSlot *)beams
            directFull:(NSMutableArray<Candidate *> *)directFull
            directSeen:(NSMutableDictionary<NSString *, Candidate *> *)directSeen {
    int maxSpan = MIN(12, n - start);
    if (offset >= maxSpan || lo >= hi) return;
    if (offset > 0 && (breaks & (1ULL << (start + offset)))) {
        // Explicit apostrophe separates syllables, not multi-initial '~' abbreviations.
        return;
    }

    if (offset >= 2 && (hi - lo) <= 16) {
        int pLim = MIN(3, beams[start].count);
        char pyBuf[T9MaxPy];
        for (uint32_t i = lo; i < hi; ++i) {
            const Row *r = rowAt(_bytes, _fileLen, _offsets, i);
            int wchars = 0;
            if (!isPureCjkRow(r, &wchars) || r->data[0] != '~') continue;
            int alen = (int)r->keySize - 1;
            if (alen <= offset || alen > maxSpan || alen < 2) continue;
            uint64_t interiorBreaks = (alen < 64)
                ? ((breaks >> start) & ((1ULL << alen) - 1) & ~1ULL)
                : ((breaks >> start) & ~1ULL);
            if (interiorBreaks) continue;
            BOOL match = YES;
            for (int k = offset; k < alen; ++k) {
                if (!t9PatternMatches(seq[start + k], r->data[1 + k])) { match = NO; break; }
            }
            if (!match) continue;
            int end = start + alen;
            int pyLen = formatRowPinyin(r, alen, pyBuf, (int)sizeof(pyBuf));
            int abbrCost = r->cost + (alen == 2 ? 520 : (alen == 3 ? 340 : 220));
            if (start == 0 && end == n) {
                NSString *nsPy = [NSString stringWithUTF8String:pyBuf];
                t9UpsertCandidate(directFull, directSeen, word(r), nsPy, (NSUInteger)rawEnd[n], abbrCost, YES);
            }
            for (int j = 0; j < pLim; ++j) {
                t9OfferBeam(&beams[end], &beams[start].top[j],
                            r->data + r->keySize, wchars, pyBuf, pyLen, abbrCost, 1);
            }
        }
        return;
    }

    char letters[5];
    int lcount = t9LettersForPattern(seq[start + offset], letters);
    int end = start + offset + 1;
    int depth = offset + 1; // Row starts with '~' at data[0]

    for (int li = 0; li < lcount; ++li) {
        int ch = (unsigned char)letters[li];
        uint32_t subLo, subHi, exactEnd;
        if (offset == 0) {
            int c0 = ch - 'a';
            subLo = _abbrBounds[c0];
            subHi = _abbrBounds[c0 + 1];
            if (subLo >= subHi) continue;
            exactEnd = lowerAt(_bytes, _fileLen, _offsets, subLo, subHi, 2, 1);
        } else {
            subLo = lowerAt(_bytes, _fileLen, _offsets, lo, hi, depth, ch);
            if (subLo >= hi) continue;
            subHi = lowerAt(_bytes, _fileLen, _offsets, subLo, hi, depth, ch + 1);
            if (subLo >= subHi) continue;
            exactEnd = lowerAt(_bytes, _fileLen, _offsets, subLo, subHi, depth + 1, 1);
        }

        if (offset >= 1 && subLo < exactEnd) {
            int alen = offset + 1;
            int abbrPenalty = (alen == 2 ? 520 : (alen == 3 ? 340 : 220));
            int taken = 0;
            int pLim = MIN(3, beams[start].count);
            char pyBuf[T9MaxPy];
            BOOL formatted = NO;
            int pyLen = 0;
            NSString *nsPy = nil;
            uint32_t lim = MIN(exactEnd, subLo + 8);
            for (uint32_t idx = subLo; idx < lim && taken < 4; ++idx) {
                const Row *r = rowAt(_bytes, _fileLen, _offsets, idx);
                int wchars = 0;
                if (!isPureCjkRow(r, &wchars)) continue;
                if (!formatted) {
                    pyLen = formatRowPinyin(r, alen, pyBuf, (int)sizeof(pyBuf));
                    formatted = YES;
                }
                int abbrCost = r->cost + abbrPenalty;
                if (start == 0 && end == n) {
                    if (!nsPy) nsPy = [NSString stringWithUTF8String:pyBuf];
                    t9UpsertCandidate(directFull, directSeen, word(r), nsPy, (NSUInteger)rawEnd[n], abbrCost, YES);
                }
                for (int j = 0; j < pLim; ++j) {
                    t9OfferBeam(&beams[end], &beams[start].top[j],
                                r->data + r->keySize, wchars, pyBuf, pyLen, abbrCost, 1);
                }
                ++taken;
            }
        }
        if (end < n && offset + 1 < maxSpan && exactEnd < subHi) {
            [self t9WalkAbbrFrom:start
                          offset:offset + 1
                              lo:exactEnd
                              hi:subHi
                             seq:seq
                        totalLen:n
                          breaks:breaks
                          rawEnd:rawEnd
                           beams:beams
                      directFull:directFull
                      directSeen:directSeen];
        }
    }
}

- (void)t9ShortWalkSeq:(const char *)seq
              totalLen:(int)n
                   pos:(int)pos
                 depth:(int)depth
                breaks:(uint64_t)breaks
              initials:(uint32_t)initials
                  mask:(uint32_t)mask
                 slots:(uint32_t)slots
             wildcards:(int)wildcards
                 pyAcc:(char *)pyAcc
                 pyPos:(int)pyPos
                rawEnd:(const int *)rawEnd
                 beams:(T9BeamSlot *)beams
            directFull:(NSMutableArray<Candidate *> *)directFull
            directSeen:(NSMutableDictionary<NSString *, Candidate *> *)directSeen
                budget:(int *)budget {
    if (*budget <= 0 || depth >= 4 || n - pos > 6 * (4 - depth)) return;
    int maxLen = MIN(6, n - pos);

    // 1. Exact full syllables matching seq[pos .. pos+len-1]
    for (int si = 0; si < _t9SoundCount; ++si) {
        const T9Sound *ts = &_t9Sounds[si];
        int slen = ts->len;
        if (slen > maxLen) continue;
        if (slen == 1 && ts->py[0] != 'a' && ts->py[0] != 'e' && ts->py[0] != 'o') continue;
        BOOL ok = YES;
        for (int k = 0; k < slen; ++k) {
            if (k > 0 && (breaks & (1ULL << (pos + k)))) { ok = NO; break; }
            if (!t9PatternMatches(seq[pos + k], ts->py[k])) { ok = NO; break; }
        }
        if (!ok) continue;
        int nextPos = pos + slen;
        uint32_t nextInit = (initials << 5) | ts->initial;
        uint32_t nextMask = mask | (63u << (depth * 6));
        uint32_t nextSlots = slots | ((uint32_t)ts->slot << (depth * 6));
        int sep = pyPos > 0 ? 1 : 0;
        if (pyPos + sep + slen >= T9MaxPy) continue;
        if (sep) pyAcc[pyPos] = ' ';
        memcpy(pyAcc + pyPos + sep, ts->py, (size_t)slen);
        pyAcc[pyPos + sep + slen] = 0;

        if (nextPos < n) {
            [self t9ShortWalkSeq:seq totalLen:n pos:nextPos depth:depth + 1 breaks:breaks
                        initials:nextInit mask:nextMask slots:nextSlots wildcards:wildcards
                           pyAcc:pyAcc pyPos:pyPos + sep + slen rawEnd:rawEnd beams:beams
                      directFull:directFull directSeen:directSeen budget:budget];
        } else if (depth >= 1) {
            --(*budget);
            ShortList list = {0};
            shortMatches(&_short, &list, nextInit, depth + 1, nextMask, nextSlots);
            if (!list.count) continue;
            NSString *nsPy = [NSString stringWithUTF8String:pyAcc];
            T9BeamItem empty = {0};
            int lim = MIN(wildcards ? 3 : 6, list.count);
            for (int wi = 0; wi < lim; ++wi) {
                if (wildcards && list.scores[wi] < PairFloor) break;
                NSString *w = shortText(list.items[wi]);
                int baseCost = MAX(180, 1865 - (list.scores[wi] * 100) / 16);
                int cost = baseCost + wildcards * 360;
                t9UpsertCandidate(directFull, directSeen, w, nsPy, (NSUInteger)rawEnd[n], cost, wildcards > 0);
                const char *u8 = w.UTF8String;
                if (u8) {
                    t9OfferBeam(&beams[n], &empty, u8, (int)w.length,
                                pyAcc, pyPos + sep + slen, cost, (uint8_t)(wildcards > 0));
                }
            }
        }
    }

    // 2. Single-character initial wildcard at seq[pos] (for pure/mixed abbreviations up to 4 chars, n <= 8)
    if (n <= 8 && !breaks && wildcards < 4 && *budget > 0) {
        char letters[5];
        int lcount = t9LettersForPattern(seq[pos], letters);
        for (int li = 0; li < lcount; ++li) {
            char ch = letters[li];
            if (ch == 'i' || ch == 'u' || ch == 'v') continue;
            uint32_t initCode = (uint32_t)(ch - 'a' + 1);
            uint32_t nextInit = (initials << 5) | initCode;
            int sep = pyPos > 0 ? 1 : 0;
            if (pyPos + sep + 1 >= T9MaxPy) continue;
            if (sep) pyAcc[pyPos] = ' ';
            pyAcc[pyPos + sep] = ch;
            pyAcc[pyPos + sep + 1] = 0;
            int nextPos = pos + 1;
            if (nextPos < n) {
                [self t9ShortWalkSeq:seq totalLen:n pos:nextPos depth:depth + 1 breaks:breaks
                            initials:nextInit mask:mask slots:slots wildcards:wildcards + 1
                               pyAcc:pyAcc pyPos:pyPos + sep + 1 rawEnd:rawEnd beams:beams
                          directFull:directFull directSeen:directSeen budget:budget];
            } else if (depth >= 1) {
                --(*budget);
                ShortList list = {0};
                shortMatches(&_short, &list, nextInit, depth + 1, mask, slots);
                if (!list.count) continue;
                NSString *nsPy = [NSString stringWithUTF8String:pyAcc];
                T9BeamItem empty = {0};
                int lim = MIN(3, list.count);
                for (int wi = 0; wi < lim; ++wi) {
                    if (list.scores[wi] < 124) break;
                    NSString *w = shortText(list.items[wi]);
                    int baseCost = MAX(220, 1865 - (list.scores[wi] * 100) / 16);
                    int cost = baseCost + (wildcards + 1) * 360;
                    t9UpsertCandidate(directFull, directSeen, w, nsPy, (NSUInteger)rawEnd[n], cost, YES);
                    const char *u8 = w.UTF8String;
                    if (u8) {
                        t9OfferBeam(&beams[n], &empty, u8, (int)w.length,
                                    pyAcc, pyPos + sep + 1, cost, 1);
                    }
                }
            }
        }
    }
}

- (void)t9InjectShortSpansAt:(int)start
                         seq:(const char *)seq
                    totalLen:(int)n
                      breaks:(uint64_t)breaks
                 matchCounts:(const int *)mCounts
                    matchIds:(const int (*)[28])mIds
                       beams:(T9BeamSlot *)beams {
    (void)seq;
    if (!_short.words || !beams[start].count || start >= n - 2) return;
    const int c1 = MIN(10, mCounts[start]);
    if (c1 <= 0) return;
    const int pLim = MIN(4, beams[start].count);
    char pyPair[16];
    for (int i1 = 0; i1 < c1; ++i1) {
        const T9Sound *s1 = &_t9Sounds[mIds[start][i1]];
        const int mid = start + s1->len;
        if (mid >= n) continue;
        const int c2 = MIN(10, mCounts[mid]);
        const int u1 = (s1->priorId >= 0) ? (int)(start == 0 ? kT9SylStartCost[s1->priorId] : kT9SylUniCost[s1->priorId]) : 85;
        for (int i2 = 0; i2 < c2; ++i2) {
            const T9Sound *s2 = &_t9Sounds[mIds[mid][i2]];
            const int end = mid + s2->len;
            if (end > n || (start == 0 && end == n)) continue;
            if (end < n && (breaks & (1ULL << mid)) == 0 && s1->len == 1 && s2->len == 1) continue;
            const int u2 = (s2->priorId >= 0) ? (int)kT9SylUniCost[s2->priorId] : 85;
            const int bi = (s1->priorId >= 0 && s2->priorId >= 0) ? t9SyllableBigramBonus(s1->priorId, s2->priorId) : 0;
            if (u1 + u2 - 2 * bi > 116) continue;
            uint32_t pairInit = (s1->initial << 5) | s2->initial;
            uint32_t pairMask = 63u | (63u << 6);
            uint32_t pairSlots = (uint32_t)s1->slot | ((uint32_t)s2->slot << 6);
            ShortList slist = {0};
            shortMatches(&_short, &slist, pairInit, 2, pairMask, pairSlots);
            if (!slist.count || slist.scores[0] < PairFloor + 2) continue;
            memcpy(pyPair, s1->py, (size_t)s1->len);
            pyPair[s1->len] = ' ';
            memcpy(pyPair + s1->len + 1, s2->py, (size_t)s2->len);
            int pyLen = s1->len + 1 + s2->len;
            pyPair[pyLen] = 0;
            int slim = MIN(2, slist.count);
            for (int wi = 0; wi < slim; ++wi) {
                if (slist.scores[wi] < PairFloor + 2) break;
                char u8[6];
                uint16_t ch0 = slist.items[wi]->text[0], ch1 = slist.items[wi]->text[1];
                if (ch0 < 0x4e00 || ch0 > 0x9fff || ch1 < 0x4e00 || ch1 > 0x9fff || slist.items[wi]->text[2] != 0)
                    continue;
                u8[0] = (char)(0xe0 | (ch0 >> 12)); u8[1] = (char)(0x80 | ((ch0 >> 6) & 63)); u8[2] = (char)(0x80 | (ch0 & 63));
                u8[3] = (char)(0xe0 | (ch1 >> 12)); u8[4] = (char)(0x80 | ((ch1 >> 6) & 63)); u8[5] = (char)(0x80 | (ch1 & 63));
                int scost = MAX(185, 1865 - ((int)slist.scores[wi] * 100) / 16);
                for (int j = 0; j < pLim; ++j) {
                    t9OfferBeam(&beams[end], &beams[start].top[j], u8, 2, pyPair, pyLen, scost, 0);
                }
            }
            // Also inject high-frequency 3-syllable short.qps phrases (e.g. 没问题, 不知道, 为什么, 小程序) inside multi-word T9 sentences!
            if (end < n && i1 < 6 && i2 < 6 && u1 + u2 - 2 * bi <= 92) {
                const int c3 = MIN(5, mCounts[end]);
                char pyTri[24];
                for (int i3 = 0; i3 < c3; ++i3) {
                    const T9Sound *s3 = &_t9Sounds[mIds[end][i3]];
                    const int end3 = end + s3->len;
                    if (end3 > n || (start == 0 && end3 == n)) continue;
                    const int u3 = (s3->priorId >= 0) ? (int)kT9SylUniCost[s3->priorId] : 85;
                    const int bi23 = (s2->priorId >= 0 && s3->priorId >= 0) ? t9SyllableBigramBonus(s2->priorId, s3->priorId) : 0;
                    if (u1 + u2 + u3 - 2 * (bi + bi23) > 152) continue;
                    uint32_t triInit = (pairInit << 5) | s3->initial;
                    uint32_t triMask = pairMask | (63u << 12);
                    uint32_t triSlots = pairSlots | ((uint32_t)s3->slot << 12);
                    ShortList tlist = {0};
                    shortMatches(&_short, &tlist, triInit, 3, triMask, triSlots);
                    if (!tlist.count || tlist.scores[0] < PairFloor + 12) continue;
                    uint16_t ch0 = tlist.items[0]->text[0], ch1 = tlist.items[0]->text[1], ch2 = tlist.items[0]->text[2];
                    if (ch0 < 0x4e00 || ch0 > 0x9fff || ch1 < 0x4e00 || ch1 > 0x9fff ||
                        ch2 < 0x4e00 || ch2 > 0x9fff || tlist.items[0]->text[3] != 0)
                        continue;
                    memcpy(pyTri, pyPair, (size_t)pyLen);
                    pyTri[pyLen] = ' ';
                    memcpy(pyTri + pyLen + 1, s3->py, (size_t)s3->len);
                    int pyLen3 = pyLen + 1 + s3->len;
                    pyTri[pyLen3] = 0;
                    char u8t[9];
                    u8t[0] = (char)(0xe0 | (ch0 >> 12)); u8t[1] = (char)(0x80 | ((ch0 >> 6) & 63)); u8t[2] = (char)(0x80 | (ch0 & 63));
                    u8t[3] = (char)(0xe0 | (ch1 >> 12)); u8t[4] = (char)(0x80 | ((ch1 >> 6) & 63)); u8t[5] = (char)(0x80 | (ch1 & 63));
                    u8t[6] = (char)(0xe0 | (ch2 >> 12)); u8t[7] = (char)(0x80 | ((ch2 >> 6) & 63)); u8t[8] = (char)(0x80 | (ch2 & 63));
                    int adjSc3 = MAX(0, (int)tlist.scores[0] - 9);
                    int scost3 = MAX(220, 1730 - (adjSc3 * 100) / 16);
                    for (int j = 0; j < pLim; ++j) {
                        t9OfferBeam(&beams[end3], &beams[start].top[j], u8t, 3, pyTri, pyLen3, scost3, 0);
                    }
                }
            }
        }
    }
}

static const char *t9AdjacentDigits(char d) {
    switch (d) {
        case '2': return "35";
        case '3': return "26";
        case '4': return "57";
        case '5': return "2468";
        case '6': return "359";
        case '7': return "48";
        case '8': return "579";
        case '9': return "68";
        default:  return "";
    }
}

- (int)t9MinSyllableChainCost:(const char *)s length:(int)len {
    if (len < 2 || len > 24 || _t9SoundCount <= 0) return INT_MAX;
    int dpCost[25];
    int16_t dpPrevId[25];
    dpCost[0] = 0;
    dpPrevId[0] = -1;
    for (int i = 1; i <= len; ++i) { dpCost[i] = INT_MAX; dpPrevId[i] = -1; }
    for (int p = 0; p < len; ++p) {
        if (dpCost[p] == INT_MAX) continue;
        for (int si = 0; si < _t9SoundCount; ++si) {
            const T9Sound *ts = &_t9Sounds[si];
            int slen = ts->len;
            if (p + slen > len) continue;
            if (slen == 1 && ts->py[0] != 'a' && ts->py[0] != 'e' && ts->py[0] != 'o') continue;
            BOOL ok = YES;
            for (int k = 0; k < slen; ++k) {
                if (s[p + k] != ts->t9[k]) { ok = NO; break; }
            }
            if (!ok) continue;
            int u = (ts->priorId >= 0) ? (int)(p == 0 ? kT9SylStartCost[ts->priorId] : kT9SylUniCost[ts->priorId]) : 92;
            int bi = (p > 0 && dpPrevId[p] >= 0 && ts->priorId >= 0) ? t9SyllableBigramBonus(dpPrevId[p], ts->priorId) : 0;
            int nc = dpCost[p] + MAX(8, u - 2 * bi);
            if (nc < dpCost[p + slen]) {
                dpCost[p + slen] = nc;
                dpPrevId[p + slen] = ts->priorId;
            }
        }
    }
    return dpCost[len];
}

- (NSArray<Candidate *> *)lookupT9:(NSString *)input {
    char seq[MaxInput + 1] = {0};
    int rawEnd[MaxInput + 1] = {0};
    uint64_t breaks = 0;
    int n = parseT9(input, seq, rawEnd, &breaks);
    if (!n) return @[];
    if (n < 64) breaks &= ~(1ULL << n); // Trailing apostrophe marks end of current prefix, not an interior split.

    T9BeamSlot *beams = (T9BeamSlot *)calloc((size_t)(n + 1), sizeof(T9BeamSlot));
    if (!beams) return @[];
    beams[0].count = 1;

    NSMutableArray<Candidate *> *directFull = [NSMutableArray arrayWithCapacity:32];
    NSMutableDictionary<NSString *, Candidate *> *directSeen = [NSMutableDictionary dictionaryWithCapacity:32];
    NSMutableArray<NSMutableArray<Candidate *> *> *prefixes = [NSMutableArray arrayWithCapacity:(NSUInteger)(n + 1)];
    for (int i = 0; i <= n; ++i) [prefixes addObject:[NSMutableArray array]];

    // Single-digit fast path: rank the most frequent character of every valid Mandarin syllable
    // whose initial maps to this T9 key (e.g. '6' -> 你, 没, 那, 吗, 们, 能, 哦...).
    if (n == 1) {
        T9BeamItem empty = {0};
        for (int si = 0; si < _t9SoundCount; ++si) {
            const T9Sound *ts = &_t9Sounds[si];
            if (!t9PatternMatches(seq[0], ts->py[0])) continue;
            uint32_t idx = [self firstIndex:ts->py length:ts->len];
            for (uint32_t k = idx; k < MIN(_count, idx + 6); ++k) {
                const Row *r = rowAt(_bytes, _fileLen, _offsets, k);
                int wchars = 0;
                if (!r || r->keySize != ts->len || memcmp(r->data, ts->py, ts->len)) break;
                if (!isPureCjkRow(r, &wchars) || wchars != 1 || r->breaks) continue;
                NSString *nsPy = [NSString stringWithUTF8String:ts->py];
                t9UpsertCandidate(directFull, directSeen, word(r), nsPy, (NSUInteger)rawEnd[1], r->cost, NO);
                t9OfferBeam(&beams[1], &empty, r->data + r->keySize, 1, ts->py, ts->len, r->cost, 0);
            }
        }
    }

    if (_short.words && _t9SoundCount > 0 && n >= 2 && n <= 16) {
        char pyAcc[T9MaxPy] = {0};
        int budget = 240;
        [self t9ShortWalkSeq:seq totalLen:n pos:0 depth:0 breaks:breaks
                    initials:0 mask:0 slots:0 wildcards:0 pyAcc:pyAcc pyPos:0
                      rawEnd:rawEnd beams:beams directFull:directFull directSeen:directSeen budget:&budget];
    }

    int spanMatchCounts[MaxInput + 1] = {0};
    int spanMatchIds[MaxInput + 1][28];
    const BOOL useSpanShort = (_short.words && _t9SoundCount > 0 && n >= 5 && n <= 28);
    if (useSpanShort) {
        for (int p = 0; p < n; ++p) {
            int costs[28];
            int cnt = 0;
            for (int si = 0; si < _t9SoundCount; ++si) {
                const T9Sound *ts = &_t9Sounds[si];
                int slen = ts->len;
                if (p + slen > n) continue;
                if (slen == 1 && ts->py[0] != 'a' && ts->py[0] != 'e' && ts->py[0] != 'o') continue;
                BOOL ok = YES;
                for (int k = 0; k < slen; ++k) {
                    if (k > 0 && (breaks & (1ULL << (p + k)))) { ok = NO; break; }
                    if (!t9PatternMatches(seq[p + k], ts->py[k])) { ok = NO; break; }
                }
                if (!ok) continue;
                int c = (ts->priorId >= 0) ? (int)(p == 0 ? kT9SylStartCost[ts->priorId] : kT9SylUniCost[ts->priorId]) : 95;
                if (cnt == 28 && c >= costs[27]) continue;
                int ins = (cnt < 28) ? cnt++ : 27;
                while (ins > 0 && costs[ins - 1] > c) {
                    costs[ins] = costs[ins - 1];
                    spanMatchIds[p][ins] = spanMatchIds[p][ins - 1];
                    --ins;
                }
                costs[ins] = c;
                spanMatchIds[p][ins] = si;
            }
            spanMatchCounts[p] = cnt;
        }
    }

    for (int start = 0; start < n; ++start) {
        if (!beams[start].count) continue;
        if (useSpanShort) {
            [self t9InjectShortSpansAt:start seq:seq totalLen:n breaks:breaks
                           matchCounts:spanMatchCounts matchIds:spanMatchIds beams:beams];
        }
        [self t9WalkFullFrom:start offset:0 firstCh:0 lo:0 hi:_count required:0
                         seq:seq totalLen:n breaks:breaks rawEnd:rawEnd
                       beams:beams directFull:directFull directSeen:directSeen prefixes:prefixes];
        if (n - start >= 2) {
            [self t9WalkAbbrFrom:start offset:0 lo:0 hi:_count
                             seq:seq totalLen:n breaks:breaks rawEnd:rawEnd
                           beams:beams directFull:directFull directSeen:directSeen];
        }
    }

    BOOL hasExactFull = NO;
    for (int i = 0; i < beams[n].count; ++i) {
        if (beams[n].top[i].abbreviated == 0) { hasExactFull = YES; break; }
    }
    for (Candidate *dc in directFull) {
        if (!dc.composedInitials) { hasExactFull = YES; break; }
    }

    NSMutableArray<Candidate *> *fullPool = [NSMutableArray arrayWithCapacity:48];
    NSMutableDictionary<NSString *, Candidate *> *seen = [NSMutableDictionary dictionaryWithCapacity:64];

    for (int i = 0; i < beams[n].count; ++i) {
        const T9BeamItem *b = &beams[n].top[i];
        // When an exact full-pinyin reading covers the input, penalize abbreviated/prefix completions
        // so speculative longer completions (e.g. '标准化' on 6-digit 'bianyi') never displace exact words.
        int adjCost = b->cost + ((hasExactFull && b->abbreviated) ? 260 : 0);
        NSString *text = [[NSString alloc] initWithBytes:b->text length:(NSUInteger)(3 * b->chars) encoding:NSUTF8StringEncoding];
        NSString *py = [[NSString alloc] initWithBytes:b->py length:b->pyLen encoding:NSUTF8StringEncoding];
        if (text.length == (NSUInteger)b->chars) {
            t9UpsertCandidate(fullPool, seen, text, py, (NSUInteger)rawEnd[n], adjCost, b->abbreviated != 0);
        }
    }
    for (Candidate *dc in directFull) {
        int adjCost = dc.lexicalCost + ((hasExactFull && dc.composedInitials) ? 260 : 0);
        Candidate *ins = t9UpsertCandidate(fullPool, seen, dc.text, dc.pinyin, dc.consumed, adjCost, dc.composedInitials);
        if (ins && dc.corrected) ins.corrected = YES;
    }

    // Classic T9 phonetic confusable recall (z/c/s <-> zh/ch/sh, an/en/in/ian/uan <-> ang/eng/ing/iang/uang = +-'4'; n <-> l = '6' <-> '5')
    // + Touchscreen 3x3 adjacent 9-key fat-finger tolerance when no clean full-syllable parse exists or path cost is fragmented!
    if (!_disableCorrections && _short.words && _t9SoundCount > 0 && n >= 4 && n <= 24) {
        char edits[24][MaxInput + 2];
        int editLens[24];
        uint8_t editIsAdj[24] = {0};
        int editCount = 0;
        if (!breaks && n <= 15) {
            // 1. Delete '4' ('h'/'g') after '9'(z)/'2'(c)/'7'(s) or '26'/'36'/'46' (-n + g)
            for (int i = 1; i < n && editCount < 5; ++i) {
                if (seq[i] != '4') continue;
                BOOL retro = (seq[i - 1] == '9' || seq[i - 1] == '2' || seq[i - 1] == '7');
                BOOL nasal = (i >= 2 && seq[i - 1] == '6' && (seq[i - 2] == '2' || seq[i - 2] == '3' || seq[i - 2] == '4'));
                if (!retro && !nasal) continue;
                char tmp[MaxInput + 2];
                memcpy(tmp, seq, (size_t)i);
                memcpy(tmp + i, seq + i + 1, (size_t)(n - i - 1));
                t9PushPhoneticEdit(edits, editLens, &editCount, tmp, n - 1);
            }
            // 2. Insert '4' ('h'/'g') after '9'/'2'/'7' or after '26'/'36'/'46'
            for (int i = 0; i < n && editCount < 10; ++i) {
                BOOL retro = (seq[i] == '9' || seq[i] == '2' || seq[i] == '7') && (i + 1 >= n || seq[i + 1] != '4');
                BOOL nasal = (i >= 1 && seq[i] == '6' && (seq[i - 1] == '2' || seq[i - 1] == '3' || seq[i - 1] == '4')) &&
                             (i + 1 >= n || seq[i + 1] != '4');
                if (!retro && !nasal) continue;
                char tmp[MaxInput + 2];
                memcpy(tmp, seq, (size_t)(i + 1));
                tmp[i + 1] = '4';
                memcpy(tmp + i + 2, seq + i + 1, (size_t)(n - i - 1));
                t9PushPhoneticEdit(edits, editLens, &editCount, tmp, n + 1);
            }
        }
        // 3. Initial n('6') <-> l('5') before vowel digit (also active on unlocked digit tail after syllable lock!)
        for (int i = 0; i + 1 < n && editCount < 14; ++i) {
            if (seq[i] != '6' && seq[i] != '5') continue;
            char nx = seq[i + 1];
            if (nx != '2' && nx != '3' && nx != '4' && nx != '6' && nx != '8') continue;
            char tmp[MaxInput + 2];
            memcpy(tmp, seq, (size_t)n);
            tmp[i] = (seq[i] == '6') ? '5' : '6';
            t9PushPhoneticEdit(edits, editLens, &editCount, tmp, n);
        }
        // 4. Physical 3x3 adjacent 9-key grid fat-finger substitution (ranked by T9SyllablePrior chain cost!)
        const int origBestCost = beams[n].count ? beams[n].top[0].cost : INT_MAX;
        const int origChainCost = (!breaks && n <= 24) ? [self t9MinSyllableChainCost:seq length:n] : INT_MAX;
        const BOOL weakOrigT9 = (!hasExactFull || origBestCost >= n * 195);
        if (!breaks && n >= 4 && n <= 24 && (weakOrigT9 || origChainCost >= n * 16)) {
            typedef struct { int chainCost; char s[MaxInput + 2]; } AdjSeed;
            AdjSeed adjSeeds[64];
            int adjCnt = 0;
            for (int i = 0; i < n; ++i) {
                if (seq[i] < '2' || seq[i] > '9') continue;
                for (const char *ap = t9AdjacentDigits(seq[i]); *ap && adjCnt < 64; ++ap) {
                    char tmp[MaxInput + 2];
                    memcpy(tmp, seq, (size_t)n);
                    tmp[i] = *ap;
                    tmp[n] = 0;
                    int cc = [self t9MinSyllableChainCost:tmp length:n];
                    if (cc == INT_MAX) continue;
                    if (!weakOrigT9 && origChainCost != INT_MAX && cc + 24 > origChainCost) continue;
                    adjSeeds[adjCnt].chainCost = cc;
                    memcpy(adjSeeds[adjCnt].s, tmp, (size_t)(n + 1));
                    ++adjCnt;
                }
            }
            for (int a = 1; a < adjCnt; ++a) {
                AdjSeed cur = adjSeeds[a];
                int b = a - 1;
                while (b >= 0 && adjSeeds[b].chainCost > cur.chainCost) {
                    adjSeeds[b + 1] = adjSeeds[b];
                    --b;
                }
                adjSeeds[b + 1] = cur;
            }
            int adjTaken = 0;
            const int adjCap = weakOrigT9 ? 6 : 3;
            for (int a = 0; a < adjCnt && adjTaken < adjCap && editCount < 22; ++a) {
                int before = editCount;
                t9PushPhoneticEdit(edits, editLens, &editCount, adjSeeds[a].s, n);
                if (editCount > before) {
                    editIsAdj[before] = 1;
                    ++adjTaken;
                }
            }
        }
        for (int ei = 0; ei < editCount && fullPool.count < 64; ++ei) {
            int elen = editLens[ei];
            uint64_t eBreaks = (elen == n) ? breaks : 0;
            int eRawEnd[MaxInput + 2] = {0};
            for (int k = 1; k <= elen; ++k) eRawEnd[k] = rawEnd[n];
            T9BeamSlot *eBeams = (T9BeamSlot *)calloc((size_t)(elen + 1), sizeof(T9BeamSlot));
            if (!eBeams) continue;
            eBeams[0].count = 1;
            NSMutableArray<Candidate *> *eDirect = [NSMutableArray arrayWithCapacity:8];
            NSMutableDictionary<NSString *, Candidate *> *eSeen = [NSMutableDictionary dictionaryWithCapacity:8];
            char pyAcc[T9MaxPy] = {0};
            int eBudget = 180;
            if (elen <= 16) {
                [self t9ShortWalkSeq:edits[ei] totalLen:elen pos:0 depth:0 breaks:eBreaks
                            initials:0 mask:0 slots:0 wildcards:0 pyAcc:pyAcc pyPos:0
                              rawEnd:eRawEnd beams:eBeams directFull:eDirect directSeen:eSeen budget:&eBudget];
            }
            NSMutableArray<NSMutableArray<Candidate *> *> *ePrefs = [NSMutableArray arrayWithCapacity:(NSUInteger)(elen + 1)];
            for (int pk = 0; pk <= elen; ++pk) [ePrefs addObject:[NSMutableArray array]];
            const BOOL allowMultiWordEdit = (!hasExactFull || origBestCost >= elen * 185);
            const int walkStarts = (allowMultiWordEdit && elen >= 6) ? elen : 1;
            for (int st = 0; st < walkStarts; ++st) {
                if (!eBeams[st].count) continue;
                [self t9WalkFullFrom:st offset:0 firstCh:0 lo:0 hi:_count required:0
                                 seq:edits[ei] totalLen:elen breaks:eBreaks rawEnd:eRawEnd
                               beams:eBeams directFull:eDirect directSeen:eSeen prefixes:ePrefs];
            }
            const int editPen = editIsAdj[ei] ? (hasExactFull ? 250 : 65) : (hasExactFull ? 165 : 45);
            int added = 0;
            for (Candidate *ec in eDirect) {
                if (ec.composedInitials || ec.text.length < 2 || seen[ec.text]) continue;
                Candidate *ins = t9UpsertCandidate(fullPool, seen, ec.text, ec.pinyin, (NSUInteger)rawEnd[n],
                                                   ec.lexicalCost + editPen, NO);
                if (ins) {
                    ins.corrected = YES;
                    if (++added >= 2) break;
                }
            }
            if (allowMultiWordEdit && added < 2) {
                for (int bi = 0; bi < eBeams[elen].count && added < 2; ++bi) {
                    const T9BeamItem *eb = &eBeams[elen].top[bi];
                    if (eb->abbreviated || eb->chars < 2) continue;
                    NSString *etext = [[NSString alloc] initWithBytes:eb->text length:(NSUInteger)(3 * eb->chars) encoding:NSUTF8StringEncoding];
                    NSString *epy = [[NSString alloc] initWithBytes:eb->py length:eb->pyLen encoding:NSUTF8StringEncoding];
                    if (!etext.length || seen[etext]) continue;
                    Candidate *ins = t9UpsertCandidate(fullPool, seen, etext, epy, (NSUInteger)rawEnd[n],
                                                       eb->cost + editPen, NO);
                    if (ins) {
                        ins.corrected = YES;
                        ++added;
                    }
                }
            }
            free(eBeams);
        }
    }

    [fullPool sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(Candidate *a, Candidate *b) {
        if (a.lexicalCost != b.lexicalCost) return a.lexicalCost < b.lexicalCost ? NSOrderedAscending : NSOrderedDescending;
        if (a.composedInitials != b.composedInitials) return a.composedInitials ? NSOrderedDescending : NSOrderedAscending;
        return NSOrderedSame;
    }];

    NSMutableArray<Candidate *> *out = [NSMutableArray arrayWithCapacity:64];
    NSMutableSet<NSString *> *outTexts = [NSMutableSet setWithCapacity:48];
    for (Candidate *fc in fullPool) {
        [out addObject:fc];
        [outTexts addObject:fc.text];
        if (out.count >= 40) break;
    }
    // Guarantee top abbreviated/prefix-completed and phonetic-repaired candidates survive into SmartRanker's input list!
    int abbrKept = 0, corrKept = 0;
    for (Candidate *fc in fullPool) {
        if ([outTexts containsObject:fc.text]) {
            if (fc.composedInitials) ++abbrKept;
            if (fc.corrected) ++corrKept;
            continue;
        }
        if (fc.composedInitials && abbrKept < 4) {
            [out addObject:fc];
            [outTexts addObject:fc.text];
            ++abbrKept;
        } else if (fc.corrected && corrKept < 4) {
            [out addObject:fc];
            [outTexts addObject:fc.text];
            ++corrKept;
        }
        if (abbrKept >= 4 && corrKept >= 4) break;
    }

    // Append longer-first partial prefixes so stepwise selection works seamlessly on any T9 input.
    for (int len = MIN(n - 1, 12); len >= 1 && out.count < 72; --len) {
        NSArray<Candidate *> *plist = prefixes[(NSUInteger)len];
        int added = 0;
        for (Candidate *pc in plist) {
            if (seen[pc.text]) continue;
            seen[pc.text] = pc;
            [out addObject:pc];
            if (++added >= 5 || out.count >= 72) break;
        }
    }

    // Fallback when input has an unparseable suffix: return longest valid prefix candidates so bar is never empty.
    if (!out.count) {
        for (int len = MIN(n - 1, 12); len >= 1 && !out.count; --len) {
            for (Candidate *pc in prefixes[(NSUInteger)len]) {
                if (seen[pc.text]) continue;
                seen[pc.text] = pc;
                [out addObject:pc];
            }
        }
    }

    free(beams);
    return out;
}

- (NSArray<NSString *> *)t9Syllables:(NSString *)input {
    char seq[MaxInput + 1] = {0};
    int rawEnd[MaxInput + 1] = {0};
    uint64_t breaks = 0;
    int n = parseT9(input, seq, rawEnd, &breaks);
    if (!n) return @[];

    NSMutableDictionary<NSString *, NSNumber *> *bestCosts = [NSMutableDictionary dictionaryWithCapacity:24];
    int maxSylLen = MIN(6, n);

    // 1. Complete valid single-character syllables from words.bin matching seq[0..len-1].
    for (int len = 1; len <= maxSylLen; ++len) {
        BOOL hasInteriorBreak = NO;
        for (int k = 1; k < len; ++k) {
            if (breaks & (1ULL << k)) { hasInteriorBreak = YES; break; }
        }
        if (hasInteriorBreak) break;
        if (len < n && (breaks & (1ULL << len)) == 0) {
            // Normal syllable prefix without explicit break is valid too.
        }
        for (int si = 0; si < _t9SoundCount; ++si) {
            const T9Sound *ts = &_t9Sounds[si];
            if (ts->len != len) continue;
            BOOL ok = YES;
            for (int k = 0; k < len; ++k) {
                if (!t9PatternMatches(seq[k], ts->py[k])) { ok = NO; break; }
            }
            if (!ok) continue;
            uint32_t idx = [self firstIndex:ts->py length:len];
            const Row *r = (idx < _count) ? rowAt(_bytes, _fileLen, _offsets, idx) : NULL;
            int cost = (r && r->keySize == len && !memcmp(r->data, ts->py, (size_t)len)) ? (int)r->cost : 1200;
            if (ts->priorId >= 0) {
                cost += (int)kT9SylStartCost[ts->priorId] * 3 / 2;
            }
            // Prefer longer leading syllables when they start an actual multi-char compound or strong syllable bigram matching seq.
            if (n > len) {
                int probeLen = MIN(n, len + 4);
                uint32_t lo = idx;
                BOOL hasCompound = NO;
                for (uint32_t p = lo; p < MIN(_count, lo + 48); ++p) {
                    const Row *pr = rowAt(_bytes, _fileLen, _offsets, p);
                    if (!pr || pr->keySize < len || memcmp(pr->data, ts->py, (size_t)len)) break;
                    if (pr->keySize >= probeLen && (pr->breaks & (1ULL << len))) {
                        BOOL tailMatch = YES;
                        for (int k = len; k < probeLen; ++k) {
                            if (!t9PatternMatches(seq[k], pr->data[k])) { tailMatch = NO; break; }
                        }
                        if (tailMatch) { cost = MIN(cost, (int)pr->cost - 180); hasCompound = YES; break; }
                    }
                }
                int bestBiBonus = 0;
                if (ts->priorId >= 0) {
                    int rem = n - len;
                    for (int s2 = 0; s2 < _t9SoundCount; ++s2) {
                        const T9Sound *ts2 = &_t9Sounds[s2];
                        if (ts2->priorId < 0) continue;
                        int checkLen = MIN((int)ts2->len, rem);
                        if (checkLen < 1) continue;
                        BOOL m2 = YES;
                        for (int k = 0; k < checkLen; ++k) {
                            if (!t9PatternMatches(seq[len + k], ts2->py[k])) { m2 = NO; break; }
                        }
                        if (!m2) continue;
                        int bon = t9SyllableBigramBonus(ts->priorId, ts2->priorId);
                        if (checkLen < (int)ts2->len) bon = bon * checkLen / (int)ts2->len;
                        if (bon > bestBiBonus) bestBiBonus = bon;
                    }
                }
                if (bestBiBonus > 0) {
                    cost -= bestBiBonus * 3;
                }
                if (!hasCompound && bestBiBonus < 12) cost += 120;
            }
            NSString *syl = [NSString stringWithUTF8String:ts->py];
            NSNumber *prev = bestCosts[syl];
            if (!prev || cost < prev.intValue) bestCosts[syl] = @(cost);
        }
    }

    // 2. Fallback scan of single-character rows in words.bin when short.qps is absent (e.g. minimal test lexicon)
    //    plus 1-letter valid Mandarin initials (zh/ch/sh or b..z) for incomplete syllable / initial filtering.
    char firstLetters[5];
    int flCount = t9LettersForPattern(seq[0], firstLetters);
    for (int li = 0; li < flCount; ++li) {
        char c0 = firstLetters[li];
        if (c0 != 'i' && c0 != 'u' && c0 != 'v') {
            uint32_t lo = _alphaBounds[c0 - 'a'];
            uint32_t hi = _alphaBounds[c0 - 'a' + 1];
            if (lo < hi) {
                NSString *initStr = [NSString stringWithFormat:@"%c", c0];
                if (!bestCosts[initStr]) bestCosts[initStr] = @(1500 + li * 10);
                if (!_t9SoundCount) {
                    for (uint32_t i = lo; i < MIN(hi, lo + 256); ++i) {
                        const Row *r = rowAt(_bytes, _fileLen, _offsets, i);
                        if (!r || r->breaks || r->textSize != 3 || r->keySize > maxSylLen) continue;
                        BOOL ok = YES;
                        for (int k = 0; k < r->keySize; ++k) {
                            if (!t9PatternMatches(seq[k], r->data[k])) { ok = NO; break; }
                        }
                        if (!ok) continue;
                        NSString *syl = [[NSString alloc] initWithBytes:r->data length:r->keySize encoding:NSUTF8StringEncoding];
                        NSNumber *prev = bestCosts[syl];
                        if (!prev || (int)r->cost < prev.intValue) bestCosts[syl] = @(r->cost);
                    }
                }
            }
        }
    }

    return [bestCosts.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        int ca = bestCosts[a].intValue, cb = bestCosts[b].intValue;
        if (ca != cb) return ca < cb ? NSOrderedAscending : NSOrderedDescending;
        if (a.length != b.length) return a.length > b.length ? NSOrderedAscending : NSOrderedDescending;
        return [a compare:b];
    }];
}

- (BOOL)t9CharExistsForSound:(const char *)py len:(int)len utf8:(const char *)target3 {
    uint32_t idx = [self firstIndex:py length:len];
    for (uint32_t i = idx; i < _count; ++i) {
        const Row *r = rowAt(_bytes, _fileLen, _offsets, i);
        if (!r || r->keySize != len || memcmp(r->data, py, (size_t)len)) break;
        if (!r->breaks && r->textSize == 3 && !memcmp(r->data + r->keySize, target3, 3)) return YES;
    }
    return NO;
}

- (BOOL)t9MatchWordUtf8:(const char *)u8
              charCount:(int)m
                 charAt:(int)ci
                    seq:(const char *)seq
               totalLen:(int)n
                    pos:(int)pos
                 breaks:(uint64_t)breaks
                  pyAcc:(char *)pyAcc
                  pyPos:(int)pyPos {
    if (ci == m) return pos == n;
    if (pos >= n || (m - ci) > (n - pos)) return NO;
    const char *target3 = u8 + 3 * ci;
    int maxLen = MIN(6, n - pos - (m - ci - 1));
    for (int si = 0; si < _t9SoundCount; ++si) {
        const T9Sound *ts = &_t9Sounds[si];
        int slen = ts->len;
        if (slen > maxLen) continue;
        BOOL ok = YES;
        for (int k = 0; k < slen; ++k) {
            if (k > 0 && (breaks & (1ULL << (pos + k)))) { ok = NO; break; }
            if (!t9PatternMatches(seq[pos + k], ts->py[k])) { ok = NO; break; }
        }
        if (!ok || ![self t9CharExistsForSound:ts->py len:slen utf8:target3]) continue;
        int sep = pyPos > 0 ? 1 : 0;
        if (pyPos + sep + slen >= T9MaxPy) continue;
        if (sep) pyAcc[pyPos] = ' ';
        memcpy(pyAcc + pyPos + sep, ts->py, (size_t)slen);
        pyAcc[pyPos + sep + slen] = 0;
        if ([self t9MatchWordUtf8:u8 charCount:m charAt:ci + 1 seq:seq totalLen:n
                              pos:pos + slen breaks:breaks pyAcc:pyAcc pyPos:pyPos + sep + slen]) {
            return YES;
        }
    }
    char letters[5];
    int lcount = t9LettersForPattern(seq[pos], letters);
    for (int li = 0; li < lcount; ++li) {
        char ch = letters[li];
        if (ch == 'i' || ch == 'u' || ch == 'v') continue;
        BOOL hasChar = NO;
        for (int si = 0; si < _t9SoundCount; ++si) {
            const T9Sound *ts = &_t9Sounds[si];
            if (ts->py[0] == ch && [self t9CharExistsForSound:ts->py len:ts->len utf8:target3]) {
                hasChar = YES;
                break;
            }
        }
        if (!hasChar) continue;
        int sep = pyPos > 0 ? 1 : 0;
        if (pyPos + sep + 1 >= T9MaxPy) continue;
        if (sep) pyAcc[pyPos] = ' ';
        pyAcc[pyPos + sep] = ch;
        pyAcc[pyPos + sep + 1] = 0;
        if ([self t9MatchWordUtf8:u8 charCount:m charAt:ci + 1 seq:seq totalLen:n
                              pos:pos + 1 breaks:breaks pyAcc:pyAcc pyPos:pyPos + sep + 1]) {
            return YES;
        }
    }
    return NO;
}

- (NSString *)t9PinyinForWord:(NSString *)word raw:(NSString *)input {
    if (!_t9SoundCount || !word.length || word.length > 6 || !input.length) return nil;
    for (NSUInteger i = 0; i < word.length; ++i) {
        unichar c = [word characterAtIndex:i];
        if (c < 0x4e00 || c > 0x9fff) return nil;
    }
    const char *u8 = word.UTF8String;
    if (!u8 || strlen(u8) != 3 * word.length) return nil;
    char seq[MaxInput + 1] = {0};
    int rawEnd[MaxInput + 1] = {0};
    uint64_t breaks = 0;
    int n = parseT9(input, seq, rawEnd, &breaks);
    if (!n || n < (int)word.length) return nil;
    if (n < 64) breaks &= ~(1ULL << n);
    char pyAcc[T9MaxPy] = {0};
    if ([self t9MatchWordUtf8:u8 charCount:(int)word.length charAt:0 seq:seq totalLen:n
                          pos:0 breaks:breaks pyAcc:pyAcc pyPos:0]) {
        return [NSString stringWithUTF8String:pyAcc];
    }
    return nil;
}
#endif
@end
