NS_ASSUME_NONNULL_BEGIN

#pragma mark - Candidate Selection, Theme Switcher & Overlays

- (NSInteger)resolvedSessionIndexForCandidate:(nullable Candidate *)expected fallbackIndex:(NSUInteger)index {
    NSArray<Candidate *> *items = _session.items;
    if (!items.count) return NSNotFound;
    if (!expected) return (index < items.count) ? (NSInteger)index : NSNotFound;
    if (index < items.count) {
        Candidate *cur = items[index];
        if ([cur.text isEqualToString:expected.text] && cur.consumed == expected.consumed) {
            return (NSInteger)index;
        }
    }
    for (NSUInteger i = 0; i < items.count; ++i) {
        Candidate *cur = items[i];
        if ([cur.text isEqualToString:expected.text] && cur.consumed == expected.consumed) {
            return (NSInteger)i;
        }
    }
    return NSNotFound;
}

- (void)candidateBar:(QPCandidateBarView *)bar
  didSelectCandidate:(nullable Candidate *)candidate
             atIndex:(NSUInteger)index {
    (void)bar;
    [self selectCandidate:candidate atIndex:index];
}

- (void)expandedView:(QPExpandedCandidatesView *)view
  didSelectCandidate:(nullable Candidate *)candidate
             atIndex:(NSUInteger)index {
    (void)view;
    [self selectCandidate:candidate atIndex:index];
}

- (void)expandedView:(QPExpandedCandidatesView *)view
   didSelectSyllable:(nullable NSString *)syllable {
    (void)view;
    [UIDevice.currentDevice playInputClick];
    id<UITextDocumentProxy> proxy = self.textDocumentProxy;
    if ([self verifyActiveProxyContinuity:proxy] != QPProxyContinuityIntact) return;
    (void)[self queryLiveProxySecureStatus:proxy];
    if ([_session selectT9Syllable:syllable]) {
        [self deliverSessionToProxy];
    }
}

- (void)selectCandidate:(nullable Candidate *)expected atIndex:(NSUInteger)index {
    [UIDevice.currentDevice playInputClick];
    if ([self verifyActiveProxyContinuity:self.textDocumentProxy] != QPProxyContinuityIntact) return;
    if (_session.items.count) {
        NSInteger resolved = [self resolvedSessionIndexForCandidate:expected fallbackIndex:index];
        if (resolved == NSNotFound) return;
        if ([_session choose:resolved]) {
            [self deliverSessionToProxy];
        }
        return;
    }
    if (_session.raw.length && index == 0) {
        NSString *literal = [self fallbackLiteralForSession];
        if (!expected || [expected.text isEqualToString:literal]) {
            [self commitRawPreedit];
        }
    }
}

- (void)candidateBar:(QPCandidateBarView *)bar didTapQuickPunctuation:(NSString *)symbol {
    (void)bar;
    [UIDevice.currentDevice playInputClick];
    _lastSpaceTime = 0;
    [self verifyContextContinuity];
    [self insertDirectPunctuationOrSymbol:symbol];
}

- (void)candidateBarDidToggleExpand:(QPCandidateBarView *)bar {
    (void)bar;
    [UIDevice.currentDevice playInputClick];
    [self collapseThemePicker];
    if (_expandedView.hidden) {
        NSArray<Candidate *> *items = [self effectiveCandidates];
        if (items.count <= 1 || _session.predicting) return;
        [self reloadExpandedCandidatesWithItems:items];
        _expandedView.hidden = NO;
        _keyGrid.hidden = YES;
        _candidateBar.expanded = YES;
    } else {
        [self collapseExpandedCandidates];
    }
}

