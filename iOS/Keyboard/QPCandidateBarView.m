#import "QPCandidateBarView.h"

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

@implementation QPCandidateBarView {
    QPCandidateSliceView *_backdropView;
    UIView *_cardView;
    UIScrollView *_scrollView;
    UIButton *_expandButton;
    UIButton *_themeButton;
    UIView *_rightSeparator;
    NSArray<Candidate *> *_candidates;
    NSArray<NSString *> *_quickSymbols;
    NSMutableArray<UIButton *> *_quickButtonPool;
    NSMutableArray<UIButton *> *_candidateButtonPool;
    NSMutableArray<UILongPressGestureRecognizer *> *_candidateLongPressPool;
    UILabel *_themeHeaderLabel;
    NSString *_lastRenderSignature;
    CGFloat _lastRenderedWidth;
    BOOL _predicting;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.opaque = NO;
        _theme = [QPKeyboardTheme themeForDark:NO];
        _quickSymbols = @[@"，", @"。", @"？", @"！", @"、", @"：", @"“”"];
        _quickButtonPool = [NSMutableArray arrayWithCapacity:7];
        _candidateButtonPool = [NSMutableArray arrayWithCapacity:40];
        _candidateLongPressPool = [NSMutableArray arrayWithCapacity:40];

        _backdropView = [[QPCandidateSliceView alloc] initWithFrame:CGRectZero];
        _backdropView.hidden = YES;
        [self addSubview:_backdropView];

        _cardView = [[UIView alloc] initWithFrame:CGRectZero];
        _cardView.layer.cornerRadius = 6.5;
        _cardView.layer.cornerCurve = kCACornerCurveContinuous;
        _cardView.layer.borderWidth = 0.5;
        _cardView.clipsToBounds = YES;
        [self addSubview:_cardView];

        _scrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
        _scrollView.clipsToBounds = YES;
        _scrollView.showsHorizontalScrollIndicator = NO;
        _scrollView.showsVerticalScrollIndicator = NO;
        _scrollView.delaysContentTouches = NO;
        _scrollView.canCancelContentTouches = YES;
        _scrollView.alwaysBounceHorizontal = YES;
        _scrollView.alwaysBounceVertical = NO;
        _scrollView.directionalLockEnabled = YES;
        QPConfigurePlainScrollView(_scrollView);
        [_cardView addSubview:_scrollView];

        _rightSeparator = [[UIView alloc] initWithFrame:CGRectZero];
        [_cardView addSubview:_rightSeparator];

        _expandButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [_expandButton addTarget:self action:@selector(onExpandTap) forControlEvents:UIControlEventTouchUpInside];
        _expandButton.accessibilityLabel = @"展开候选词";
        _expandButton.accessibilityIdentifier = @"cand_expand";
        [_cardView addSubview:_expandButton];

        _themeButton = [UIButton buttonWithType:UIButtonTypeSystem];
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
    NSString *sym = _expanded ? @"chevron.up" : @"chevron.down";
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:13.5
                                                                                      weight:UIFontWeightMedium];
    UIImage *img = [UIImage systemImageNamed:sym withConfiguration:cfg];
    [_expandButton setImage:img forState:UIControlStateNormal];
    _expandButton.tintColor = _theme.candidatePrimaryTextColor;

    if (_themePickerOpen) {
        [_themeButton setImage:nil forState:UIControlStateNormal];
        [_themeButton setTitle:@"完成" forState:UIControlStateNormal];
        [_themeButton setTitleColor:_theme.candidatePrimaryTextColor forState:UIControlStateNormal];
        _themeButton.titleLabel.font = [_theme fontOfSize:14.5 weight:UIFontWeightSemibold];
    } else {
        [_themeButton setTitle:nil forState:UIControlStateNormal];
        UIImageSymbolConfiguration *tcfg = [UIImageSymbolConfiguration configurationWithPointSize:14.0
                                                                                           weight:UIFontWeightRegular];
        UIImage *timg = [UIImage systemImageNamed:@"paintpalette" withConfiguration:tcfg];
        [_themeButton setImage:timg forState:UIControlStateNormal];
        _themeButton.tintColor = _theme.candidateSecondaryTextColor;
    }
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
    [self updateChevronIcon];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window && _scrollView) {
        QPConfigurePlainScrollView(_scrollView);
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    CGFloat sidePad = round(W * 0.014 * 2.0) * 0.5;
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
    BOOL showTheme = !_candidates.count && _showsThemeButton;
    CGFloat expandW = _theme.isTextured ? 43.0 : 40.0;
    CGFloat themeW = _themePickerOpen ? 56.0 : expandW;
    CGFloat btnW = showExpand ? expandW : (showTheme ? themeW : 0.0);
    _expandButton.hidden = !showExpand;
    _themeButton.hidden = !showTheme;
    _rightSeparator.hidden = !(showExpand || (showTheme && (!_englishMode || _themePickerOpen)));
    _expandButton.frame = CGRectMake(cW - expandW, 0, expandW, cardH);
    _themeButton.frame = CGRectMake(cW - themeW, 0, themeW, cardH);
    _rightSeparator.frame = CGRectMake(cW - btnW - 0.5, 8.0, 0.5, MAX(0, cardH - 16.0));
    _scrollView.frame = CGRectMake(0, 0, MAX(0, cW - btnW), cardH);
}

