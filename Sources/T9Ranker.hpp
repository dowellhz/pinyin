#pragma once

#if TARGET_OS_IOS || defined(QP_ENABLE_T9)
#include "T9SyllablePrior.h"
#include "T9MlpWeights.hpp"

static BOOL isT9Key(NSString *key) {
    if (!key.length || key.length > MaxInput * 2) return NO;
    BOOL hasDigit = NO;
    NSUInteger count = 0;
    for (NSUInteger i = 0; i < key.length; ++i) {
        unichar ch = [key characterAtIndex:i];
        if (ch >= '2' && ch <= '9') {
            hasDigit = YES;
            if (++count > MaxInput) return NO;
        } else if (ch >= 'a' && ch <= 'z') {
            if (++count > MaxInput) return NO;
        } else if (ch != '\'') {
            return NO;
        }
    }
    return hasDigit;
}

static float t9PinyinChainPriorScore(NSString *pinyin) {
    if (!pinyin.length) return 0.0f;
    float score = 0.0f;
    int prevId = -1;
    int count = 0;
    for (NSString *part in [pinyin componentsSeparatedByString:@" "]) {
        if (!part.length || part.length > 6) continue;
        int sid = t9PriorIdForSyllable(part.UTF8String);
        if (sid >= 0) {
            score -= 0.35f * float(count == 0 ? kT9SylStartCost[sid] : kT9SylUniCost[sid]);
            if (prevId >= 0) score += 1.6f * float(t9SyllableBigramBonus(prevId, sid));
            prevId = sid;
            ++count;
        } else {
            prevId = -1;
        }
    }
    return count > 0 ? score / float(count) : 0.0f;
}

#ifdef QP_NATIVE_ONLY
static inline bool t9PatMatchesChar(char pat, char letter) {
    static const char kMap[26] = {
        '2','2','2','3','3','3','4','4','4','5','5','5','6','6','6',
        '7','7','7','7','8','8','8','9','9','9','9'
    };
    if (letter < 'a' || letter > 'z') return false;
    return (pat >= 'a' && pat <= 'z') ? (pat == letter) : (kMap[letter - 'a'] == pat);
}