- (void)candidateBarDidToggleLayoutMode:(QPCandidateBarView *)bar {
    (void)bar;
    [self keyGridPlayFeedback:_keyGrid isModifier:YES];
    [self dismissCandidateActionMenu];
    QPKeyboardLayoutMode nextMode = (QPSharedConfig.keyboardLayoutMode == QPKeyboardLayout9Key)
                                  ? QPKeyboardLayout26Key
                                  : QPKeyboardLayout9Key;
    if (nextMode == QPKeyboardLayout9Key && _englishMode && !_proxyForcedEnglish) {
        _englishMode = NO;
        _keyGrid.englishMode = NO;
        _candidateBar.englishMode = NO;
    }
    QPSharedConfig.keyboardLayoutMode = nextMode;
    _keyGrid.page = QPKeyPageLetters;
    [self applyLayoutModePreference];
    [self reloadThemePickerIfVisible:_keyGrid.theme];
    [self refreshCandidateUI];
    [self showToast:(nextMode == QPKeyboardLayout9Key) ? @"已切换「九宫格」" : @"已切换「26 键」"];
}

- (void)candidateBarDidToggleThemePicker:(QPCandidateBarView *)bar {
    (void)bar;
    [UIDevice.currentDevice playInputClick];
    [self dismissCandidateActionMenu];
    if (_themePickerView && !_themePickerView.hidden) {
        [self collapseThemePicker];
        return;
    }
    [self collapseExpandedCandidates];
    QPThemePickerView *picker = [[QPThemePickerView alloc] initWithFrame:_keyGrid.frame];
    __weak KeyboardViewController *weakSelf = self;
    picker.onSelectTheme = ^(NSString *tid) {
        KeyboardViewController *vc = weakSelf;
        if (!vc) return;
        [vc keyGridPlayFeedback:vc->_keyGrid isModifier:YES];
        [vc collapseThemePicker];
        QPSharedConfig.themeIdentifier = tid;
        [vc updateThemeAndProxyTraits];
        [vc refreshCandidateUI];
        [vc showToast:[NSString stringWithFormat:@"已切换「%@」", [QPKeyboardTheme displayNameForIdentifier:tid]]];
    };
    picker.onClose = ^{
        [weakSelf collapseThemePicker];
    };
    picker.verticalFold = _keyGrid.verticalFold;
    [_contentView addSubview:picker];
    _themePickerView = picker;

    _keyGrid.hidden = YES;
    _candidateBar.themePickerOpen = YES;
    [self reloadThemePickerIfVisible:_keyGrid.theme];
}

- (void)collapseThemePicker {
    if (!_themePickerView) return;
    [_themePickerView removeFromSuperview];
    _themePickerView = nil;
    _candidateBar.themePickerOpen = NO;
    if (_expandedView.hidden) {
        _keyGrid.hidden = NO;
    }
}

- (void)expandedViewDidTapCollapse:(QPExpandedCandidatesView *)view {
    (void)view;
    [UIDevice.currentDevice playInputClick];
    [self collapseExpandedCandidates];
}

- (void)expandedViewDidTapBackspace:(QPExpandedCandidatesView *)view {
    (void)view;
    [UIDevice.currentDevice playInputClick];
    [self keyGridDidTapBackspace:_keyGrid accelerated:NO];
}

- (void)expandedViewDidTapClear:(QPExpandedCandidatesView *)view {
    (void)view;
    [UIDevice.currentDevice playInputClick];
    [_session clear];
    [self deliverSessionToProxy];
}

- (void)dismissCandidateActionMenu {
    [_candidateMenuOverlay removeFromSuperview];
    _candidateMenuOverlay = nil;
}

