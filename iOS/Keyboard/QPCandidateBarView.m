#import "QPCandidateBarView.h"
#import "QPCharUtils.h"

@interface QPCandidateSliceView : UIView
@property(nonatomic, strong, nullable) UIImage *sliceImage;
@end

@implementation QPCandidateSliceView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.opaque = NO;
        self.userInteractionEnabled = NO;
    }
    return self;
}
- (void)setSliceImage:(UIImage *)sliceImage {
    _sliceImage = sliceImage;
    [self setNeedsDisplay];
}
- (void)drawRect:(CGRect)rect {
    (void)rect;
    if (_sliceImage) {
        [QPKeyboardTheme drawSliceImage:_sliceImage
                                 inRect:self.bounds
                              aspectFit:NO
                            highlighted:NO
                              lightTint:NO];
    }
}
@end

@interface QPCandidateScrollView : UIScrollView
@end

@implementation QPCandidateScrollView
- (BOOL)touchesShouldCancelInContentView:(UIView *)view {
    (void)view;
    // Default UIScrollView returns NO for UIControl (UIButton), blocking horizontal drag-to-scroll
    // when the finger lands on a candidate button with delaysContentTouches = NO.
    return YES;
}
@end

static void QPConfigurePlainScrollView(UIScrollView *sv) {
    sv.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    sv.automaticallyAdjustsScrollIndicatorInsets = NO;
    sv.contentInset = UIEdgeInsetsZero;
    for (NSString *key in @[@"topEdgeEffect", @"bottomEdgeEffect", @"leftEdgeEffect", @"rightEdgeEffect"]) {
        SEL sel = NSSelectorFromString(key);
        if ([sv respondsToSelector:sel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id effect = [sv performSelector:sel];
#pragma clang diagnostic pop
            if (effect && [effect respondsToSelector:@selector(setHidden:)]) {
                [effect setValue:@YES forKey:@"hidden"];
            }
        }
    }
}

@interface QPCandidateBarView () <UIScrollViewDelegate>
@end

@implementation QPCandidateBarView {
    QPCandidateSliceView *_backdropView;
    UIView *_cardView;
    UIScrollView *_scrollView;
    UIButton *_expandButton;
    UIButton *_layoutButton;
    UIButton *_themeButton;
    UIView *_rightSeparator;
    UIView *_midSeparator;
    NSArray<Candidate *> *_candidates;
    NSArray<NSString *> *_quickSymbols;
    NSArray<NSString *> *_englishQuickSymbols;
    NSMutableArray<UIButton *> *_quickButtonPool;
    NSMutableArray<UIButton *> *_candidateButtonPool;
    NSMutableArray<UILongPressGestureRecognizer *> *_candidateLongPressPool;
    UILabel *_themeHeaderLabel;
    NSString *_lastRenderSignature;
    CGFloat _lastRenderedWidth;
    CGFloat _lastRenderedCardHeight;
    CGRect _lastFoldInScroll;
    CGFloat _candidateOrigins[64];
    CGFloat _foldAdvance;
    NSUInteger _foldCandidateCount;
    BOOL _predicting;
    NSInteger _activeTouchCount;
    NSInteger _pressedTag;
    Candidate *_pressedCandidate;
}

- (void)setVerticalFold:(CGRect)verticalFold {
    if (CGRectEqualToRect(_verticalFold, verticalFold)) return;
    _verticalFold = verticalFold;
    [self setNeedsLayout];
}

- (BOOL)hasActiveCandidateTouch {
    return _activeTouchCount > 0;
}

- (void)purgeSensitiveTitles {
    _activeTouchCount = 0;
    _pressedTag = NSNotFound;
    _pressedCandidate = nil;
    _candidates = @[];
    _foldCandidateCount = 0;
    _lastRenderSignature = nil;
    [UIView performWithoutAnimation:^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [self hideCandidatePoolFrom:0];
        [CATransaction commit];
    }];
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.opaque = NO;
        _theme = [QPKeyboardTheme themeForDark:NO];
        _quickSymbols = @[@"，", @"。", @"？", @"！", @"、", @"：", @"“”"];
        _englishQuickSymbols = @[@",", @".", @"?", @"!", @"'", @"@", @"/"];
        _quickButtonPool = [NSMutableArray arrayWithCapacity:7];
        _candidateButtonPool = [NSMutableArray arrayWithCapacity:64];
        _candidateLongPressPool = [NSMutableArray arrayWithCapacity:64];

        _backdropView = [[QPCandidateSliceView alloc] initWithFrame:CGRectZero];
        _backdropView.hidden = YES;
        [self addSubview:_backdropView];

        _cardView = [[UIView alloc] initWithFrame:CGRectZero];
        _cardView.layer.cornerRadius = 6.5;
        _cardView.layer.cornerCurve = kCACornerCurveContinuous;
        _cardView.layer.borderWidth = 0.5;
        _cardView.clipsToBounds = YES;
        [self addSubview:_cardView];

        _scrollView = [[QPCandidateScrollView alloc] initWithFrame:CGRectZero];
        _scrollView.delegate = self;
        _scrollView.clipsToBounds = YES;
        _scrollView.showsHorizontalScrollIndicator = NO;
        _scrollView.showsVerticalScrollIndicator = NO;
        _scrollView.delaysContentTouches = NO;
        _scrollView.canCancelContentTouches = YES;
        _scrollView.alwaysBounceHorizontal = YES;
        _scrollView.alwaysBounceVertical = NO;
        _scrollView.directionalLockEnabled = YES;
        [_scrollView.panGestureRecognizer addTarget:self action:@selector(onScrollPan:)];
        QPConfigurePlainScrollView(_scrollView);
        [_cardView addSubview:_scrollView];

        _rightSeparator = [[UIView alloc] initWithFrame:CGRectZero];
        [_cardView addSubview:_rightSeparator];

        _expandButton = [UIButton buttonWithType:UIButtonTypeCustom];
        [_expandButton addTarget:self action:@selector(onExpandTap) forControlEvents:UIControlEventTouchUpInside];
        _expandButton.accessibilityLabel = @"展开候选词";
        _expandButton.accessibilityIdentifier = @"cand_expand";
        [_cardView addSubview:_expandButton];

        _midSeparator = [[UIView alloc] initWithFrame:CGRectZero];
        _midSeparator.hidden = YES;
        [_cardView addSubview:_midSeparator];

        _layoutButton = [UIButton buttonWithType:UIButtonTypeCustom];
        [_layoutButton addTarget:self action:@selector(onLayoutTap) forControlEvents:UIControlEventTouchUpInside];
        _layoutButton.accessibilityLabel = @"切换为九宫格键盘";
        _layoutButton.accessibilityIdentifier = @"cand_layout";
        _layoutButton.hidden = YES;
        [_cardView addSubview:_layoutButton];

        _themeButton = [UIButton buttonWithType:UIButtonTypeCustom];
        [_themeButton addTarget:self action:@selector(onThemeTap) forControlEvents:UIControlEventTouchUpInside];
        _themeButton.accessibilityLabel = @"切换键盘主题";
        _themeButton.accessibilityIdentifier = @"cand_theme";
        _themeButton.hidden = YES;
        [_cardView addSubview:_themeButton];

        [self refreshAppearance];
    }
    return self;
}

