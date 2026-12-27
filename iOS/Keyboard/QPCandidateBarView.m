#import "QPCandidateBarView.h"

@implementation QPCandidateBarView {
    UIView *_cardView;
    UIScrollView *_scrollView;
    UIButton *_expandButton;
    UIView *_rightSeparator;
    NSArray<Candidate *> *_candidates;
    NSArray<NSString *> *_quickSymbols;
    BOOL _predicting;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.opaque = NO;
        _theme = [QPKeyboardTheme themeForDark:NO];
        _quickSymbols = @[@"，", @"。", @"？", @"！", @"、", @"：", @"“”"];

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
        [_cardView addSubview:_scrollView];

        _rightSeparator = [[UIView alloc] initWithFrame:CGRectZero];
        [_cardView addSubview:_rightSeparator];

        _expandButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [_expandButton addTarget:self action:@selector(onExpandTap) forControlEvents:UIControlEventTouchUpInside];
        _expandButton.accessibilityLabel = @"展开候选词";
        _expandButton.accessibilityIdentifier = @"cand_expand";
        [_cardView addSubview:_expandButton];

        [self refreshAppearance];
    }
    return self;
}

- (void)setTheme:(QPKeyboardTheme *)theme {
    _theme = theme;
    [self refreshAppearance];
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
    if (!_candidates.count) [self rebuildButtons];
}

- (void)updateChevronIcon {
    NSString *sym = _expanded ? @"chevron.up" : @"chevron.down";
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:13.5
                                                                                      weight:UIFontWeightMedium];
    UIImage *img = [UIImage systemImageNamed:sym withConfiguration:cfg];
    [_expandButton setImage:img forState:UIControlStateNormal];
    _expandButton.tintColor = _theme.keyTextColor;
}

- (void)refreshAppearance {
    _cardView.backgroundColor = _theme.candidateCardColor;
    _cardView.layer.borderColor = _theme.candidateCardBorderColor.CGColor;
    _rightSeparator.backgroundColor = _theme.dividerColor;
    [self updateChevronIcon];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    // Match exact floating card proportions from reference image:
    // sidePad = 0.0097 * W (~3.8pt), topPad = 3.5pt, bottomGap to Row 1 = 10.5pt -> cardH = H - 14.0pt (~35pt).
    CGFloat sidePad = round(W * 0.014 * 2.0) * 0.5;
    if (sidePad < 5.0) sidePad = 5.0;
    CGFloat topPad = 6.0;
    CGFloat cardH = MAX(28.0, H - 16.0);
    _cardView.frame = CGRectMake(sidePad, topPad, MAX(0, W - 2.0 * sidePad), cardH);

    CGFloat cW = CGRectGetWidth(_cardView.bounds);
    BOOL showExpand = _candidates.count > 1 && !_predicting;
    CGFloat btnW = showExpand ? 40.0 : 0.0;
    _expandButton.hidden = !showExpand;
    _rightSeparator.hidden = !showExpand;
    _expandButton.frame = CGRectMake(cW - btnW, 0, btnW, cardH);
    _rightSeparator.frame = CGRectMake(cW - btnW - 0.5, 8.0, 0.5, MAX(0, cardH - 16.0));
    _scrollView.frame = CGRectMake(0, 0, MAX(0, cW - btnW), cardH);
}

- (void)updateWithCandidates:(NSArray<Candidate *> *)candidates
                  predicting:(BOOL)predicting
                     preedit:(NSString *)preedit {
    (void)preedit;
    _candidates = [candidates copy] ?: @[];
    _predicting = predicting;
    [self setNeedsLayout];
    [self layoutIfNeeded];
    [self rebuildButtons];
    [_scrollView setContentOffset:CGPointZero animated:NO];
}