- (void)candidateBar:(QPCandidateBarView *)bar
didLongPressCandidate:(nullable Candidate *)candidate
             atIndex:(NSUInteger)index
          sourceView:(UIView *)view {
    (void)bar;
    NSInteger resolved = [self resolvedSessionIndexForCandidate:candidate fallbackIndex:index];
    if (resolved == NSNotFound || ![_session canManage:resolved]) return;
    [self dismissCandidateActionMenu];
    _managedCandidateIndex = (NSUInteger)resolved;

    if (QPSharedConfig.hapticsEnabled) {
        if (!_hapticLight) _hapticLight = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [_hapticLight impactOccurred];
    }

    BOOL dark = [self isSystemOrProxyDark];
    QPKeyboardTheme *theme = [QPKeyboardTheme currentThemeForDark:dark];

    UIControl *overlay = [[UIControl alloc] initWithFrame:_contentView.bounds];
    overlay.backgroundColor = UIColor.clearColor;
    overlay.accessibilityIdentifier = @"cand_menu_overlay";
    [overlay addTarget:self action:@selector(dismissCandidateActionMenu) forControlEvents:UIControlEventTouchDown];

    CGFloat menuW = 136.0, menuH = 38.0;
    CGRect srcRect = view ? [view convertRect:view.bounds toView:_contentView] : CGRectMake(24, 6, 60, 36);
    CGFloat menuX = CGRectGetMidX(srcRect) - menuW * 0.5;
    menuX = MAX(8.0, MIN(menuX, CGRectGetWidth(_contentView.bounds) - menuW - 8.0));
    CGFloat menuY = CGRectGetMaxY(srcRect) + 4.0;

    UIView *pill = [[UIView alloc] initWithFrame:CGRectMake(menuX, menuY, menuW, menuH)];
    pill.backgroundColor = theme.calloutFillColor;
    pill.layer.cornerRadius = 8.5;
    pill.layer.cornerCurve = kCACornerCurveContinuous;
    pill.layer.borderWidth = 0.6;
    pill.layer.borderColor = theme.calloutBorderColor.CGColor;
    pill.layer.shadowColor = UIColor.blackColor.CGColor;
    pill.layer.shadowOpacity = dark ? 0.45 : 0.16;
    pill.layer.shadowRadius = 8.0;
    pill.layer.shadowOffset = CGSizeMake(0, 3.0);

    UIButton *pinBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    pinBtn.frame = CGRectMake(0, 0, menuW * 0.5, menuH);
    [pinBtn setTitle:@"置顶" forState:UIControlStateNormal];
    [pinBtn setTitleColor:theme.keyTextColor forState:UIControlStateNormal];
    pinBtn.titleLabel.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
    pinBtn.accessibilityIdentifier = @"cand_action_pin";
    [pinBtn addTarget:self action:@selector(onCandidateMenuPin) forControlEvents:UIControlEventTouchUpInside];
    [pill addSubview:pinBtn];

    UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(menuW * 0.5 - 0.3, 10.0, 0.6, menuH - 20.0)];
    sep.backgroundColor = theme.dividerColor;
    [pill addSubview:sep];

    UIButton *delBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    delBtn.frame = CGRectMake(menuW * 0.5, 0, menuW * 0.5, menuH);
    [delBtn setTitle:@"删词" forState:UIControlStateNormal];
    [delBtn setTitleColor:theme.keyTextColor forState:UIControlStateNormal];
    delBtn.titleLabel.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
    delBtn.accessibilityIdentifier = @"cand_action_forget";
    [delBtn addTarget:self action:@selector(onCandidateMenuForget) forControlEvents:UIControlEventTouchUpInside];
    [pill addSubview:delBtn];

    [overlay addSubview:pill];
    [_contentView addSubview:overlay];
    _candidateMenuOverlay = overlay;
}

- (void)applyManagedCandidateAction:(WordPreference)action toastPrefix:(NSString *)prefix {
    NSUInteger idx = _managedCandidateIndex;
    [self dismissCandidateActionMenu];
    if (idx >= _session.items.count || ![_session canManage:(NSInteger)idx]) return;
    NSString *word = _session.items[idx].text;
    if ([_session manage:(NSInteger)idx action:action]) {
        [self showToast:[NSString stringWithFormat:@"%@「%@」", prefix, word]];
        if (_hasMarkedText) [self deliverSessionToProxy];
        else [self refreshCandidateUI];
    }
}

- (void)onCandidateMenuPin {
    [self applyManagedCandidateAction:WordPin toastPrefix:@"已置顶"];
}

- (void)onCandidateMenuForget {
    [self applyManagedCandidateAction:WordForget toastPrefix:@"已移除"];
}

- (void)dismissActionToast {
    [_actionToast removeFromSuperview];
    _actionToast = nil;
}

