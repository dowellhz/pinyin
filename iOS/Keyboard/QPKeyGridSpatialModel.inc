#pragma mark - Bayesian Gaussian Touch Model & Mandarin Pinyin Spatial Priors

// Returns log-prior bias for ambiguous border touches based on Mandarin Pinyin phonology.
// Note: 'i', 'u', 'v' can NEVER start a new Pinyin syllable (initial-less syllables use y/w),
// so impossible nucleus transitions like g/k/h + i or f + i are invalid in both full AND brief Pinyin!
static CGFloat pinyinTransitionPrior(NSString *tail, unichar c) {
    if (!tail.length || c < 'a' || c > 'z') return 0.0;
    unichar p1 = [tail characterAtIndex:tail.length - 1];
    unichar p2 = (tail.length >= 2) ? [tail characterAtIndex:tail.length - 2] : 0;

    // 1. After vowel + 'n' (an/en/in/on/un): 'g' completes nasal velar final (ang/eng/ing/ong),
    // protecting 'g' against adjacent 'f' and 'h' border slips.
    if (p1 == 'n' && (p2 == 'a' || p2 == 'e' || p2 == 'i' || p2 == 'o' || p2 == 'u' || p2 == 'v')) {
        if (c == 'g') return 0.52;
        if (c == 'f' || c == 'h') return -0.18;
    }
    // 2. After retroflex digraphs zh/ch/sh or 'r':
    if ((p1 == 'h' && (p2 == 'z' || p2 == 'c' || p2 == 's')) || p1 == 'r') {
        if (c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u') return 0.30;
        if (c == 'v') return -0.55;
        return 0.0;
    }
    // 3. After palatals j/q/x: ONLY i, u, v can be nuclei; protects U from Y and I from O!
    if (p1 == 'j' || p1 == 'q' || p1 == 'x') {
        if (c == 'i' || c == 'u' || c == 'v') return 0.45;
        if (c == 'a' || c == 'e' || c == 'o' || c == 'y' || c == 'p') return -0.45;
        return 0.0;
    }
    // 4. After velars g/k/h: 'i' and 'v' are 100% impossible (protects U from adjacent I!).
    if (p1 == 'g' || p1 == 'k' || p1 == 'h') {
        if (c == 'a' || c == 'e' || c == 'o' || c == 'u') return 0.30;
        if (c == 'i' || c == 'v') return -0.60;
        return 0.0;
    }
    // 5. After labials b/p/m/f and alveolars d/t:
    if (p1 == 'b' || p1 == 'p' || p1 == 'm' || p1 == 'f' || p1 == 'd' || p1 == 't') {
        if (p1 == 'f' && c == 'i') return -0.60; // 'fi' does not exist in Mandarin
        if (c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u') return 0.25;
        if (c == 'v') return -0.55;
        return 0.0;
    }
    // 6. After z/c/s: 'h' (zh/ch/sh) and core vowels are primary continuations.
    if (p1 == 'z' || p1 == 'c' || p1 == 's') {
        if (c == 'h') return 0.40;
        if (c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u') return 0.24;
        if (c == 'v') return -0.55;
        return 0.0;
    }
    // 7. After vowel nuclei: nasal 'n' (protected from b/m) & 'g' and valid diphthong tails.
    if (p1 == 'a' || p1 == 'e' || p1 == 'i' || p1 == 'o' || p1 == 'u' || p1 == 'v') {
        if (c == 'n') return 0.34;
        if (c == 'g' && p2 == 'n') return 0.45;
        if ((p1 == 'a' && (c == 'i' || c == 'o')) ||
            (p1 == 'e' && (c == 'i' || c == 'r')) ||
            (p1 == 'i' && (c == 'a' || c == 'e' || c == 'o' || c == 'u')) ||
            (p1 == 'o' && c == 'u') ||
            (p1 == 'u' && (c == 'a' || c == 'e' || c == 'i' || c == 'o'))) {
            return 0.22;
        }
    }
    return 0.0;
}

- (CGRect)effectiveHitRectForKey:(QPKeySpec *)k {
    CGRect f = k.frame;
    // Asymmetric guard zones on destructive / mode-switch keys so adjacent letters ('m', 'z', Row 3) win border taps!
    if (k.kind == QPKeyBackspace) {
        f.origin.x += 4.5;
        f.size.width = MAX(20.0, f.size.width - 4.5);
    } else if ((k.kind == QPKeyShift || k.kind == QPKeyApostrophe) && _page == QPKeyPageLetters) {
        f.size.width = MAX(20.0, f.size.width - 3.5);
    } else if (k.kind == QPKeyPageSwitch || k.kind == QPKeyLanguage || k.kind == QPKeyReturn) {
        f.origin.y += 3.0;
        f.size.height = MAX(20.0, f.size.height - 3.0);
    } else if (k.kind == QPKeyCharacter && _page == QPKeyPageLetters) {
        if ([k.output.lowercaseString isEqualToString:@"m"]) {
            f.size.width += 4.0;
        } else if ([k.output.lowercaseString isEqualToString:@"z"]) {
            f.origin.x -= 3.5;
            f.size.width += 3.5;
        }
    }
    return f;
}

- (NSInteger)keyIndexAtPoint:(CGPoint)pt priorIndex:(NSInteger)priorIdx {
    if (!_keys.count || !_rowIndices.count) return NSNotFound;
    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    if (pt.y < -18.0 || pt.y > H + 18.0) return NSNotFound;

    if (_horizontalKeyInset > 16.0 &&
        (pt.x < _horizontalKeyInset - 12.0 || pt.x > W - _horizontalKeyInset + 12.0)) return NSNotFound;

    // Exclude active vertical fold/hinge reserved region BEFORE any press-lock or edge tolerance.
    CGRect foldRect = _verticalFold;
    if (!CGRectIsEmpty(foldRect) &&
        pt.x >= CGRectGetMinX(foldRect) - 2.0 && pt.x <= CGRectGetMaxX(foldRect) + 2.0) {
        return NSNotFound;
    }

    // 1. Press-lock hysteresis: keep currently held key during slight thumb roll-off on release (~5.5pt collar).
    if (priorIdx != NSNotFound && priorIdx >= 0 && priorIdx < (NSInteger)_keys.count) {
        QPKeySpec *held = _keys[(NSUInteger)priorIdx];
        if (held.kind != QPKeyGlobe && CGRectContainsPoint(CGRectInset(held.frame, -5.5, -6.5), pt)) {
            return priorIdx;
        }
    }

    if ([self usesT9Grid]) {
        if (W >= 560.0) {
            CGFloat minX = CGFLOAT_MAX, maxX = -CGFLOAT_MAX;
            for (QPKeySpec *k in _keys) {
                minX = MIN(minX, CGRectGetMinX(k.frame));
                maxX = MAX(maxX, CGRectGetMaxX(k.frame));
            }
            if (pt.x < minX - 24.0 || pt.x > maxX + 24.0) return NSNotFound;
        }
        for (NSUInteger i = 0; i < _keys.count; ++i) {
            QPKeySpec *k = _keys[i];
            if (k.kind != QPKeyGlobe && CGRectContainsPoint(CGRectInset(k.frame, -1.2, -2.0), pt)) {
                return (NSInteger)i;
            }
        }
        NSUInteger bestRow = 0;
        CGFloat bestDY = CGFLOAT_MAX;
        for (NSUInteger r = 0; r < _rowIndices.count; ++r) {
            NSArray<NSNumber *> *row = _rowIndices[r];
            if (!row.count) continue;
            CGRect f = _keys[row.firstObject.unsignedIntegerValue].frame;
            CGFloat dy = fabs(pt.y - CGRectGetMidY(f));
            if (dy < bestDY) {
                bestDY = dy;
                bestRow = r;
            }
        }
        NSInteger bestKey = NSNotFound;
        CGFloat bestDX = CGFLOAT_MAX;
        for (NSNumber *num in _rowIndices[bestRow]) {
            NSUInteger idx = num.unsignedIntegerValue;
            QPKeySpec *k = _keys[idx];
            if (k.kind == QPKeyGlobe) continue;
            CGFloat dx = 0.0;
            if (pt.x < CGRectGetMinX(k.frame)) dx = CGRectGetMinX(k.frame) - pt.x;
            else if (pt.x > CGRectGetMaxX(k.frame)) dx = pt.x - CGRectGetMaxX(k.frame);
            else dx = -1000.0 + fabs(pt.x - CGRectGetMidX(k.frame)) * 0.01;
            if (dx < bestDX) {
                bestDX = dx;
                bestKey = (NSInteger)idx;
            }
        }
        return bestKey;
    }

    if (_splitGutterMaxX > _splitGutterMinX + 20.0 &&
        pt.x > _splitGutterMinX + 14.0 && pt.x < _splitGutterMaxX - 14.0) {
        return NSNotFound;
    }

    // 2. Sweet-Spot Core Guarantee (LatinIME Neutral Area): if touch falls firmly inside a letter key's
    // inner 66% core (shifted +2.2pt down for thumb-pad contact centroid), select it immediately.
    if (_page == QPKeyPageLetters) {
        for (NSUInteger i = 0; i < _keys.count; ++i) {
            QPKeySpec *k = _keys[i];
            if (k.kind != QPKeyCharacter) continue;
            CGRect core = CGRectInset(k.frame, CGRectGetWidth(k.frame) * 0.17, CGRectGetHeight(k.frame) * 0.17);
            core.origin.y += 2.0;
            if (CGRectContainsPoint(core, pt)) {
                return (NSInteger)i;
            }
        }
    }

    // 3. Bayesian Touch Criterion (Bi & Zhai, UIST 2013) across letter candidates on Letters page:
    // Combines 2D anisotropic Gaussian touch distribution (with ergonomic thumb centroid & bezel-reach offsets)
    // and Mandarin Pinyin transition log-priors for touches in ambiguous border/gap zones!
    if (_page == QPKeyPageLetters && _rowIndices.count >= 4) {
        CGRect r4Sample = _keys[_rowIndices[3].firstObject.unsignedIntegerValue].frame;
        // Only run 2D letter Bayesian arbitration above Row 4's guarded boundary.
        if (pt.y < CGRectGetMinY(r4Sample) + 3.0) {
            BOOL overRow4Space = (pt.y >= CGRectGetMinY(r4Sample) - 1.5);
            if (overRow4Space) {
                BOOL inSpaceX = NO;
                for (NSNumber *num in _rowIndices[3]) {
                    QPKeySpec *rk = _keys[num.unsignedIntegerValue];
                    if (rk.kind == QPKeySpace && pt.x >= CGRectGetMinX(rk.frame) && pt.x <= CGRectGetMaxX(rk.frame)) {
                        inSpaceX = YES;
                        break;
                    }
                }
                if (!inSpaceX) overRow4Space = NO;
            }
            if (!overRow4Space) {
                NSInteger bestLetter = NSNotFound;
                CGFloat bestScore = -1e9;
                for (NSUInteger r = 0; r < 3; ++r) {
                    for (NSNumber *num in _rowIndices[r]) {
                        NSUInteger idx = num.unsignedIntegerValue;
                        QPKeySpec *k = _keys[idx];
                        if (k.kind == QPKeyGlobe) continue;
                        CGRect hf = [self effectiveHitRectForKey:k];
                        // Ergonomic sweet-spot mean: +2.4pt downward thumb-pad bias, +/-1.2pt inward bezel bias on Q/A/P/L.
                        CGFloat muX = CGRectGetMidX(hf);
                        if (muX < W * 0.11 && k.kind == QPKeyCharacter) muX += 1.2;
                        else if (muX > W * 0.89 && k.kind == QPKeyCharacter) muX -= 1.2;
                        CGFloat muY = CGRectGetMidY(hf) + (k.kind == QPKeyCharacter ? 2.4 : 1.5);
                        CGFloat sigX = MAX(14.0, CGRectGetWidth(hf) * 0.53);
                        CGFloat sigY = MAX(16.0, CGRectGetHeight(hf) * 0.55);
                        if (k.kind == QPKeyBackspace) sigX *= 0.86; // steeper falloff on Backspace left border

                        CGFloat dx = (pt.x - muX) / sigX;
                        CGFloat dy = (pt.y - muY) / sigY;
                        CGFloat logLikelihood = -0.5 * (dx * dx + dy * dy);
                        CGFloat logPrior = 0.0;
                        if (!_englishMode && k.kind == QPKeyCharacter && _pinyinTail.length && k.output.length == 1) {
                            unichar ch = [k.output.lowercaseString characterAtIndex:0];
                            logPrior = pinyinTransitionPrior(_pinyinTail, ch);
                        }
                        CGFloat posterior = logLikelihood + logPrior;
                        if (posterior > bestScore) {
                            bestScore = posterior;
                            bestLetter = (NSInteger)idx;
                        }
                    }
                }
                if (bestLetter != NSNotFound) return bestLetter;
            }
        }
    }

    // 4. General row/column geometric fallback (Row 4 & 123/#+= symbol pages).
    CGFloat adjY = pt.y - 2.4;
    NSUInteger bestRow = 0;
    CGFloat bestDY = CGFLOAT_MAX;
    for (NSUInteger r = 0; r < _rowIndices.count; ++r) {
        NSArray<NSNumber *> *row = _rowIndices[r];
        if (!row.count) continue;
        CGRect f = _keys[row.firstObject.unsignedIntegerValue].frame;
        CGFloat rowMidY = CGRectGetMidY(f) + (r == 3 ? 2.5 : 0.0);
        CGFloat dy = fabs(adjY - rowMidY);
        if (dy < bestDY) {
            bestDY = dy;
            bestRow = r;
        }
    }

    NSArray<NSNumber *> *row = _rowIndices[bestRow];
    NSInteger bestKey = NSNotFound;
    CGFloat bestDX = CGFLOAT_MAX;
    for (NSNumber *num in row) {
        NSUInteger idx = num.unsignedIntegerValue;
        QPKeySpec *k = _keys[idx];
        if (k.kind == QPKeyGlobe) continue;
        CGRect hf = [self effectiveHitRectForKey:k];
        CGFloat dx = 0.0;
        if (pt.x < CGRectGetMinX(hf)) dx = CGRectGetMinX(hf) - pt.x;
        else if (pt.x > CGRectGetMaxX(hf)) dx = pt.x - CGRectGetMaxX(hf);
        else dx = -1000.0 + fabs(pt.x - CGRectGetMidX(hf)) * 0.01;
        if (dx < bestDX) {
            bestDX = dx;
            bestKey = (NSInteger)idx;
        }
    }
    return bestKey;
}

- (NSInteger)keyIndexAtPoint:(CGPoint)pt {
    return [self keyIndexAtPoint:pt priorIndex:NSNotFound];
}