static void t9TopSyllableChains(NSString *key, NSMutableArray<NSString *> *outChains, int maxChains) {
    if (!key.length || maxChains <= 0) return;
    char seq[48];
    int n = 0;
    uint64_t breaks = 0;
    for (NSUInteger i = 0; i < key.length; ++i) {
        unichar ch = [key characterAtIndex:i];
        if ((ch >= '2' && ch <= '9') || (ch >= 'a' && ch <= 'z')) {
            if (n >= 42) return;
            seq[n++] = (char)ch;
        } else if (ch == '\'' && n > 0) {
            breaks |= (1ULL << n);
        } else {
            return;
        }
    }
    if (n < 4 || n > 42) return;
    if (n < 64) breaks &= ~(1ULL << n);

    static uint8_t sSylLen[T9PriorSyllCount];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (int s = 0; s < T9PriorSyllCount; ++s) sSylLen[s] = (uint8_t)strlen(kT9PriorSylls[s]);
    });

    constexpr int kBeam = 6, kMaxSyl = 14;
    struct Node {
        int cost;
        uint8_t count;
        int16_t sids[kMaxSyl];
    };
    Node dp[43][kBeam];
    int dpCnt[43] = {0};
    dp[0][0] = {0, 0, {}};
    dpCnt[0] = 1;

    for (int pos = 0; pos < n; ++pos) {
        if (!dpCnt[pos]) continue;
        for (int sid = 0; sid < T9PriorSyllCount; ++sid) {
            const int slen = sSylLen[sid];
            if (pos + slen > n) continue;
            const char *py = kT9PriorSylls[sid];
            if (slen == 1 && py[0] != 'a' && py[0] != 'e' && py[0] != 'o') continue;
            bool ok = true;
            for (int k = 0; k < slen; ++k) {
                if (k > 0 && (breaks & (1ULL << (pos + k)))) { ok = false; break; }
                if (!t9PatMatchesChar(seq[pos + k], py[k])) { ok = false; break; }
            }
            if (!ok) continue;
            const int end = pos + slen;
            if (end < n && (breaks & (1ULL << end)) == 0) {
                // If an explicit break exists inside (pos, n], syllable boundaries need not match all breaks,
                // EXCEPT every explicit break position MUST be a syllable boundary!
            }
            // Enforce that if an explicit break exists at `end`, that's valid; we already blocked breaks in (pos, end)!
            const int uCost = int(pos == 0 ? kT9SylStartCost[sid] : kT9SylUniCost[sid]);
            for (int bi = 0; bi < dpCnt[pos]; ++bi) {
                const Node &cur = dp[pos][bi];
                if (cur.count >= kMaxSyl) continue;
                const int prevSid = cur.count > 0 ? cur.sids[cur.count - 1] : -1;
                const int biBonus = prevSid >= 0 ? t9SyllableBigramBonus(prevSid, sid) : 0;
                const int nextCost = cur.cost + uCost - 2 * biBonus + 24;
                if (dpCnt[end] == kBeam && nextCost >= dp[end][kBeam - 1].cost) continue;
                int slot = (dpCnt[end] < kBeam) ? dpCnt[end]++ : (kBeam - 1);
                while (slot > 0 && dp[end][slot - 1].cost > nextCost) {
                    dp[end][slot] = dp[end][slot - 1];
                    --slot;
                }
                Node nxt = cur;
                nxt.cost = nextCost;
                nxt.sids[nxt.count++] = (int16_t)sid;
                dp[end][slot] = nxt;
            }
        }
    }

    char buf[96];
    for (int i = 0; i < dpCnt[n] && (int)outChains.count < maxChains; ++i) {
        const Node &nd = dp[n][i];
        if (nd.count < 2 || nd.count > kMaxSyl) continue;
        int p = 0;
        for (int k = 0; k < nd.count; ++k) {
            if (k > 0) buf[p++] = ' ';
            const char *s = kT9PriorSylls[nd.sids[k]];
            int sl = sSylLen[nd.sids[k]];
            memcpy(buf + p, s, (size_t)sl);
            p += sl;
        }
        buf[p] = 0;
        NSString *chain = [NSString stringWithUTF8String:buf];
        if (chain.length && ![outChains containsObject:chain]) [outChains addObject:chain];
    }
}
#endif

