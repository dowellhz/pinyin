#pragma mark - Callout & Timers

- (void)updateCalloutForIndex:(NSInteger)index overrideText:(NSString *)overrideText {
    if (index == NSNotFound || index < 0 || index >= (NSInteger)_keys.count || _trackpadActive) {
        _callout.hidden = YES;
        return;
    }
    QPKeySpec *k = _keys[(NSUInteger)index];
    if (k.t9Style) {
        if (!overrideText.length) {
            _callout.hidden = YES;
            return;
        }
    } else if (k.kind != QPKeyCharacter || k.systemStyle) {
        _callout.hidden = YES;
        return;
    }
    // Tightly bound callout layer around the active key (~0.3 MiB @3x instead of full-grid 5.8 MiB IOSurface).
    CGFloat gridW = CGRectGetWidth(self.bounds);
    CGFloat padX = MAX(CGRectGetWidth(k.frame) * 0.45, 22.0);
    CGFloat minX = MAX(0.0, floor(CGRectGetMinX(k.frame) - padX));
    CGFloat maxX = MIN(MAX(54.0, gridW), ceil(CGRectGetMaxX(k.frame) + padX));
    CGRect box = CGRectMake(minX,
                            floor(CGRectGetMinY(k.frame) - 62.0),
                            MAX(54.0, maxX - minX),
                            ceil(CGRectGetHeight(k.frame) + 74.0));
    _callout.frame = box;
    _callout.theme = _theme;
    _callout.text = overrideText.length ? overrideText : k.label;
    _callout.keyFrameInOverlay = CGRectOffset(k.frame, -box.origin.x, -box.origin.y);
    _callout.hidden = NO;
    [_callout setNeedsDisplay];
}

- (void)updateCalloutForIndex:(NSInteger)index {
    [self updateCalloutForIndex:index overrideText:nil];
}

- (void)stopBackspaceTimer {
    [_backspaceTimer invalidate];
    _backspaceTimer = nil;
    _backspaceTicks = 0;
}

- (void)startBackspaceRepeat {
    [self stopBackspaceTimer];
    __weak QPKeyGridView *weakSelf = self;
    _backspaceTimer = [NSTimer scheduledTimerWithTimeInterval:0.38 repeats:NO block:^(NSTimer *t) {
        (void)t;
        QPKeyGridView *strong = weakSelf;
        if (!strong) return;
        strong->_backspaceTimer = [NSTimer scheduledTimerWithTimeInterval:0.078 repeats:YES block:^(NSTimer *rt) {
            (void)rt;
            QPKeyGridView *s = weakSelf;
            if (!s) return;
            s->_backspaceTicks++;
            [s.delegate keyGridPlayFeedback:s isModifier:YES];
            [s.delegate keyGridDidTapBackspace:s accelerated:(s->_backspaceTicks > 12)];
        }];
    }];
}

- (void)stopSpaceHoldTimer {
    [_spaceHoldTimer invalidate];
    _spaceHoldTimer = nil;
}

- (void)stopReturnHoldTimer {
    [_returnHoldTimer invalidate];
    _returnHoldTimer = nil;
}

- (void)startReturnHold {
    [self stopReturnHoldTimer];
    _returnLongPressed = NO;
    __weak QPKeyGridView *weakSelf = self;
    _returnHoldTimer = [NSTimer scheduledTimerWithTimeInterval:0.36 repeats:NO block:^(NSTimer *t) {
        (void)t;
        QPKeyGridView *s = weakSelf;
        if (!s) return;
        s->_returnLongPressed = YES;
        [s.delegate keyGridPlayFeedback:s isModifier:YES];
        [s.delegate keyGridDidLongPressReturn:s];
    }];
}

- (void)startSpaceHoldAtX:(CGFloat)x {
    [self stopSpaceHoldTimer];
    _trackpadAnchorX = x;
    __weak QPKeyGridView *weakSelf = self;
    _spaceHoldTimer = [NSTimer scheduledTimerWithTimeInterval:0.36 repeats:NO block:^(NSTimer *t) {
        (void)t;
        QPKeyGridView *s = weakSelf;
        if (!s) return;
        s->_trackpadActive = YES;
        s->_callout.hidden = YES;
        [s.delegate keyGridPlayFeedback:s isModifier:YES];
        [s setNeedsDisplay];
    }];
}

#pragma mark - Key Execution

