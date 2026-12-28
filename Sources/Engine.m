#import "Engine.h"
#import "English.h"
#import "ShortEdits.h"
#include <math.h>

@implementation Candidate
@end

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

@implementation Engine {
    English *_english;
    NSDictionary<NSString *,NSArray<NSString *> *> *_extra;
    NSDictionary<NSString *,NSString *> *_nameReadings;
    NSData *_file;
    NSData *_shortFile;
    ShortIndex _short;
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
        // existing direct word solely because the index covered it.
        if (direct && match.shortFullWord) return j < list->count ? list->scores[j] : 0;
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
        for (int i = 0; i < MIN(3, found.count); ++i)
            insertShortWord(out, found.items[i], n, i+1).shortFullWord = YES;
        int literal = length == 2 ? rankHomophones(out, &found, direct, path->costs[n]) : 0;
        // When the compact lexicon over-splits an interior vowel syllable
        // (e.g. fu+qi+an for fu+qian, xiu+xi+an+zhuang for xiu+xian+zhuang),
        // check exact full-syllable whole words in short.qps across alternate boundaries.
        if (!direct && length >= 3 && length <= 5 && n >= 4 && n <= 20) {
            ShortList alt = {0};
            shortWalkFull(&_short, &alt, key, n, 0, 0, (uint32_t)ends, 0, 0, 0, 0);
            for (int i = 0; i < MIN(2, alt.count); ++i) {
                Candidate *ins = insertShortWord(out, alt.items[i], n, MIN((NSUInteger)(i + 1), out.count));
                if (ins) ins.shortFullWord = YES;
            }
            if (alt.count && alt.scores[0] >= PairFloor) {
                NSString *altTop = shortText(alt.items[0]);
                if (altTop.length >= 2 && altTop.length < length &&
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
                    int scCost = MAX(200, 1865 - (found.scores[i] * 100) / 16);
                    NSNumber *cur = outCosts[sw];
                    if (!cur || scCost < cur.intValue) outCosts[sw] = @(scCost);
                }
            }
        }
    }
    return path.costs[n];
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
enum { BeamWidth=28, SentenceLimit=24 };
typedef struct {
    int cost;
    uint8_t chars;
    char text[3*SentenceLimit];
} Reading;
typedef struct {
    int count;
    Reading top[BeamWidth];
} Beam;

static void offerBytes(Beam *dest, const Reading *prefix, const char *utf8, int wchars, int wordCost) {
    int nextChars = (int)prefix->chars + wchars;
    if (wchars <= 0 || nextChars > SentenceLimit) return;
    int cost = prefix->cost + wordCost;
    if (prefix->chars && wchars == 1 &&
        !memcmp(prefix->text + 3 * (prefix->chars - 1), utf8, 3))
        cost -= 120;
    if (dest->count == BeamWidth && cost >= dest->top[BeamWidth - 1].cost) return;
    Reading next = {.cost = cost, .chars = (uint8_t)nextChars};
    memcpy(next.text, prefix->text, 3 * prefix->chars);
    memcpy(next.text + 3 * prefix->chars, utf8, 3 * wchars);
    int slot = 0;
    for (int i = 0; i < dest->count; i++) {
        if (dest->top[i].chars == next.chars &&
            !memcmp(dest->top[i].text, next.text, 3 * nextChars)) {
            if (cost >= dest->top[i].cost) return;
            memmove(dest->top + i, dest->top + i + 1, (dest->count - i - 1) * sizeof(Reading));
            --dest->count;
            break;
        }
        if (cost >= dest->top[i].cost) slot = i + 1;
    }
    int last = MIN(dest->count, BeamWidth - 1);
    memmove(dest->top + slot + 1, dest->top + slot, (last - slot) * sizeof(Reading));
    dest->top[slot] = next;
    dest->count = last + 1;
}

static void offer(Beam *dest, const Reading *prefix, const Row *row, int wchars) {
    offerBytes(dest, prefix, row->data + row->keySize, wchars, row->cost);
}

- (NSArray<NSString *> *)sentenceAlternatives:(NSString *)input {
    return [self sentenceAlternatives:input excessCosts:nil];
}

