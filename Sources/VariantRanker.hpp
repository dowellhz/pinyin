#pragma once
#include "VariantProposer.hpp"
#include "VariantMlpWeights.hpp"

// Unified spelling repair, mixed-pinyin, and abbreviation ranking.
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

inline NSArray<Candidate *> *rank(const Channel &channel, Model &net, LocalRank *localModel,
                                 Engine *literal, NSString *context, NSString *input,
                                 NSArray<Candidate *> *items, NSArray<Candidate *> *base,
                                 bool allowEdits, std::unique_ptr<SearchState> *cache) {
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
    if (parseable && full && !first.rawLetters && first.text.length <= 4 &&
        (index.matches(first.text, key, true) ||
         (!first.sentencePrefixLength && !first.corrected && !first.composedInitials && !hasRepeat &&
          literalFullCost <= int(first.text.length) * 310)))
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
        // On long unparseable sentences (25..54 letters) with a clean physical/phonetic 1-edit full-pinyin repair
        // (excluding non-QWERTY-adjacent deletions like `shme -> she` which are mixed-pinyin abbreviations),
        // prune slow multi-path mixed-pinyin beam expansion so synchronous ranking finishes in ~2..3 ms.
        const bool trailingSingleInitial = !parseable && n >= 4 &&
            (((leftMask >> (n - 1)) & 1ULL) && index.validInitial[key[n - 1] - 'a']);
        const bool trailingDigraphInitial = !parseable && n >= 5 &&
            (((leftMask >> (n - 2)) & 1ULL) && key[n - 1] == 'h' &&
             (key[n - 2] == 'z' || key[n - 2] == 'c' || key[n - 2] == 's'));
        bool topIsPhysical1Edit = false;
        if (!parseable && n >= 25 && !proposals.empty() && !proposals.front().twoEdit) {
            const auto &p0 = proposals.front();
            if (p0.kind == EditKind::phonetic || p0.kind == EditKind::repeat ||
                p0.kind == EditKind::swap || p0.kind == EditKind::adjacent) {
                topIsPhysical1Edit = (bestPropLex <= int(n) * 126);
            } else if (p0.kind == EditKind::omit) {
                topIsPhysical1Edit = (bestPropLex <= int(n) * 114);
            } else if (p0.kind == EditKind::insert && p0.spelling.size() + 1 == n) {
                size_t diffIdx = 0;
                while (diffIdx < p0.spelling.size() && key[diffIdx] == p0.spelling[diffIdx]) ++diffIdx;
                const bool adjDel = (diffIdx > 0 && isAdjacentKey(key[diffIdx], key[diffIdx - 1])) ||
                                    (diffIdx + 1 < n && isAdjacentKey(key[diffIdx], key[diffIdx + 1]));
                topIsPhysical1Edit = adjDel && (bestPropLex <= int(n) * 124);
            }
        }
        const bool fastLong1Edit = topIsPhysical1Edit && !trailingSingleInitial && !trailingDigraphInitial;
        if (fastLong1Edit) {
            paths.clear();
        }
        const size_t propCap = fastLong1Edit
                                   ? std::min<size_t>(proposals.size(),
                                                      (proposals.size() > 2 && bestPropLex + 180 <= proposals[1].lexCost) ? 2u : 3u)
                                   : proposals.size();
        for (size_t idx = 0; idx < propCap && options.size() < 22; ++idx) {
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
            const NSUInteger perProp = parseable ? 3 : (fastLong1Edit ? (idx == 0 ? 4 : 1) : (idx < 2 ? 5 : 3));
            const NSUInteger maxCandLen = 16;
            NSString *query = @(prop.spelling.c_str());
            NSMutableOrderedSet<NSString *> *propWords = nil;
            if (fastLong1Edit && idx > 0) {
                propWords = [NSMutableOrderedSet orderedSetWithCapacity:1];
                NSString *exact = [literal exactChinese:query];
                if (exact.length >= 2 && exact.length <= maxCandLen && han(exact)) [propWords addObject:exact];
            } else {
                NSArray<Candidate *> *looked = [literal lookup:query];
                propWords = [NSMutableOrderedSet orderedSetWithArray:QPCompleteCandidates(literal, query, looked, perProp)];
                if (maxCandLen > 12 && propWords.count < perProp) {
                    for (Candidate *c in looked) {
                        if (c.consumed == query.length && !c.personalName && c.text.length > 12 &&
                            c.text.length <= maxCandLen && han(c.text))
                            [propWords addObject:c.text];
                        if (propWords.count >= perProp) break;
                    }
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
            const bool skipCleanLongBigram = (parseable && !hasRepeat && original && original.length >= 5 &&
                                              parseOrigCost <= int(original.length) * 270) ||
                                             (fastLong1Edit && idx > 0);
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
                            // Context-free Viterbi often merges a clause-final modal question particle `ma` (`吗`)
                            // into a lexical noun compound (`大妈`, `好马`, `代码`). Let the 8M LM with <eos> arbitrate.
                            if (m >= 6 && [sounds[m - 1] isEqualToString:@"ma"] && baseChars[m - 1] != u'吗') {
                                unichar qChars[16];
                                std::memcpy(qChars, baseChars, size_t(m) * sizeof(unichar));
                                qChars[m - 1] = u'吗';
                                NSString *qs = [NSString stringWithCharacters:qChars length:m];
                                if (![propWords containsObject:qs] && acceptable(qs) && index.matches(qs, prop.spelling, false)) {
                                    pushOpt(qs, Source::edit, ev - .18, isPhon, 4, eBit, prop.lexCost, 1.0f, prop.qwertyBonus);
                                }
                            }
                        }
                        if (!fastLong1Edit) {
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
    const bool v1UseEos = qp_native::v1EosBeta() > 0.0;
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

    // On 22+ letter mid-sentence typing after an earlier interior typo (unfinished consonant initial at the tail
    // `unparseMinR + 2 >= n` PLUS an earlier interior break `unparseMaxL + 3 < unparseMinR`), skip the neural
    // mixed-pinyin beam so intermediate consonant keystrokes never backlog the worker queue.
    const size_t unparseMaxL = !parseable && leftMask ? (63 - size_t(__builtin_clzll(leftMask))) : n;
    const size_t unparseMinR = !parseable && rightMask ? size_t(__builtin_ctzll(rightMask)) : 0;
    const bool midTypingAfterInteriorTypo = !parseable && n >= 22 && !hasAny1EditProposal &&
                                            topPathSylRatio >= 0.80f &&
                                            unparseMinR + 2 >= n && unparseMaxL + 3 < unparseMinR;
    const bool skipBeam = midTypingAfterInteriorTypo ||
                          (hasStrongEditKind && preBeamSource == Source::edit &&
                           ((bestEditScore >= -4.8 && preBeamTop >= 3.0) || (bestEditScore >= -5.65 && preBeamTop >= 4.5)));
    if (!paths.empty() && !skipBeam && !cancelled()) {
        std::unique_ptr<SearchState> transient;
        auto &state = cache ? *cache : transient;
        if (!state) state = std::make_unique<SearchState>();
        const double beamBase = hasStrongEditKind ? 0.65 : 0.85;
        const size_t maxBeamPaths = (n >= 24) ? 1 : ((n >= 18) ? 2 : paths.size());
        const size_t purePathsCap = hasStrongEditKind ? 1 : std::min(paths.size(), maxBeamPaths);
        std::vector<Path> purePaths(paths.begin(), paths.begin() + purePathsCap);
        struct BeamCand { NSString *word; float avg; double cost; float sylRat; };
        std::vector<BeamCand> beamCands;
        float bestBeamAvg = float(bestEditScore);
        std::vector<float> pathRatios(purePaths.size(), 0.0f);
        for (size_t pi = 0; pi < purePaths.size(); ++pi)
            pathRatios[pi] = pathFullSylRatio(purePaths[pi].second);
        const size_t longBeamWidth = (n >= 24) ? 6 : ((n >= 18) ? 8 : 0);
        state->runIndexed(purePaths, index, net, context ?: @"", [&](NSString *s, double score, double cost, size_t pi) {
            const float fsc = float(score);
            if (fsc > bestBeamAvg) bestBeamAvg = fsc;
            beamCands.push_back({s, fsc, cost, pathRatios[pi]});
        }, longBeamWidth);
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