- (void)setTheme:(QPKeyboardTheme *)theme {
    if (_theme == theme) return;
    _theme = theme;
    _lastRenderSignature = nil;
    [self refreshAppearance];
    [self setNeedsLayout];
    [self rebuildButtons];
}

- (void)setExpanded:(BOOL)expanded {
    if (_expanded == expanded) return;
    _expanded = expanded;
    [self updateChevronIcon];
}

- (void)setEnglishMode:(BOOL)englishMode {
    if (_englishMode == englishMode) return;
    _englishMode = englishMode;
    _lastRenderSignature = nil;
    [self setNeedsLayout];
    if (!_candidates.count) [self rebuildButtons];
}

- (void)setT9Layout:(BOOL)t9Layout {
    if (_t9Layout == t9Layout) return;
    _t9Layout = t9Layout;
    [self updateChevronIcon];
}

- (void)setShowsThemeButton:(BOOL)showsThemeButton {
    if (_showsThemeButton == showsThemeButton) return;
    _showsThemeButton = showsThemeButton;
    [self setNeedsLayout];
}

- (void)setThemePickerOpen:(BOOL)themePickerOpen {
    if (_themePickerOpen == themePickerOpen) return;
    _themePickerOpen = themePickerOpen;
    _lastRenderSignature = nil;
    [self updateChevronIcon];
    [self setNeedsLayout];
    [self layoutIfNeeded];
    [self rebuildButtons];
}