- (NSArray<NSString *> *)sentenceAlternatives:(NSString *)input
                                 excessCosts:(NSMutableDictionary<NSString *,NSNumber *> *)costs {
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
    for (int end=n; end; end=path.prev[end]) {
        const Row *r=path.best[end];
        if (!r || !r->breaks || r->cost>DirectPairCost) { allCompounds = NO; break; }
    }

    Beam beams[MaxInput+1]={0};
    beams[0].count=1;
    for (int start=0; start<n; ++start) {
        if (!beams[start].count) continue;
        Path suffix={0};
        [self extend:&suffix from:0 key:key+start length:n-start breaks:0 abbreviated:NO];
        for (int end=start+1; end<=n; ++end) {
            if (_short.words && size <= 16 && (cuts & (1ULL << start)) && (cuts & (1ULL << end)) &&
                end - start >= 2 && end - start <= 12) {
                uint32_t subEnds = (uint32_t)((cuts >> start) & ((1ULL << (end - start + 1)) - 1) & ~1ULL);
                int subSylls = __builtin_popcount(subEnds);
                if (subSylls == 2 || (subSylls == 3 && size >= 5)) {
                    ShortList sub = {0};
                    if (subSylls == 2)
                        shortWalk(&_short, &sub, key + start, end - start, 0, subEnds, 0, 0, 0);
                    else
                        shortWalkFull(&_short, &sub, key + start, end - start, 0, 0, subEnds, 0, 0, 0, 0);
                    int pLim = MIN(4, beams[start].count);
                    int addedSub = 0;
                    for (int si = 0; si < sub.count && addedSub < 2 && sub.scores[si] >= PairFloor; ++si) {
                        if (sub.items[si]->text[2] != 0) continue;
                        uint16_t c0 = sub.items[si]->text[0], c1 = sub.items[si]->text[1];
                        if (c0 < 0x4e00 || c0 > 0x9fff || c1 < 0x4e00 || c1 > 0x9fff) continue;
                        char u8[6] = {
                            (char)(0xe0 | (c0 >> 12)), (char)(0x80 | ((c0 >> 6) & 63)), (char)(0x80 | (c0 & 63)),
                            (char)(0xe0 | (c1 >> 12)), (char)(0x80 | ((c1 >> 6) & 63)), (char)(0x80 | (c1 & 63))
                        };
                        int scCost = MAX(320, 1865 - (sub.scores[si] * 100) / 16);
                        for (int j = 0; j < pLim; ++j)
                            offerBytes(&beams[end], &beams[start].top[j], u8, 2, scCost);
                        ++addedSub;
                    }
                }
            }
            Matches range=suffix.heads[end-start];
            if (range.start>=range.end) continue;
            int foundWords=0, foundChars=0;
            int wordLim = end-start==2 && key[start]=='d' && key[start+1]=='u' ? 8 : 6;
            int charLim = (size <= 4) ? 6 : 7;
            uint32_t scanEnd = MIN(range.end, range.start + (size <= 4 ? 22 : 36));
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
                    offer(&beams[end], &beams[start].top[j], r, wchars);
            }
        }
    }
    NSMutableArray *result=[NSMutableArray array];
    for (int i=0; i<beams[n].count && result.count<16; ++i) {
        int csize = (int)beams[n].top[i].chars;
        if (csize != size && !(size >= 5 && csize == size - 1 && beams[n].top[i].cost <= path.costs[n] + 220))
            continue;
        NSString *text=[[NSString alloc] initWithBytes:beams[n].top[i].text length:3*csize encoding:NSUTF8StringEncoding];
        if (text.length==(NSUInteger)csize) {
            [result addObject:text];
            if (costs) {
                int excess = MAX(0, beams[n].top[i].cost - path.costs[n]);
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
        for (int end=n; end; end=path.prev[end]) {
            uint64_t inside=path.best[end]->breaks;
            if (__builtin_popcountll(inside)>=2) {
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
    NSMutableDictionary *index=[NSMutableDictionary dictionary];
    NSCharacterSet *letters=[NSCharacterSet characterSetWithRange:NSMakeRange('a',26)];
    NSCharacterSet *other=letters.invertedSet;
    NSCharacterSet *nonHan=[NSCharacterSet characterSetWithRange:NSMakeRange(0x4e00,0x5200)].invertedSet;
    NSCharacterSet *nonDigit=[NSCharacterSet characterSetWithRange:NSMakeRange('0',10)].invertedSet;
    NSMutableDictionary *weights=[NSMutableDictionary dictionary];
    NSUInteger line=0,count=0;
    for (NSString *row in [data componentsSeparatedByString:@"\n"]) {
        ++line;
        NSString *value=[row stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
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
        weights[text]=@(weight.integerValue);
        for (NSString *key in @[full,shortKey.copy]) {
            if (key.length==1 && ![key isEqual:full]) continue;
            if (!index[key]) index[key]=[NSMutableOrderedSet orderedSet];
            [index[key] addObject:text];
        }
    }
    for (NSString *key in index.allKeys) {
        index[key]=[[index[key] array] sortedArrayWithOptions:NSSortStable usingComparator:
            ^NSComparisonResult(NSString *a,NSString *b) { return [weights[b] compare:weights[a]]; }];
    }
    _extra=index;
    _vocabularyCount=count;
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
    NSArray *extra=_extra[input];
    if (extra.count) {
        NSMutableArray *merged=[NSMutableArray array];
        for (NSString *text in extra) {
            if (merged.count>=64) break;
            append(merged,text,input.length).customWord=YES;
        }
        NSSet *seen=[NSSet setWithArray:[merged valueForKey:@"text"]];
        for (Candidate *item in out) if (![seen containsObject:item.text]) [merged addObject:item];
        return merged;
    }
    return out;
}
@end