- (void)commitKeyAtIndex:(NSInteger)index {
    if (index == NSNotFound || index < 0 || index >= (NSInteger)_keys.count) return;
    QPKeySpec *k = _keys[(NSUInteger)index];
    switch (k.kind) {
        case QPKeyCharacter:
            [self.delegate keyGrid:self didTapText:k.output];
            if (_shiftState == QPShiftOnce) {
                _shiftState = QPShiftLower;
                [self.delegate keyGrid:self didChangeShift:_shiftState];
                [self rebuildKeys];
            }
            break;
        case QPKeyApostrophe:
            [self.delegate keyGridDidTapApostrophe:self];
            break;
        case QPKeyShift: {
            NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
            if (_shiftState == QPShiftOnce && (now - _lastShiftTap) < 0.35) {
                _shiftState = QPShiftCaps;
            } else if (_shiftState == QPShiftLower) {
                _shiftState = QPShiftOnce;
            } else {
                _shiftState = QPShiftLower;
            }
            _lastShiftTap = now;
            [self.delegate keyGrid:self didChangeShift:_shiftState];
            [self rebuildKeys];
            break;
        }
        case QPKeyBackspace:
            // Backspace fires immediately on touch-down for snappy response.
            break;
        case QPKeyPageSwitch: {
            QPKeyPage nextPage = k.targetPage;
            _page = nextPage;
            [self cancelActiveInteractions];
            [self.delegate keyGrid:self didChangePage:nextPage];
            [self rebuildKeys];
            break;
        }
        case QPKeySpace:
            if (!_trackpadActive) [self.delegate keyGridDidTapSpace:self];
            break;
        case QPKeyLanguage:
            _page = QPKeyPageLetters;
            [self.delegate keyGridDidToggleLanguage:self];
            break;
        case QPKeyReturn:
            if (!_returnLongPressed) [self.delegate keyGridDidTapReturn:self];
            break;
        case QPKeyGlobe:
            break;
    }
}