- (void)showToast:(NSString *)message {
    [self dismissActionToast];
    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectZero];
    lbl.text = message;
    lbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    lbl.textColor = UIColor.whiteColor;
    lbl.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.88];
    lbl.textAlignment = NSTextAlignmentCenter;
    lbl.layer.cornerRadius = 14.0;
    lbl.layer.masksToBounds = YES;
    [lbl sizeToFit];
    CGFloat w = CGRectGetWidth(lbl.bounds) + 28.0;
    CGFloat hostW = CGRectGetWidth(_contentView.bounds);
    if (hostW < 40.0) hostW = CGRectGetWidth(self.view.bounds);
    CGFloat toastY = MAX(54.0, CGRectGetMinY(_keyGrid.frame) + 8.0);
    lbl.frame = CGRectMake((hostW - w) * 0.5, toastY, w, 28.0);
    [_contentView addSubview:lbl];
    _actionToast = lbl;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->_actionToast == lbl) {
            [UIView animateWithDuration:0.2 animations:^{ lbl.alpha = 0; }
                             completion:^(BOOL finished) { (void)finished; [lbl removeFromSuperview]; }];
        }
    });
}

#pragma mark - External Hardware Keyboard (iPad Magic / Bluetooth Keyboard)

static NSString *QPMappedChineseHardwarePunctuation(unichar c) {
    switch (c) {
        case ',': return @"，";
        case '.': return @"。";
        case '?': return @"？";
        case '!': return @"！";
        case ':': return @"：";
        case '(': return @"（";
        case ')': return @"）";
        case '[': return @"【";
        case ']': return @"】";
        case '\\': return @"、";
        default: return nil;
    }
}

- (void)handleHardwareCompositionText:(NSString *)text {
    if (!_session.raw.length && _session.t9Mode) {
        _hardwarePinyinOverride = YES;
        [self applyLayoutModePreference];
    } else if (_session.t9Mode && _session.raw.length > 0 && ![_session.raw hasPrefix:@";"]) {
        if (![self commitTopCandidateOrRaw]) return;
        _hardwarePinyinOverride = YES;
        [self applyLayoutModePreference];
    }
    _inHardwareKeyDispatch = YES;
    [self keyGrid:_keyGrid didTapText:text];
    _inHardwareKeyDispatch = NO;
    if (!_session.raw.length && _hardwarePinyinOverride) {
        _hardwarePinyinOverride = NO;
        [self applyLayoutModePreference];
    }
}

- (BOOL)handleHardwareKeyInput:(NSString * _Nullable)characters
                 modifierFlags:(UIKeyModifierFlags)flags
                       keyCode:(UIKeyboardHIDUsage)keyCode {
    BOOL isShiftKey = (keyCode == UIKeyboardHIDUsageKeyboardLeftShift ||
                       keyCode == UIKeyboardHIDUsageKeyboardRightShift);
    if (!isShiftKey) {
        _hardwareShiftTapArmed = NO;
    }
    if (flags & (UIKeyModifierCommand | UIKeyModifierControl | UIKeyModifierAlternate)) {
        if (_session.raw.length) [self commitRawPreedit];
        return NO;
    }
    if (_englishMode) {
        return NO;
    }

    NSString *chars = characters ?: @"";
    unichar c = (chars.length == 1) ? [chars characterAtIndex:0] : 0;

    if (_session.raw.length > 0) {
        if (keyCode == UIKeyboardHIDUsageKeyboardEscape) {
            [_session clear];
            [self deliverSessionToProxy];
            return YES;
        }
        if (keyCode == UIKeyboardHIDUsageKeyboardDeleteOrBackspace) {
            [self keyGridDidTapBackspace:_keyGrid accelerated:NO];
            return YES;
        }
        if (keyCode == UIKeyboardHIDUsageKeyboardReturnOrEnter ||
            keyCode == UIKeyboardHIDUsageKeypadEnter || c == '\r' || c == '\n') {
            [self keyGridDidTapReturn:_keyGrid];
            if (!_session.raw.length && _hardwarePinyinOverride) {
                _hardwarePinyinOverride = NO;
                [self applyLayoutModePreference];
            }
            return YES;
        }
        if (keyCode == UIKeyboardHIDUsageKeyboardSpacebar || c == ' ') {
            [self keyGridDidTapSpace:_keyGrid];
            return YES;
        }
        if (!(flags & UIKeyModifierShift) && c >= '1' && c <= '9') {
            NSArray<Candidate *> *items = [self effectiveCandidates];
            NSUInteger idx = (NSUInteger)(c - '1');
            if (idx < items.count) {
                [self selectCandidate:items[idx] atIndex:idx];
            }
            return YES;
        }
        if (c == '\'') {
            [self keyGridDidTapApostrophe:_keyGrid];
            return YES;
        }
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) {
            [self handleHardwareCompositionText:chars];
            return YES;
        }
        NSString *mapped = QPMappedChineseHardwarePunctuation(c);
        if (mapped) {
            [self insertDirectPunctuationOrSymbol:mapped];
            return YES;
        }
        return NO;
    }

    BOOL shiftedOrCaps = ((flags & (UIKeyModifierShift | UIKeyModifierAlphaShift)) != 0);
    if (!shiftedOrCaps && c >= 'a' && c <= 'z') {
        [self handleHardwareCompositionText:chars];
        return YES;
    }
    if (!shiftedOrCaps && c == ';') {
        [self handleHardwareCompositionText:@";"];
        return YES;
    }
    NSString *mapped = QPMappedChineseHardwarePunctuation(c);
    if (mapped) {
        _lastSpaceTime = 0;
        [self verifyContextContinuity];
        [self insertDirectPunctuationOrSymbol:mapped];
        return YES;
    }
    if (_session.predicting && !isShiftKey) {
        [_session dismissPrediction];
        [self refreshCandidateUI];
    }
    return NO;
}

