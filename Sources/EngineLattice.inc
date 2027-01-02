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