- (void)updateWithCandidates:(NSArray<Candidate *> *)candidates
                  predicting:(BOOL)predicting
                     preedit:(NSString *)preedit {
    (void)preedit;
    NSArray<Candidate *> *next = candidates ?: @[];
    NSMutableString *sig = [NSMutableString stringWithFormat:@"%@|%d|%d|%d|",
                            _theme.identifier ?: @"default",
                            _theme.dark ? 1 : 0, _englishMode ? 1 : 0, predicting ? 1 : 0];
    NSUInteger sigLimit = MIN(next.count, 40u);
    for (NSUInteger i = 0; i < sigLimit; ++i) {
        [sig appendString:next[i].text ?: @""];
        [sig appendString:@"\x1F"];
    }
    CGFloat curW = CGRectGetWidth(self.bounds);
    if (_lastRenderSignature && [sig isEqualToString:_lastRenderSignature] &&
        fabs(curW - _lastRenderedWidth) < 0.5 && _scrollView.subviews.count > 0) {
        return;
    }
    _lastRenderSignature = [sig copy];
    _lastRenderedWidth = curW;
    _candidates = [next copy];
    _predicting = predicting;
    [self setNeedsLayout];
    [self layoutIfNeeded];
    [self rebuildButtons];
    [_scrollView setContentOffset:CGPointZero animated:NO];
}

- (void)hideAllPooledItems {
    if (_themeHeaderLabel) _themeHeaderLabel.hidden = YES;
    for (UIButton *b in _quickButtonPool) {
        b.hidden = YES;
    }
    for (UIButton *b in _candidateButtonPool) {
        b.hidden = YES;
        b.accessibilityIdentifier = nil;
    }
}