#ifdef QINGPIN_TESTING
- (void)setSimulatedFoldRegionInKeyboard:(CGRect)foldInContent {
    _simulatedFoldRegion = foldInContent;
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
}
#endif

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event {
    NSMutableSet<UIPress *> *unhandled = nil;
    for (UIPress *press in presses) {
        UIKey *key = press.key;
        if (!key) {
            if (!unhandled) unhandled = [NSMutableSet set];
            [unhandled addObject:press];
            continue;
        }
        UIKeyboardHIDUsage code = key.keyCode;
        UIKeyModifierFlags flags = key.modifierFlags;
        if (code == UIKeyboardHIDUsageKeyboardLeftShift || code == UIKeyboardHIDUsageKeyboardRightShift) {
            UIKeyModifierFlags nonShift = flags & ~(UIKeyModifierShift);
            _hardwareShiftTapArmed = (nonShift == 0 && !_proxyForcedEnglish);
            if (!unhandled) unhandled = [NSMutableSet set];
            [unhandled addObject:press];
            continue;
        }
        if (![self handleHardwareKeyInput:key.characters modifierFlags:flags keyCode:code]) {
            if (!unhandled) unhandled = [NSMutableSet set];
            [unhandled addObject:press];
        }
    }
    if (unhandled.count) {
        [super pressesBegan:unhandled withEvent:event];
    }
}

- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event {
    for (UIPress *press in presses) {
        UIKey *key = press.key;
        if (!key) continue;
        if ((key.keyCode == UIKeyboardHIDUsageKeyboardLeftShift ||
             key.keyCode == UIKeyboardHIDUsageKeyboardRightShift) && _hardwareShiftTapArmed) {
            _hardwareShiftTapArmed = NO;
            if (_session.raw.length) {
                [self commitRawPreedit];
                if (_hardwarePinyinOverride) {
                    _hardwarePinyinOverride = NO;
                    [self applyLayoutModePreference];
                }
            }
            [self keyGridDidToggleLanguage:_keyGrid];
            [self showToast:_englishMode ? @"已切换「英文」" : @"已切换「中文」"];
        }
    }
    [super pressesEnded:presses withEvent:event];
}

- (void)pressesCancelled:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event {
    _hardwareShiftTapArmed = NO;
    [super pressesCancelled:presses withEvent:event];
}

NS_ASSUME_NONNULL_END
