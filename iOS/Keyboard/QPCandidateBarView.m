#import "QPCandidateBarView.h"

@implementation QPCandidateBarView {
    UIScrollView *_scrollView;
    UIButton *_expandButton;
    UIView *_rightSeparator;
    UIView *_bottomHairline;
    NSArray<Candidate *> *_candidates;
    NSArray<NSString *> *_quickSymbols;
    BOOL _predicting;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _theme = [QPKeyboardTheme themeForDark:NO];
        _quickSymbols = @[@"，", @"。", @"？", @"！", @"、", @"：", @"“”"];

        _scrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
        _scrollView.clipsToBounds = YES;
        _scrollView.showsHorizontalScrollIndicator = NO;
        _scrollView.showsVerticalScrollIndicator = NO;
        _scrollView.delaysContentTouches = NO;
        _scrollView.canCancelContentTouches = YES;
        _scrollView.alwaysBounceHorizontal = YES;
        [self addSubview:_scrollView];

        _rightSeparator = [[UIView alloc] initWithFrame:CGRectZero];
        [self addSubview:_rightSeparator];

        _expandButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [_expandButton addTarget:self action:@selector(onExpandTap) forControlEvents:UIControlEventTouchUpInside];
        _expandButton.accessibilityLabel = @"展开候选词";
        [self addSubview:_expandButton];

        _bottomHairline = [[UIView alloc] initWithFrame:CGRectZero];
        [self addSubview:_bottomHairline];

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
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:14.5
                                                                                      weight:UIFontWeightMedium];
    UIImage *img = [UIImage systemImageNamed:sym withConfiguration:cfg];
    [_expandButton setImage:img forState:UIControlStateNormal];
    _expandButton.tintColor = _theme.keyTextColor;
}

- (void)refreshAppearance {
    _rightSeparator.backgroundColor = _theme.dividerColor;
    _bottomHairline.backgroundColor = _theme.dividerColor;
    [self updateChevronIcon];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    BOOL showExpand = _candidates.count > 1 && !_predicting;
    CGFloat btnW = showExpand ? 44.0 : 0.0;
    _expandButton.hidden = !showExpand;
    _rightSeparator.hidden = !showExpand;
    _expandButton.frame = CGRectMake(W - btnW, 0, btnW, H);
    _rightSeparator.frame = CGRectMake(W - btnW - 0.5, 9.0, 0.5, MAX(0, H - 18.0));
    _scrollView.frame = CGRectMake(0, 0, W - btnW, H);
    _bottomHairline.frame = CGRectMake(0, H - 0.5, W, 0.5);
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
    CGFloat H = CGRectGetHeight(self.bounds);
    if (H < 20) H = 44.0;

    if (!_candidates.count) {
        if (_englishMode) {
            _scrollView.contentSize = CGSizeZero;
            return;
        }
        // Subtle native-style quick Chinese punctuation bar when idle in Chinese mode.
        CGFloat x = 6.0;
        UIFont *font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightRegular];
        for (NSUInteger i = 0; i < _quickSymbols.count; ++i) {
            NSString *sym = _quickSymbols[i];
            UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
            [btn setTitle:sym forState:UIControlStateNormal];
            [btn setTitleColor:_theme.secondaryTextColor forState:UIControlStateNormal];
            btn.titleLabel.font = font;
            btn.tag = (NSInteger)i;
            [btn addTarget:self action:@selector(onQuickSymbolTap:) forControlEvents:UIControlEventTouchUpInside];
            CGFloat w = 48.0;
            // CJK fullwidth punctuation glyphs carry built-in right-side advance; optically center them.
            BOOL leftWeighted = [@[@"，", @"。", @"？", @"！", @"、", @"："] containsObject:sym];
            btn.frame = CGRectMake(x + (leftWeighted ? 4.0 : 0.0), 0, w, H);
            [_scrollView addSubview:btn];
            x += w;
            if (i + 1 < _quickSymbols.count) {
                UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(x, 12.0, 0.5, H - 24.0)];
                sep.backgroundColor = _theme.dividerColor;
                [_scrollView addSubview:sep];
                x += 1.0;
            }
        }
        _scrollView.contentSize = CGSizeMake(x + 6.0, H);
        return;
    }

    NSUInteger limit = MIN(_candidates.count, 40u);
    CGFloat x = 6.0;
    for (NSUInteger i = 0; i < limit; ++i) {
        NSString *text = _candidates[i].text;
        BOOL primary = (i == 0 && !_predicting);
        UIFont *font = [UIFont systemFontOfSize:18.0 weight:primary ? UIFontWeightMedium : UIFontWeightRegular];
        CGSize textSize = [text sizeWithAttributes:@{NSFontAttributeName: font}];
        CGFloat itemW = MAX(48.0, ceil(textSize.width) + 26.0);

        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.frame = CGRectMake(x, 4.0, itemW, H - 8.0);
        [btn setTitle:text forState:UIControlStateNormal];
        [btn setTitleColor:primary ? _theme.accentTextColor : _theme.keyTextColor forState:UIControlStateNormal];
        btn.titleLabel.font = font;
        if (primary) {
            btn.backgroundColor = _theme.candidatePillColor;
            btn.layer.cornerRadius = 7.0;
            btn.layer.cornerCurve = kCACornerCurveContinuous;
        }
        btn.tag = (NSInteger)i;
        [btn addTarget:self action:@selector(onCandidateTap:) forControlEvents:UIControlEventTouchUpInside];

        if (!_predicting) {
            UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
                initWithTarget:self action:@selector(onCandidateLongPress:)];
            lp.minimumPressDuration = 0.42;
            [btn addGestureRecognizer:lp];
        }

        [_scrollView addSubview:btn];
        x += itemW;

        if (i + 1 < limit) {
            UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(x + 1.0, 12.0, 0.5, H - 24.0)];
            sep.backgroundColor = _theme.dividerColor;
            [_scrollView addSubview:sep];
            x += 3.0;
        }
    }
    _scrollView.contentSize = CGSizeMake(x + 8.0, H);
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