- (void)rebuildButtons {
    [self hideAllPooledItems];
    CGFloat cardH = CGRectGetHeight(_cardView.bounds);
    if (cardH < 20.0) cardH = 35.0;

    if (!_candidates.count) {
        if (_themePickerOpen) {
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
            return;
        }
        if (_englishMode) {
            _scrollView.contentSize = CGSizeZero;
            return;
        }
        CGFloat x = _theme.isTextured ? 9.0 : 6.0;
        UIFont *font = [_theme fontOfSize:16.5 weight:UIFontWeightRegular];
        while (_quickButtonPool.count < _quickSymbols.count) {
            NSUInteger idx = _quickButtonPool.count;
            UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
            [btn setTitle:_quickSymbols[idx] forState:UIControlStateNormal];
            btn.tag = (NSInteger)idx;
            btn.accessibilityIdentifier = [NSString stringWithFormat:@"quick_%lu", (unsigned long)idx];
            [btn addTarget:self action:@selector(onQuickSymbolTap:) forControlEvents:UIControlEventTouchUpInside];
            [_scrollView addSubview:btn];
            [_quickButtonPool addObject:btn];
        }
        for (NSUInteger i = 0; i < _quickSymbols.count; ++i) {
            UIButton *btn = _quickButtonPool[i];
            [btn setTitleColor:_theme.candidateSecondaryTextColor forState:UIControlStateNormal];
            btn.titleLabel.font = font;
            CGFloat w = 48.0;
            BOOL leftWeighted = (i < 6);
            btn.frame = CGRectMake(x + (leftWeighted ? 4.0 : 0.0), 0, w, cardH);
            btn.hidden = NO;
            x += w;
        }
        _scrollView.contentSize = CGSizeMake(x + 8.0, cardH);
        return;
    }

    NSUInteger limit = MIN(_candidates.count, 40u);
    while (_candidateButtonPool.count < limit) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        [btn addTarget:self action:@selector(onCandidateTap:) forControlEvents:UIControlEventTouchUpInside];
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(onCandidateLongPress:)];
        lp.minimumPressDuration = 0.42;
        [btn addGestureRecognizer:lp];
        [_scrollView addSubview:btn];
        [_candidateButtonPool addObject:btn];
        [_candidateLongPressPool addObject:lp];
    }

    UIFont *primaryFont = [_theme fontOfSize:18.0 weight:UIFontWeightMedium];
    UIFont *secondaryFont = [_theme fontOfSize:17.5 weight:UIFontWeightRegular];
    NSDictionary *primaryAttrs = @{NSFontAttributeName: primaryFont};
    NSDictionary *secondaryAttrs = @{NSFontAttributeName: secondaryFont};
    CGFloat x = _theme.isTextured ? 8.0 : 4.0;
    for (NSUInteger i = 0; i < limit; ++i) {
        NSString *text = _candidates[i].text ?: @"";
        BOOL primary = (i == 0 && !_predicting);
        UIFont *font = primary ? primaryFont : secondaryFont;
        UIColor *color = primary ? _theme.candidatePrimaryTextColor : _theme.candidateSecondaryTextColor;
        CGSize textSize = [text sizeWithAttributes:(primary ? primaryAttrs : secondaryAttrs)];
        CGFloat itemW = MAX(40.0, ceil(textSize.width) + 22.0);

        UIButton *btn = _candidateButtonPool[i];
        btn.frame = CGRectMake(x, 0, itemW, cardH);
        [btn setTitle:text forState:UIControlStateNormal];
        [btn setTitleColor:color forState:UIControlStateNormal];
        btn.titleLabel.font = font;
        btn.tag = (NSInteger)i;
        btn.accessibilityIdentifier = [NSString stringWithFormat:@"cand_%lu", (unsigned long)i];
        _candidateLongPressPool[i].enabled = !_predicting;
        btn.hidden = NO;
        x += itemW + (primary ? 2.0 : 0.0);
    }
    _scrollView.contentSize = CGSizeMake(x + 10.0, cardH);
}

- (void)onCandidateTap:(UIButton *)sender {
    [self.delegate candidateBar:self didSelectCandidateAtIndex:(NSUInteger)sender.tag];
}

- (void)onCandidateLongPress:(UILongPressGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateBegan) return;
    UIView *v = gr.view;
    if (!v) return;
    [self.delegate candidateBar:self didLongPressCandidateAtIndex:(NSUInteger)v.tag sourceView:v];
}

- (void)onQuickSymbolTap:(UIButton *)sender {
    NSUInteger idx = (NSUInteger)sender.tag;
    if (idx >= _quickSymbols.count) return;
    [self.delegate candidateBar:self didTapQuickPunctuation:_quickSymbols[idx]];
}

- (void)onExpandTap {
    [self.delegate candidateBarDidToggleExpand:self];
}

- (void)onThemeTap {
    if ([self.delegate respondsToSelector:@selector(candidateBarDidToggleThemePicker:)]) {
        [self.delegate candidateBarDidToggleThemePicker:self];
    }
}

@end
