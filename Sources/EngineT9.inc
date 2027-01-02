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