- (void)rebuildButtons {
    for (UIView *sub in _scrollView.subviews) [sub removeFromSuperview];
    CGFloat cardH = CGRectGetHeight(_cardView.bounds);
    if (cardH < 20.0) cardH = 35.0;

    if (!_candidates.count) {
        if (_englishMode) {
            _scrollView.contentSize = CGSizeZero;
            return;
        }
        CGFloat x = 4.0;
        UIFont *font = [UIFont systemFontOfSize:16.5 weight:UIFontWeightRegular];
        for (NSUInteger i = 0; i < _quickSymbols.count; ++i) {
            NSString *sym = _quickSymbols[i];
            UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
            [btn setTitle:sym forState:UIControlStateNormal];
            [btn setTitleColor:_theme.secondaryTextColor forState:UIControlStateNormal];
            btn.titleLabel.font = font;
            btn.tag = (NSInteger)i;
            btn.accessibilityIdentifier = [NSString stringWithFormat:@"quick_%lu", (unsigned long)i];
            [btn addTarget:self action:@selector(onQuickSymbolTap:) forControlEvents:UIControlEventTouchUpInside];
            CGFloat w = 48.0;
            BOOL leftWeighted = [@[@"，", @"。", @"？", @"！", @"、", @"："] containsObject:sym];
            btn.frame = CGRectMake(x + (leftWeighted ? 4.0 : 0.0), 0, w, cardH);
            [_scrollView addSubview:btn];
            x += w;
            if (i + 1 < _quickSymbols.count) {
                UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(x, 9.0, 0.5, cardH - 18.0)];
                sep.backgroundColor = _theme.dividerColor;
                [_scrollView addSubview:sep];
                x += 1.0;
            }
        }
        _scrollView.contentSize = CGSizeMake(x + 6.0, cardH);
        return;
    }

    NSUInteger limit = MIN(_candidates.count, 40u);
    CGFloat x = 8.0;
    for (NSUInteger i = 0; i < limit; ++i) {
        NSString *text = _candidates[i].text;
        BOOL primary = (i == 0 && !_predicting);
        UIFont *font = [UIFont systemFontOfSize:17.5 weight:UIFontWeightRegular];
        CGSize textSize = [text sizeWithAttributes:@{NSFontAttributeName: font}];
        CGFloat padX = primary ? 12.0 : 22.0;
        CGFloat itemW = MAX(primary ? 34.0 : 42.0, ceil(textSize.width) + padX);

        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.frame = CGRectMake(x, 0, itemW, cardH);
        [btn setTitle:text forState:UIControlStateNormal];
        [btn setTitleColor:_theme.keyTextColor forState:UIControlStateNormal];
        btn.titleLabel.font = font;
        btn.tag = (NSInteger)i;
        btn.accessibilityIdentifier = [NSString stringWithFormat:@"cand_%lu", (unsigned long)i];
        [btn addTarget:self action:@selector(onCandidateTap:) forControlEvents:UIControlEventTouchUpInside];

        if (!_predicting) {
            UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
                initWithTarget:self action:@selector(onCandidateLongPress:)];
            lp.minimumPressDuration = 0.42;
            [btn addGestureRecognizer:lp];
        }

        [_scrollView addSubview:btn];
        x += itemW;

        if (primary) {
            // Exact crisp 1pt vertical bar '|' right after top candidate, matching reference design!
            CGFloat barH = round(cardH * 0.62);
            UIView *primaryBar = [[UIView alloc] initWithFrame:CGRectMake(x + 1.0, (cardH - barH) * 0.5, 1.1, barH)];
            primaryBar.backgroundColor = _theme.candidatePrimaryBarColor;
            [_scrollView addSubview:primaryBar];
            x += 5.0;
        } else if (i + 1 < limit) {
            UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(x + 0.5, 9.0, 0.5, cardH - 18.0)];
            sep.backgroundColor = _theme.dividerColor;
            [_scrollView addSubview:sep];
            x += 2.0;
        }
    }
    _scrollView.contentSize = CGSizeMake(x + 8.0, cardH);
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

@end