#pragma mark - Multi-Touch Rollover Handling

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    for (UITouch *touch in touches) {
        // Multi-touch rollover: commit any previous character OR Space ('选词') touch still held down!
        for (UITouch *existing in [[_activeTouches keyEnumerator] allObjects]) {
            if (existing == touch) continue;
            NSInteger prevIdx = [_activeTouches objectForKey:existing].integerValue;
            BOOL wasSwipedUp = [_swipedUpTouches containsObject:existing];
            [_activeTouches removeObjectForKey:existing];
            [_initialTouchKeys removeObjectForKey:existing];
            [_touchStartPoints removeObjectForKey:existing];
            [_swipedUpTouches removeObject:existing];
            if (prevIdx >= 0 && prevIdx < (NSInteger)_keys.count) {
                QPKeySpec *pkSpec = _keys[(NSUInteger)prevIdx];
                if (wasSwipedUp && pkSpec.swipeUpOutput.length) {
                    [self.delegate keyGrid:self didTapSwipeUpText:pkSpec.swipeUpOutput];
                } else if (pkSpec.kind == QPKeyCharacter || (pkSpec.kind == QPKeySpace && !_trackpadActive)) {
                    [self stopSpaceHoldTimer];
                    [self commitKeyAtIndex:prevIdx];
                }
            }
        }

        CGPoint pt = [touch locationInView:self];
        NSInteger idx = [self keyIndexAtPoint:pt];
        if (idx == NSNotFound) continue;
        [_activeTouches setObject:@(idx) forKey:touch];
        [_initialTouchKeys setObject:@(idx) forKey:touch];
        [_touchStartPoints setObject:[NSValue valueWithCGPoint:pt] forKey:touch];
        [_swipedUpTouches removeObject:touch];
        [self setHighlightedKeyIndex:idx];
        QPKeySpec *k = _keys[(NSUInteger)idx];
        [self.delegate keyGridPlayFeedback:self isModifier:(k.kind != QPKeyCharacter)];

        if (k.kind == QPKeyBackspace) {
            _backspaceStartPt = pt;
            _backspaceSwipeCleared = NO;
            [self.delegate keyGridDidTapBackspace:self accelerated:NO];
            [self startBackspaceRepeat];
        } else if (k.kind == QPKeySpace && !_composing) {
            [self startSpaceHoldAtX:pt.x];
        } else if (k.kind == QPKeyReturn && !_composing) {
            [self startReturnHold];
        }
        [self updateCalloutForIndex:idx];
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    for (UITouch *touch in touches) {
        NSNumber *tracked = [_activeTouches objectForKey:touch];
        if (!tracked) continue;
        NSNumber *initNum = [_initialTouchKeys objectForKey:touch] ?: tracked;
        if (tracked.integerValue < 0 || (NSUInteger)tracked.integerValue >= _keys.count ||
            initNum.integerValue < 0 || (NSUInteger)initNum.integerValue >= _keys.count) {
            [_activeTouches removeObjectForKey:touch];
            [_initialTouchKeys removeObjectForKey:touch];
            [_touchStartPoints removeObjectForKey:touch];
            [_swipedUpTouches removeObject:touch];
            continue;
        }
        CGPoint pt = [touch locationInView:self];

        if (_trackpadActive) {
            CGFloat delta = pt.x - _trackpadAnchorX;
            NSInteger steps = (NSInteger)(delta / 9.0);
            if (steps != 0) {
                _trackpadAnchorX += steps * 9.0;
                [self.delegate keyGrid:self moveCursorBy:steps];
            }
            continue;
        }

        QPKeySpec *initKey = _keys[initNum.unsignedIntegerValue];
        NSValue *startVal = [_touchStartPoints objectForKey:touch];
        CGPoint startPt = startVal ? startVal.CGPointValue : pt;

        // 1. Backspace swipe-left gesture: slide >= 24pt left on '⌫' to wipe entire unconfirmed pinyin!
        if (initKey.kind == QPKeyBackspace) {
            if (!_backspaceSwipeCleared && (pt.x - _backspaceStartPt.x) <= -24.0 &&
                fabs(pt.y - _backspaceStartPt.y) < 34.0) {
                _backspaceSwipeCleared = YES;
                [self stopBackspaceTimer];
                [self.delegate keyGridDidSwipeClearBackspace:self];
            }
            continue;
        }

        // 2. Top-row swipe-up digit gesture (Q-P -> 1-9, 0):
        if (initKey.swipeUpOutput.length) {
            CGFloat dx = pt.x - startPt.x;
            CGFloat dy = pt.y - startPt.y;
            if (dy <= -15.0 && fabs(dx) <= fabs(dy) * 1.2 && pt.y > -95.0) {
                [_activeTouches setObject:initNum forKey:touch];
                [self setHighlightedKeyIndex:initNum.integerValue];
                if (![_swipedUpTouches containsObject:touch]) {
                    [_swipedUpTouches addObject:touch];
                    [self.delegate keyGridPlayFeedback:self isModifier:YES];
                }
                [self updateCalloutForIndex:initNum.integerValue overrideText:initKey.swipeUpOutput];
                continue;
            } else if ([_swipedUpTouches containsObject:touch] && dy > -10.0) {
                [_swipedUpTouches removeObject:touch];
                [self updateCalloutForIndex:initNum.integerValue overrideText:nil];
            }
        }

        QPKeySpec *orig = _keys[tracked.unsignedIntegerValue];
        if (orig.kind == QPKeySpace && !_composing && fabs(pt.x - _trackpadAnchorX) > 16.0) {
            [self stopSpaceHoldTimer];
            _trackpadActive = YES;
            _trackpadAnchorX = pt.x;
            _callout.hidden = YES;
            [self setNeedsDisplay];
            continue;
        }

        NSInteger idx = [self keyIndexAtPoint:pt priorIndex:tracked.integerValue];
        if (idx == NSNotFound && pt.y < -26.0) {
            // Finger slid well above the keyboard top edge: cancel current touch cleanly.
            [_activeTouches removeObjectForKey:touch];
            [_initialTouchKeys removeObjectForKey:touch];
            [_touchStartPoints removeObjectForKey:touch];
            [_swipedUpTouches removeObject:touch];
            [self stopReturnHoldTimer];
            [self setHighlightedKeyIndex:NSNotFound];
            _callout.hidden = YES;
            continue;
        }
        if (idx != NSNotFound && idx != tracked.integerValue) {
            [self stopSpaceHoldTimer];
            [self stopReturnHoldTimer];
            [_swipedUpTouches removeObject:touch];
            [_activeTouches setObject:@(idx) forKey:touch];
            [self setHighlightedKeyIndex:idx];
            [self updateCalloutForIndex:idx];
        }
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    BOOL exitedTrackpad = NO;
    for (UITouch *touch in touches) {
        NSNumber *tracked = [_activeTouches objectForKey:touch];
        NSNumber *initNum = [_initialTouchKeys objectForKey:touch];
        BOOL wasSwipedUp = [_swipedUpTouches containsObject:touch];
        [_activeTouches removeObjectForKey:touch];
        [_initialTouchKeys removeObjectForKey:touch];
        [_touchStartPoints removeObjectForKey:touch];
        [_swipedUpTouches removeObject:touch];
        if (!tracked && !initNum) continue;
        [self stopBackspaceTimer];
        [self stopSpaceHoldTimer];
        [self stopReturnHoldTimer];
        if (wasSwipedUp && initNum &&
            initNum.integerValue >= 0 && (NSUInteger)initNum.integerValue < _keys.count) {
            QPKeySpec *ik = _keys[initNum.unsignedIntegerValue];
            if (ik.swipeUpOutput.length) {
                [self.delegate keyGrid:self didTapSwipeUpText:ik.swipeUpOutput];
            }
        } else if (tracked &&
                   tracked.integerValue >= 0 && (NSUInteger)tracked.integerValue < _keys.count) {
            [self commitKeyAtIndex:tracked.integerValue];
        }
        _returnLongPressed = NO;
        _backspaceSwipeCleared = NO;
        if (_trackpadActive) {
            _trackpadActive = NO;
            exitedTrackpad = YES;
        }
    }
    if (_activeTouches.count == 0) {
        [self setHighlightedKeyIndex:NSNotFound];
        _callout.hidden = YES;
    }
    if (exitedTrackpad) {
        [self setNeedsDisplay];
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    for (UITouch *touch in touches) {
        [_activeTouches removeObjectForKey:touch];
        [_initialTouchKeys removeObjectForKey:touch];
        [_touchStartPoints removeObjectForKey:touch];
        [_swipedUpTouches removeObject:touch];
    }
    [self stopBackspaceTimer];
    [self stopSpaceHoldTimer];
    [self stopReturnHoldTimer];
    _returnLongPressed = NO;
    _backspaceSwipeCleared = NO;
    _trackpadActive = NO;
    _highlightedIndex = NSNotFound;
    _callout.hidden = YES;
    [self setNeedsDisplay];
}