- (void)updateChevronIcon {
    [UIView performWithoutAnimation:^{
        NSString *sym = _expanded ? @"chevron.up" : @"chevron.down";
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:13.5
                                                                                          weight:UIFontWeightMedium];
        UIImage *img = [[UIImage systemImageNamed:sym withConfiguration:cfg]
                        imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        [_expandButton setImage:img forState:UIControlStateNormal];
        _expandButton.tintColor = _theme.candidatePrimaryTextColor;

        NSString *layoutSym = _t9Layout ? @"keyboard" : @"square.grid.3x3";
        UIImageSymbolConfiguration *lcfg = [UIImageSymbolConfiguration configurationWithPointSize:14.0
                                                                                           weight:UIFontWeightRegular];
        UIImage *limg = [[UIImage systemImageNamed:layoutSym withConfiguration:lcfg]
                         imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        [_layoutButton setImage:limg forState:UIControlStateNormal];
        _layoutButton.tintColor = _theme.candidateSecondaryTextColor;
        _layoutButton.accessibilityLabel = _t9Layout ? @"切换为 26 键键盘" : @"切换为九宫格键盘";

        if (_themePickerOpen) {
            [_themeButton setImage:nil forState:UIControlStateNormal];
            [_themeButton setTitle:@"完成" forState:UIControlStateNormal];
            [_themeButton setTitleColor:_theme.candidatePrimaryTextColor forState:UIControlStateNormal];
            _themeButton.titleLabel.font = [_theme fontOfSize:14.5 weight:UIFontWeightSemibold];
        } else {
            [_themeButton setTitle:nil forState:UIControlStateNormal];
            UIImageSymbolConfiguration *tcfg = [UIImageSymbolConfiguration configurationWithPointSize:14.0
                                                                                               weight:UIFontWeightRegular];
            UIImage *timg = [[UIImage systemImageNamed:@"paintpalette" withConfiguration:tcfg]
                             imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
            [_themeButton setImage:timg forState:UIControlStateNormal];
            _themeButton.tintColor = _theme.candidateSecondaryTextColor;
        }
    }];
}

- (void)refreshAppearance {
    if (_theme.candidateImage) {
        _backdropView.sliceImage = _theme.candidateImage;
        _backdropView.hidden = NO;
        _cardView.backgroundColor = UIColor.clearColor;
        _cardView.layer.borderColor = UIColor.clearColor.CGColor;
        _cardView.layer.borderWidth = 0.0;
    } else {
        _backdropView.sliceImage = nil;
        _backdropView.hidden = YES;
        _cardView.backgroundColor = _theme.candidateCardColor;
        _cardView.layer.borderColor = _theme.candidateCardBorderColor.CGColor;
        _cardView.layer.borderWidth = 0.5;
        _cardView.layer.cornerRadius = 6.5;
    }
    _rightSeparator.backgroundColor = _theme.dividerColor;
    _midSeparator.backgroundColor = _theme.dividerColor;
    [self updateChevronIcon];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window && _scrollView) {
        QPConfigurePlainScrollView(_scrollView);
    }
}

- (CGRect)activeVerticalFoldInScrollView {
    if (CGRectIsEmpty(_verticalFold)) return CGRectZero;
    // Keep the gap fixed in the viewport as the scroll view's bounds origin changes.
    CGRect gap = [self convertRect:_verticalFold toView:_scrollView];
    return CGRectOffset(gap, -_scrollView.contentOffset.x, -_scrollView.contentOffset.y);
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (!hit || !CGRectContainsPoint(self.bounds, point)) return hit;
    CGPoint p = [self convertPoint:point toView:_cardView];
    if (fabs(p.y - CGRectGetMidY(_cardView.bounds)) <= 22.0) {
        p.y = CGRectGetMidY(_cardView.bounds);
        if (!_expandButton.hidden && CGRectContainsPoint(_expandButton.frame, p)) return _expandButton;
        if (!_layoutButton.hidden && CGRectContainsPoint(_layoutButton.frame, p)) return _layoutButton;
        if (!_themeButton.hidden && CGRectContainsPoint(_themeButton.frame, p)) return _themeButton;
    }
    return hit;
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (!_foldCandidateCount) return;
    // A fixed advance keeps both sides moving at the same speed. Only the crossing button jumps.
    CGFloat edge = CGRectGetMinX(_lastFoldInScroll) - 4.0 + scrollView.contentOffset.x;
    for (NSUInteger i = 0; i < _foldCandidateCount; ++i) {
        UIButton *btn = _candidateButtonPool[i];
        CGRect frame = btn.frame;
        CGFloat x = _candidateOrigins[i];
        if (x + frame.size.width > edge) x += _foldAdvance;
        if (frame.origin.x == x) continue;
        frame.origin.x = x;
        btn.frame = frame;
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    CGFloat sidePad = (W >= 600.0) ? round(MIN(16.0, W * 0.014) * 2.0) * 0.5
                                   : round(W * 0.014 * 2.0) * 0.5;
    if (sidePad < 5.0) sidePad = 5.0;
    CGFloat topPad = 6.0;
    CGFloat cardH = MAX(28.0, H - 16.0);
    _cardView.frame = CGRectMake(sidePad, topPad, MAX(0, W - 2.0 * sidePad), cardH);
    if (_theme.candidateImage) {
        _backdropView.frame = CGRectInset(_cardView.frame, -1.0, -1.5);
        _cardView.layer.cornerRadius = cardH * 0.45;
        [_backdropView setNeedsDisplay];
    }

    CGFloat cW = CGRectGetWidth(_cardView.bounds);
    BOOL showExpand = _candidates.count > 1 && !_predicting;
    BOOL showTools = !_candidates.count && _showsThemeButton;
    CGFloat expandW = 44.0;
    CGFloat iconW = 44.0;
    CGFloat themeW = _themePickerOpen ? 50.0 : iconW;
    CGFloat toolsW = iconW + themeW;
    CGFloat btnW = showExpand ? expandW : (showTools ? toolsW : 0.0);
    _expandButton.hidden = !showExpand;
    _layoutButton.hidden = !showTools;
    _themeButton.hidden = !showTools;
    _midSeparator.hidden = !showTools;
    _rightSeparator.hidden = !(showExpand || showTools);
    CGFloat targetH = MAX(44.0, cardH);
    CGFloat targetY = (cardH - targetH) * 0.5;
    _expandButton.frame = CGRectMake(cW - expandW, targetY, expandW, targetH);
    _themeButton.frame = CGRectMake(cW - themeW, targetY, themeW, targetH);
    _midSeparator.frame = CGRectMake(cW - themeW - 0.5, 9.0, 0.5, MAX(0, cardH - 18.0));
    _layoutButton.frame = CGRectMake(cW - toolsW, targetY, iconW, targetH);
    _rightSeparator.frame = CGRectMake(cW - btnW - 0.5, 8.0, 0.5, MAX(0, cardH - 16.0));
    _scrollView.frame = CGRectMake(0, 0, MAX(0, cW - btnW), cardH);

    CGRect foldNow = [self activeVerticalFoldInScrollView];
    if (W > 1.0 && (fabs(W - _lastRenderedWidth) > 0.5 ||
                    fabs(cardH - _lastRenderedCardHeight) > 0.5 ||
                    !CGRectEqualToRect(foldNow, _lastFoldInScroll))) {
        _lastRenderedWidth = W;
        _lastRenderedCardHeight = cardH;
        _lastFoldInScroll = foldNow;
        [self rebuildButtons];
    }
}

- (void)updateWithCandidates:(NSArray<Candidate *> *)candidates
                  predicting:(BOOL)predicting
                     preedit:(NSString *)preedit {
    (void)preedit;
    NSArray<Candidate *> *next = candidates ?: @[];
    NSMutableString *sig = [NSMutableString stringWithFormat:@"%@|%d|%d|%d|%d|",
                            _theme.identifier ?: @"default",
                            _theme.dark ? 1 : 0, _englishMode ? 1 : 0, predicting ? 1 : 0,
                            _themePickerOpen ? 1 : 0];
    NSUInteger sigLimit = MIN(next.count, 64u);
    for (NSUInteger i = 0; i < sigLimit; ++i) {
        NSString *shown = next[i].annotatedText.length ? next[i].annotatedText : (next[i].text ?: @"");
        [sig appendFormat:@"%@:%lu\x1F", shown, (unsigned long)next[i].consumed];
    }
    CGFloat curW = CGRectGetWidth(self.bounds);
    CGFloat curCardH = MAX(28.0, CGRectGetHeight(self.bounds) - 16.0);
    _candidates = [next copy];
    _predicting = predicting;
    if (_lastRenderSignature && [sig isEqualToString:_lastRenderSignature] &&
        curW > 1.0 && fabs(curW - _lastRenderedWidth) < 0.5 &&
        fabs(curCardH - _lastRenderedCardHeight) < 0.5 && _scrollView.subviews.count > 0) {
        return;
    }
    _lastRenderSignature = [sig copy];
    [UIView performWithoutAnimation:^{
        [self setNeedsLayout];
        [self layoutIfNeeded];
        _lastRenderedWidth = CGRectGetWidth(self.bounds);
        _lastRenderedCardHeight = CGRectGetHeight(_cardView.bounds);
        [self rebuildButtons];
        [_scrollView setContentOffset:CGPointZero animated:NO];
    }];
}

- (void)hideCandidatePoolFrom:(NSUInteger)startIndex {
    for (NSUInteger i = startIndex; i < _candidateButtonPool.count; ++i) {
        UIButton *b = _candidateButtonPool[i];
        if (!b.hidden) b.hidden = YES;
        [b setAttributedTitle:nil forState:UIControlStateNormal];
        [b setAttributedTitle:nil forState:UIControlStateHighlighted];
        [b setTitle:@"" forState:UIControlStateNormal];
        b.accessibilityIdentifier = nil;
    }
}

- (void)hideQuickPoolFrom:(NSUInteger)startIndex {
    for (NSUInteger i = startIndex; i < _quickButtonPool.count; ++i) {
        UIButton *b = _quickButtonPool[i];
        if (!b.hidden) b.hidden = YES;
    }
}

- (void)rebuildButtons {
    // Disable implicit UIKit/CoreAnimation title fade transitions so existing items update
    // strictly in-place in the same frame without ever flashing blank between keystrokes.
    [UIView performWithoutAnimation:^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        CGFloat cardH = CGRectGetHeight(_cardView.bounds);
        if (cardH < 20.0) cardH = 35.0;

        _foldCandidateCount = 0;
        CGRect foldInScroll = [self activeVerticalFoldInScrollView];
        BOOL hasFold = !CGRectIsEmpty(foldInScroll) && CGRectGetMinX(foldInScroll) > 60.0;
        CGFloat foldMinX = hasFold ? (CGRectGetMinX(foldInScroll) - 4.0) : 0.0;
        CGFloat foldMaxX = hasFold ? (CGRectGetMaxX(foldInScroll) + 4.0) : 0.0;

        if (!_candidates.count) {
            [self hideCandidatePoolFrom:0];
            NSString *layoutSym = _t9Layout ? @"keyboard" : @"square.grid.3x3";
        UIImageSymbolConfiguration *lcfg = [UIImageSymbolConfiguration configurationWithPointSize:14.0
                                                                                           weight:UIFontWeightRegular];
        UIImage *limg = [[UIImage systemImageNamed:layoutSym withConfiguration:lcfg]
                         imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        [_layoutButton setImage:limg forState:UIControlStateNormal];
        _layoutButton.tintColor = _theme.candidateSecondaryTextColor;
        _layoutButton.accessibilityLabel = _t9Layout ? @"切换为 26 键键盘" : @"切换为九宫格键盘";

        if (_themePickerOpen) {
                [self hideQuickPoolFrom:0];
                if (!_themeHeaderLabel) {
                    _themeHeaderLabel = [[UILabel alloc] initWithFrame:CGRectZero];
                    [_scrollView addSubview:_themeHeaderLabel];
                }
                _themeHeaderLabel.frame = CGRectMake(14.0, 0, MAX(120.0, CGRectGetWidth(_scrollView.bounds) - 20.0), cardH);
                _themeHeaderLabel.text = @"选择键盘样式";
                _themeHeaderLabel.font = [_theme fontOfSize:14.5 weight:UIFontWeightMedium];
                _themeHeaderLabel.textColor = _theme.candidatePrimaryTextColor;
                _themeHeaderLabel.hidden = NO;
                _scrollView.contentSize = CGSizeMake(CGRectGetWidth(_scrollView.bounds), cardH);
                [CATransaction commit];
                return;
            }
            if (_themeHeaderLabel) _themeHeaderLabel.hidden = YES;
            NSArray<NSString *> *symbols = _englishMode ? _englishQuickSymbols : _quickSymbols;
            CGFloat x = _theme.isTextured ? 9.0 : 6.0;
            UIFont *font = [_theme fontOfSize:16.5 weight:UIFontWeightRegular];
            while (_quickButtonPool.count < symbols.count) {
                NSUInteger idx = _quickButtonPool.count;
                // UIButtonTypeCustom avoids UIButtonTypeSystem's 0.25s alpha-fade on title updates.
                UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
                btn.tag = (NSInteger)idx;
                btn.accessibilityIdentifier = [NSString stringWithFormat:@"quick_%lu", (unsigned long)idx];
                [btn addTarget:self action:@selector(onQuickSymbolTap:) forControlEvents:UIControlEventTouchUpInside];
                [_scrollView addSubview:btn];
                [_quickButtonPool addObject:btn];
            }
            for (NSUInteger i = 0; i < symbols.count; ++i) {
                UIButton *btn = _quickButtonPool[i];
                [btn setTitle:symbols[i] forState:UIControlStateNormal];
                [btn setTitleColor:_theme.candidateSecondaryTextColor forState:UIControlStateNormal];
                [btn setTitleColor:_theme.candidatePrimaryTextColor forState:UIControlStateHighlighted];
                btn.titleLabel.font = font;
                CGFloat w = 48.0;
                BOOL leftWeighted = (i < 6);
                CGFloat drawX = x + (leftWeighted ? 4.0 : 0.0);
                if (hasFold && drawX < foldMaxX && (drawX + w) > foldMinX) {
                    x = foldMaxX;
                    drawX = x;
                }
                btn.frame = CGRectMake(drawX, 0, w, cardH);
                btn.hidden = NO;
                [btn layoutIfNeeded];
                x = drawX + w - (leftWeighted ? 4.0 : 0.0);
            }
            [self hideQuickPoolFrom:symbols.count];
            _scrollView.contentSize = CGSizeMake(x + 8.0, cardH);
            [CATransaction commit];
            return;
        }

        if (_themeHeaderLabel) _themeHeaderLabel.hidden = YES;
        NSUInteger limit = MIN(_candidates.count, 64u);
        CGFloat maxButtonW = 0.0;
        while (_candidateButtonPool.count < limit) {
            UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
            [btn addTarget:self action:@selector(onCandidateTouchDown:) forControlEvents:UIControlEventTouchDown];
            [btn addTarget:self action:@selector(onCandidateTouchCancel:)
          forControlEvents:(UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
            [btn addTarget:self action:@selector(onCandidateTap:) forControlEvents:UIControlEventTouchUpInside];
            UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
                initWithTarget:self action:@selector(onCandidateLongPress:)];
            lp.minimumPressDuration = 0.42;
            lp.allowableMovement = 8.0;
            [btn addGestureRecognizer:lp];
            [_scrollView addSubview:btn];
            [_candidateButtonPool addObject:btn];
            [_candidateLongPressPool addObject:lp];
        }

        UIFont *primaryFont = [_theme fontOfSize:18.0 weight:UIFontWeightMedium];
        UIFont *secondaryFont = [_theme fontOfSize:17.5 weight:UIFontWeightRegular];
        UIFont *noteFont = [_theme fontOfSize:13.5 weight:UIFontWeightRegular];
        NSDictionary *primaryAttrs = @{NSFontAttributeName: primaryFont};
        NSDictionary *secondaryAttrs = @{NSFontAttributeName: secondaryFont};
        UIColor *candidateColor = _theme.candidatePrimaryTextColor;
        UIColor *highlightColor = _theme.candidateSecondaryTextColor;
        CGFloat x = _theme.isTextured ? 8.0 : 4.0;
        for (NSUInteger i = 0; i < limit; ++i) {
            NSString *text = _candidates[i].annotatedText.length ? _candidates[i].annotatedText : (_candidates[i].text ?: @"");
            BOOL primary = (i == 0 && !_predicting);
            UIFont *font = primary ? primaryFont : secondaryFont;
            NSAttributedString *styledNormal = QPStyledCandidateLabel(
                text,
                @{NSFontAttributeName: font, NSForegroundColorAttributeName: candidateColor},
                @{NSFontAttributeName: noteFont, NSForegroundColorAttributeName: highlightColor,
                  NSBaselineOffsetAttributeName: @(0.5)});
            CGSize textSize = styledNormal ? styledNormal.size
                                           : [text sizeWithAttributes:(primary ? primaryAttrs : secondaryAttrs)];
            CGFloat itemW = MAX(40.0, ceil(textSize.width) + 22.0);
            if (hasFold) {
                itemW = MIN(itemW, foldMinX - 8.0);
                _candidateOrigins[i] = x;
                maxButtonW = MAX(maxButtonW, itemW);
            }

            UIButton *btn = _candidateButtonPool[i];
            btn.frame = CGRectMake(x, 0, itemW, cardH);
            if (styledNormal) {
                NSAttributedString *styledHi = QPStyledCandidateLabel(
                    text,
                    @{NSFontAttributeName: font, NSForegroundColorAttributeName: highlightColor},
                    @{NSFontAttributeName: noteFont, NSForegroundColorAttributeName: highlightColor,
                      NSBaselineOffsetAttributeName: @(0.5)});
                [btn setTitle:nil forState:UIControlStateNormal];
                [btn setAttributedTitle:styledNormal forState:UIControlStateNormal];
                [btn setAttributedTitle:styledHi forState:UIControlStateHighlighted];
            } else {
                [btn setAttributedTitle:nil forState:UIControlStateNormal];
                [btn setAttributedTitle:nil forState:UIControlStateHighlighted];
                [btn setTitle:text forState:UIControlStateNormal];
                [btn setTitleColor:candidateColor forState:UIControlStateNormal];
                [btn setTitleColor:highlightColor forState:UIControlStateHighlighted];
            }
            btn.titleLabel.font = font;
            btn.tag = (NSInteger)i;
            btn.accessibilityIdentifier = [NSString stringWithFormat:@"cand_%lu", (unsigned long)i];
            _candidateLongPressPool[i].enabled = !_predicting;
            btn.hidden = NO;
            [btn layoutIfNeeded];
            x += itemW + (primary ? 2.0 : 0.0);
        }
        // Only hide surplus buttons AFTER new candidates are already placed and visible.
        [self hideCandidatePoolFrom:limit];
        [self hideQuickPoolFrom:0];
        if (hasFold) {
            _foldAdvance = foldMaxX - foldMinX + maxButtonW;
            _foldCandidateCount = limit;
            if (x > foldMinX) x += _foldAdvance;
            [self scrollViewDidScroll:_scrollView];
        }
        _scrollView.contentSize = CGSizeMake(x + 10.0, cardH);
        [CATransaction commit];
    }];
}

- (void)onScrollPan:(UIPanGestureRecognizer *)pan {
    if (pan.state == UIGestureRecognizerStateBegan) {
        _activeTouchCount = 0;
        _pressedTag = NSNotFound;
        _pressedCandidate = nil;
    }
}

- (void)onCandidateTouchDown:(UIButton *)sender {
    _activeTouchCount++;
    NSUInteger idx = (NSUInteger)sender.tag;
    _pressedTag = sender.tag;
    _pressedCandidate = (idx < _candidates.count) ? _candidates[idx] : nil;
}

- (void)onCandidateTouchCancel:(UIButton *)sender {
    if (_activeTouchCount > 0) _activeTouchCount--;
    if (_pressedTag == sender.tag) {
        _pressedTag = NSNotFound;
        _pressedCandidate = nil;
    }
}

- (void)onCandidateTap:(UIButton *)sender {
    if (_activeTouchCount > 0) _activeTouchCount--;
    NSUInteger idx = (NSUInteger)sender.tag;
    Candidate *locked = (_pressedTag == sender.tag && _pressedCandidate)
                      ? _pressedCandidate
                      : ((idx < _candidates.count) ? _candidates[idx] : nil);
    _pressedTag = NSNotFound;
    _pressedCandidate = nil;
    [self.delegate candidateBar:self didSelectCandidate:locked atIndex:idx];
}

- (void)onCandidateLongPress:(UILongPressGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateEnded ||
        gr.state == UIGestureRecognizerStateCancelled ||
        gr.state == UIGestureRecognizerStateFailed) {
        _activeTouchCount = 0;
        _pressedTag = NSNotFound;
        _pressedCandidate = nil;
        return;
    }
    if (gr.state != UIGestureRecognizerStateBegan) return;
    UIView *v = gr.view;
    if (!v) return;
    NSUInteger idx = (NSUInteger)v.tag;
    Candidate *locked = (_pressedTag == v.tag && _pressedCandidate)
                      ? _pressedCandidate
                      : ((idx < _candidates.count) ? _candidates[idx] : nil);
    [self.delegate candidateBar:self didLongPressCandidate:locked atIndex:idx sourceView:v];
}

- (void)onQuickSymbolTap:(UIButton *)sender {
    NSUInteger idx = (NSUInteger)sender.tag;
    NSArray<NSString *> *symbols = _englishMode ? _englishQuickSymbols : _quickSymbols;
    if (idx >= symbols.count) return;
    [self.delegate candidateBar:self didTapQuickPunctuation:symbols[idx]];
}

- (void)onExpandTap {
    [self.delegate candidateBarDidToggleExpand:self];
}

- (void)onThemeTap {
    if ([self.delegate respondsToSelector:@selector(candidateBarDidToggleThemePicker:)]) {
        [self.delegate candidateBarDidToggleThemePicker:self];
    }
}

- (void)onLayoutTap {
    if ([self.delegate respondsToSelector:@selector(candidateBarDidToggleLayoutMode:)]) {
        [self.delegate candidateBarDidToggleLayoutMode:self];
    }
}

@end