static NSArray<Candidate *> *rerankT9(Engine *engine, LocalRank *model, NSString *context,
                                      NSString *key, NSArray<Candidate *> *list, BOOL *strong
#ifdef QP_NATIVE_ONLY
                                      , const qp_variant::Channel *channel = nullptr
#endif
                                      ) {
    if (strong) *strong = NO;
    if (list.count < 1) return list;
    const BOOL topIsExact = !list.firstObject.composedInitials && !list.firstObject.corrected;
    constexpr NSUInteger kPoolCap = 26;
    NSMutableArray<Candidate *> *pooled = [NSMutableArray arrayWithCapacity:kPoolCap];
    NSMutableArray<NSString *> *words = [NSMutableArray arrayWithCapacity:kPoolCap];
    NSMutableSet<NSString *> *seenText = [NSMutableSet setWithCapacity:32];
    std::vector<bool> fromBigram;
    fromBigram.reserve(kPoolCap);

    NSUInteger budget = 188 - MIN(context.length, 64u) / 2;
    auto tryAddCandidate = [&](Candidate *c, bool isBi) -> bool {
        if (pooled.count >= kPoolCap || !c || !c.text.length || [seenText containsObject:c.text]) return false;
        if (c.consumed != key.length || !han(c.text) || c.text.length < 1 || c.text.length > 24) return false;
        NSUInteger shared = 0;
        for (NSString *prior in words) {
            NSUInteger lim = MIN(c.text.length, prior.length);
            NSUInteger i = 0;
            while (i + 1 < lim && [c.text characterAtIndex:i] == [prior characterAtIndex:i]) ++i;
            shared = MAX(shared, i);
        }
        NSUInteger extra = (c.text.length > shared + 1) ? (c.text.length - 1 - shared) : 0;
        if (pooled.count > 0 && extra > budget) return false;
        if (pooled.count > 0) budget -= extra;
        [pooled addObject:c];
        [words addObject:c.text];
        [seenText addObject:c.text];
        fromBigram.push_back(isBi);
        return true;
    };

    // 1. Diversified exact full-syllable candidates across distinct T9 Pinyin readings (up to 15 slots)
    NSMutableDictionary<NSString *, NSNumber *> *perPyCount = [NSMutableDictionary dictionaryWithCapacity:14];
    for (Candidate *c in list) {
        if (pooled.count >= 15) break;
        if (c.composedInitials || c.corrected || c.consumed != key.length) continue;
        NSString *pk = c.pinyin ?: @"";
        int cnt = perPyCount[pk].intValue;
        if (pooled.count > 0 && cnt >= 3) continue;
        if (tryAddCandidate(c, false)) perPyCount[pk] = @(cnt + 1);
    }
    for (Candidate *c in list) {
        if (pooled.count >= 16) break;
        if (c.composedInitials || c.corrected || c.consumed != key.length) continue;
        tryAddCandidate(c, false);
    }

    // 2. Guaranteed quota for top abbreviated / prefix-completed candidates (up to 3 slots)
    int abbrAdded = 0;
    for (Candidate *c in list) {
        if (abbrAdded >= 3 || pooled.count >= kPoolCap - 6) break;
        if (!c.composedInitials || c.consumed != key.length) continue;
        if (tryAddCandidate(c, false)) ++abbrAdded;
    }

    // 3. Guaranteed quota for top phonetic-confusable repair candidates (up to 3 slots)
    int corrAdded = 0;
    for (Candidate *c in list) {
        if (corrAdded >= 3 || pooled.count >= kPoolCap - 3) break;
        if (!c.corrected || c.consumed != key.length) continue;
        if (tryAddCandidate(c, false)) ++corrAdded;
    }

#ifdef QP_NATIVE_ONLY
    // 4. Two-layer T9 whole-sentence recall: combine distinct dictionary syllable readings + K-Best Syllable-Viterbi chains
    // and decode pairs.qpl bigram-optimal cross-word Hanzi phrases!
    if (engine && model && model.pairs && pooled.count >= 1 && pooled.count < kPoolCap) {
        const unichar ctxLast = context.length ? [context characterAtIndex:context.length - 1] : 0;
        const int baseLexRef = pooled[0].lexicalCost;
        NSMutableOrderedSet<NSString *> *chainQueue = [NSMutableOrderedSet orderedSetWithCapacity:8];
        NSMutableDictionary<NSString *, NSNumber *> *chainCostMap = [NSMutableDictionary dictionaryWithCapacity:8];
        for (Candidate *c in list) {
            if (chainQueue.count >= 3) break;
            if (c.consumed != key.length || c.composedInitials || c.corrected || !c.pinyin.length) continue;
            if (![chainQueue containsObject:c.pinyin]) {
                [chainQueue addObject:c.pinyin];
                chainCostMap[c.pinyin] = @(c.lexicalCost);
            }
        }
        NSMutableArray<NSString *> *viterbiChains = [NSMutableArray arrayWithCapacity:4];
        t9TopSyllableChains(key, viterbiChains, 4);
        for (int vi = 0; vi < (int)viterbiChains.count && chainQueue.count < 6; ++vi) {
            NSString *vc = viterbiChains[(NSUInteger)vi];
            if (![chainQueue containsObject:vc]) {
                [chainQueue addObject:vc];
                chainCostMap[vc] = @(baseLexRef + 70 + vi * 30);
            }
        }
        for (NSString *pyChain in chainQueue) {
            if (pooled.count >= kPoolCap) break;
            NSArray<NSString *> *syls = [pyChain componentsSeparatedByString:@" "];
            const int m = (int)syls.count;
            if (m < (context.length > 0 ? 2 : 3) || m > 12) continue;
            qp_readings::Letters parts[12];
            bool ok = true;
            for (int si = 0; si < m; ++si) {
                if (syls[(NSUInteger)si].length < 1 || !qp_readings::letters(engine, model, syls[(NSUInteger)si], parts[si])) {
                    ok = false;
                    break;
                }
            }
            if (!ok) continue;
            const int refCost = chainCostMap[pyChain].intValue;
            // T9 Word-Lattice + 8M Neural KV-Cached Synchronous Beam Search for 5..12-syllable T9 multi-word sentences!
            if (channel && model.network && m >= 5 && m <= 12 && pooled.count < kPoolCap &&
                [chainQueue indexOfObject:pyChain] < 2) {
                NSString *joinedPy = [syls componentsJoinedByString:@""];
                NSMutableOrderedSet<NSString *> *seenOrd = [NSMutableOrderedSet orderedSetWithSet:seenText];
                uint64_t t9LongM = 0, t9CompM = 0;
                NSArray<NSString *> *latNovels = runNeuralWordLatticeBeam(engine, model, context, joinedPy,
                                                                          (NSUInteger)m, channel, seenOrd,
                                                                          &t9LongM, &t9CompM, 6, nil);
                int latAdded = 0;
                for (NSString *lnw in latNovels) {
                    if (latAdded >= 2 || pooled.count >= kPoolCap) break;
                    if (![seenText containsObject:lnw] && qp_variant::acceptable(lnw)) {
                        Candidate *lc = [Candidate new];
                        lc.text = lnw;
                        lc.pinyin = pyChain;
                        lc.consumed = key.length;
                        lc.lexicalCost = refCost + 35 + latAdded * 30;
                        if (tryAddCandidate(lc, true)) ++latAdded;
                    }
                }
            }
            int added = 0;
            qp_readings::prefixes(qp_readings::Transitions(model.pairs), parts, m, ctxLast, [&](const unichar *chars) {
                if (added >= 2 || pooled.count >= kPoolCap) return;
                NSString *bs = [NSString stringWithCharacters:chars length:(NSUInteger)m];
                if (![seenText containsObject:bs] && qp_variant::acceptable(bs)) {
                    Candidate *bc = [Candidate new];
                    bc.text = bs;
                    bc.pinyin = pyChain;
                    bc.consumed = key.length;
                    bc.lexicalCost = refCost + 55 + added * 35;
                    if (tryAddCandidate(bc, true)) ++added;
                }
            });
        }
    }
#endif

    if (pooled.count < 2) return list;

    std::vector<float> comb(pooled.count, 0.f), charAvg(pooled.count, 0.f), eosSc(pooled.count, -2.2f);
#ifdef QP_NATIVE_ONLY
    const bool useEos = model.network && qp_native::v1EosBeta() > 0.0 &&
                        (context.length > 0 || pooled[0].text.length >= 2);
    if (!model.network || !model.network->scoresWithParts(words, context, useEos, comb, charAvg, eosSc))
        return list;
#else
    (void)engine;
    NSArray<NSNumber *> *scores = [model scores:words context:context];
    if (scores.count != pooled.count) return list;
    for (NSUInteger i = 0; i < pooled.count; ++i) {
        comb[i] = charAvg[i] = scores[i].floatValue;
    }
#endif

    const double effLen = std::clamp<double>(pooled[0].text.length, 2.0, 10.0);
    const int baseCost = pooled[0].lexicalCost;
    const double lexWeight = context.length > 0 ? 0.0004 : 0.0085;
    const BOOL protectShortTop = (!context.length && pooled[0].text.length <= 2 &&
                                  !pooled[0].composedInitials && !pooled[0].corrected);
    const float top0SylPrior = t9PinyinChainPriorScore(pooled[0].pinyin);

    NSUInteger keyDigits = 0;
    for (NSUInteger ki = 0; ki < key.length; ++ki) {
        unichar ch = [key characterAtIndex:ki];
        if ((ch >= '2' && ch <= '9') || (ch >= 'a' && ch <= 'z')) ++keyDigits;
    }

    std::vector<float> biAvg(pooled.count, -7.5f), biWorst(pooled.count, -10.5f);
    bool hasT9Pairs = false;
#ifdef QP_NATIVE_ONLY
    if (model && model.pairs) {
        hasT9Pairs = true;
        const unichar ctxLast = context.length ? [context characterAtIndex:context.length - 1] : 0;
        qp_readings::Transitions trans(model.pairs);
        for (NSUInteger i = 0; i < pooled.count; ++i)
            trans.scoreWord(pooled[i].text, ctxLast, biAvg[i], biWorst[i]);
    }
#endif

    std::vector<std::pair<double, NSUInteger>> order;
    order.reserve(pooled.count);
    double top0Score = 0.0;
#ifdef QP_T9_DUMP_FEATS
    const bool noT9Mlp = getenv("QP_NO_T9_MLP") != nullptr;
    const char *featOutPath = getenv("QP_T9_FEAT_OUT");
    NSMutableArray *dumpCands = featOutPath ? [NSMutableArray arrayWithCapacity:pooled.count] : nil;
    NSMutableArray *dumpBases = featOutPath ? [NSMutableArray arrayWithCapacity:pooled.count] : nil;
    NSMutableArray *dumpFeats = featOutPath ? [NSMutableArray arrayWithCapacity:pooled.count] : nil;
#endif

    for (NSUInteger i = 0; i < pooled.count; ++i) {
        Candidate *ci = pooled[i];
        // Note: Engine.m already embedded +420 (abbreviated) / +165 (corrected) into ci.lexicalCost,
        // so avoid double-penalizing; only apply a modest structural prior when competing against a clean exact word.
        double lexExcess = std::max(0.0, (double)(ci.lexicalCost - baseCost));
        double abbrPen = (ci.composedInitials && topIsExact) ? (context.length > 0 ? 0.95 : 1.45) : 0.0;
        double corrPen = (ci.corrected && topIsExact) ? (context.length > 0 ? 0.80 : 1.25) : 0.0;
        double baseVal = double(comb[i]) * effLen - lexExcess * lexWeight - abbrPen - corrPen;
        if (i == 0 && protectShortTop) {
            baseVal += (baseCost <= 760 ? 0.90 : 0.48);
        }

        float bestOtherComb = -1e9f;
        float bestOtherBiAvg = -1e9f;
        for (NSUInteger j = 0; j < pooled.count; ++j) {
            if (j != i) {
                if (comb[j] > bestOtherComb) bestOtherComb = comb[j];
                if (biAvg[j] > bestOtherBiAvg) bestOtherBiAvg = biAvg[j];
            }
        }
        const float cLen = float(ci.text.length);
        const float t0Len = float(pooled[0].text.length);
        const float sylDelta = t9PinyinChainPriorScore(ci.pinyin) - top0SylPrior;
        float f[qp_t9_mlp::kInDim];
        f[0]  = std::clamp(comb[i] - comb[0], -6.0f, 6.0f);
        f[1]  = std::clamp(charAvg[i] - charAvg[0], -6.0f, 6.0f);
        f[2]  = std::clamp((eosSc[i] - eosSc[0]) * 0.5f, -4.0f, 4.0f);
        f[3]  = std::clamp(comb[i] - bestOtherComb, -6.0f, 6.0f);
        f[4]  = std::clamp((comb[i] + 4.5f) * 0.35f, -3.0f, 3.0f);
        f[5]  = std::clamp((eosSc[i] + 3.0f) * 0.35f, -3.0f, 3.0f);
        f[6]  = std::clamp(float(baseCost - ci.lexicalCost) / 400.0f, -3.0f, 3.0f);
        f[7]  = std::clamp(float(ci.lexicalCost) / (250.0f * std::max(1.0f, cLen)), 0.0f, 4.0f);
        f[8]  = (i == 0) ? 1.0f : 0.0f;
        f[9]  = float(std::log1p(double(i)) / 2.5);
        f[10] = context.length > 0 ? 1.0f : 0.0f;
        f[11] = float(std::min<NSUInteger>(context.length, 16)) / 16.0f;
        f[12] = std::min(cLen / 10.0f, 2.0f);
        f[13] = std::clamp((cLen - t0Len) / 4.0f, -2.0f, 2.0f);
        f[14] = std::clamp(float(keyDigits) / (4.0f * std::max(1.0f, cLen)), 0.2f, 2.0f);
        f[15] = ci.composedInitials ? 1.0f : 0.0f;
        f[16] = (topIsExact && ci.composedInitials) ? 1.0f : 0.0f;
        f[17] = ci.corrected ? 1.0f : 0.0f;
        f[18] = fromBigram[i] ? 1.0f : 0.0f;
        f[19] = (ci.text.length == 2) ? 1.0f : 0.0f;
        f[20] = (ci.text.length == 1) ? 1.0f : 0.0f;
        f[21] = (ci.text.length >= 5) ? 1.0f : 0.0f;
        f[22] = (protectShortTop && baseCost <= 760) ? 1.0f : 0.0f;
        f[23] = std::clamp(sylDelta / 60.0f, -3.0f, 3.0f);
        f[24] = hasT9Pairs ? std::clamp((biAvg[i] - bestOtherBiAvg) * 0.55f, -4.0f, 4.0f) : 0.0f;
        f[25] = hasT9Pairs ? std::clamp((biWorst[i] - biWorst[0]) * 0.35f, -4.0f, 4.0f) : 0.0f;

#ifdef QP_T9_DUMP_FEATS
        if (dumpFeats) {
            [dumpCands addObject:ci.text];
            [dumpBases addObject:@(baseVal)];
            NSMutableArray *fRow = [NSMutableArray arrayWithCapacity:qp_t9_mlp::kInDim];
            for (int fi = 0; fi < qp_t9_mlp::kInDim; ++fi) [fRow addObject:@(f[fi])];
            [dumpFeats addObject:fRow];
        }
        float res = (i == 0 || noT9Mlp) ? 0.0f : qp_t9_mlp::evalResidual(f);
#else
        float res = (i == 0) ? 0.0f : qp_t9_mlp::evalResidual(f);
#endif
        double totalVal = baseVal + double(res);
        if (i == 0) top0Score = totalVal;
        order.push_back({totalVal, i});
    }
#ifdef QP_T9_DUMP_FEATS
    if (featOutPath && dumpFeats.count > 0) {
        NSDictionary *rec = @{@"key": key ?: @"", @"ctx": context ?: @"",
                              @"cands": dumpCands, @"base": dumpBases, @"feats": dumpFeats};
        NSData *jd = [NSJSONSerialization dataWithJSONObject:rec options:0 error:nil];
        if (jd) {
            FILE *fp = fopen(featOutPath, "ab");
            if (fp) {
                fwrite(jd.bytes, 1, jd.length, fp);
                fputc('\n', fp);
                fclose(fp);
            }
        }
    }
#endif

    std::stable_sort(order.begin(), order.end(), [](const auto &a, const auto &b) {
        return a.first > b.first;
    });
    if (strong && context.length > 0 && order[0].second != 0 && (order[0].first - top0Score) >= 1.1) {
        *strong = YES;
    }

    NSMutableSet<Candidate *> *pooledSet = [NSMutableSet setWithArray:pooled];
    NSMutableArray<Candidate *> *result = [NSMutableArray arrayWithCapacity:list.count + 4];
    for (const auto &entry : order) {
        [result addObject:pooled[entry.second]];
    }
    for (Candidate *c in list) {
        if (![pooledSet containsObject:c]) [result addObject:c];
    }
    return result;
}
#endif
