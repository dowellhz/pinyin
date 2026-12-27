#import "QPExpandedCandidatesView.h"

@implementation QPExpandedCandidatesView {
    UIView *_gridCard;
    UIScrollView *_scrollView;
    UIView *_sidebar;
    UIButton *_collapseBtn;
    UIButton *_deleteBtn;
    UIButton *_clearBtn;
    NSArray<Candidate *> *_candidates;
    CGFloat _lastWidth;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.opaque = NO;
        _theme = [QPKeyboardTheme themeForDark:NO];

        _gridCard = [[UIView alloc] initWithFrame:CGRectZero];
        _gridCard.layer.cornerRadius = 6.8;
        _gridCard.layer.cornerCurve = kCACornerCurveContinuous;
        _gridCard.layer.borderWidth = 0.5;
        _gridCard.clipsToBounds = YES;
        [self addSubview:_gridCard];

        _scrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
        _scrollView.delaysContentTouches = NO;
        _scrollView.alwaysBounceVertical = YES;
        [_gridCard addSubview:_scrollView];

        _sidebar = [[UIView alloc] initWithFrame:CGRectZero];
        [self addSubview:_sidebar];

        _collapseBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        _collapseBtn.accessibilityIdentifier = @"exp_collapse";
        [_collapseBtn addTarget:self action:@selector(onCollapse) forControlEvents:UIControlEventTouchUpInside];
        [_sidebar addSubview:_collapseBtn];

        _deleteBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        _deleteBtn.accessibilityIdentifier = @"exp_delete";
        [_deleteBtn addTarget:self action:@selector(onDelete) forControlEvents:UIControlEventTouchUpInside];
        [_sidebar addSubview:_deleteBtn];

        _clearBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        _clearBtn.accessibilityIdentifier = @"exp_clear";
        [_clearBtn setTitle:@"重输" forState:UIControlStateNormal];
        _clearBtn.titleLabel.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
        [_clearBtn addTarget:self action:@selector(onClear) forControlEvents:UIControlEventTouchUpInside];
        [_sidebar addSubview:_clearBtn];

        [self applyTheme];
    }
    return self;
}

- (void)setTheme:(QPKeyboardTheme *)theme {
    _theme = theme;
    [self applyTheme];
    [self rebuildGrid];
}

- (void)applyTheme {
    _gridCard.backgroundColor = _theme.candidateCardColor;
    _gridCard.layer.borderColor = _theme.candidateCardBorderColor.CGColor;

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16.5
                                                                                      weight:UIFontWeightMedium];
    [_collapseBtn setImage:[UIImage systemImageNamed:@"chevron.up" withConfiguration:cfg]
                  forState:UIControlStateNormal];
    [_deleteBtn setImage:[UIImage systemImageNamed:@"delete.left" withConfiguration:cfg]
                forState:UIControlStateNormal];
    _collapseBtn.tintColor = _theme.keyTextColor;
    _deleteBtn.tintColor = _theme.keyTextColor;
    [_clearBtn setTitleColor:_theme.confirmKeyTextColor forState:UIControlStateNormal];

    for (UIButton *b in @[_collapseBtn, _deleteBtn]) {
        b.backgroundColor = _theme.systemKeyColor;
        b.layer.cornerRadius = 6.8;
        b.layer.cornerCurve = kCACornerCurveContinuous;
        b.layer.borderWidth = 0.5;
        b.layer.borderColor = _theme.keyBorderColor.CGColor;
    }
    _clearBtn.backgroundColor = _theme.confirmKeyColor;
    _clearBtn.layer.cornerRadius = 6.8;
    _clearBtn.layer.cornerCurve = kCACornerCurveContinuous;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    CGFloat sidePad = round(W * 0.014 * 2.0) * 0.5;
    if (sidePad < 5.0) sidePad = 5.0;
    CGFloat bottomPad = 11.5;
    CGFloat bodyH = MAX(60.0, H - bottomPad);
    CGFloat sideW = round(W * 0.135);
    CGFloat gap = 5.0;

    _gridCard.frame = CGRectMake(sidePad, 0, MAX(0, W - 2.0 * sidePad - sideW - gap), bodyH);
    _scrollView.frame = _gridCard.bounds;
    _sidebar.frame = CGRectMake(W - sidePad - sideW, 0, sideW, bodyH);

    CGFloat vGap = 8.0;
    CGFloat btnH = floor((bodyH - vGap * 2.0) / 3.0);
    _collapseBtn.frame = CGRectMake(0, 0, sideW, btnH);
    _deleteBtn.frame = CGRectMake(0, btnH + vGap, sideW, btnH);
    _clearBtn.frame = CGRectMake(0, (btnH + vGap) * 2.0, sideW, bodyH - (btnH + vGap) * 2.0);

    if (fabs(_lastWidth - CGRectGetWidth(_scrollView.bounds)) > 0.5) {
        _lastWidth = CGRectGetWidth(_scrollView.bounds);
        [self rebuildGrid];
    }
}

- (void)reloadWithCandidates:(NSArray<Candidate *> *)candidates {
    _candidates = [candidates copy] ?: @[];
    [self rebuildGrid];
    [_scrollView setContentOffset:CGPointZero animated:NO];
}

- (void)rebuildGrid {
    for (UIView *sub in _scrollView.subviews) [sub removeFromSuperview];
    CGFloat W = CGRectGetWidth(_scrollView.bounds);
    if (W < 40 || !_candidates.count) {
        _scrollView.contentSize = CGSizeZero;
        return;
    }

    UIFont *font = [UIFont systemFontOfSize:17.5 weight:UIFontWeightRegular];
    CGFloat rowH = 43.0;
    CGFloat unitCol = W / 5.0;
    NSUInteger curCols = 0;
    CGFloat y = 0.0;

    for (NSUInteger i = 0; i < _candidates.count; ++i) {
        NSString *text = _candidates[i].text;
        CGFloat textW = ceil([text sizeWithAttributes:@{NSFontAttributeName: font}].width) + 20.0;
        NSUInteger span = MAX(1u, MIN(5u, (NSUInteger)ceil(textW / unitCol)));
        if (curCols + span > 5) {
            UIView *rowLine = [[UIView alloc] initWithFrame:CGRectMake(0, y + rowH - 0.5, W, 0.5)];
            rowLine.backgroundColor = _theme.dividerColor;
            [_scrollView addSubview:rowLine];
            y += rowH;
            curCols = 0;
        }
        CGFloat x = curCols * unitCol;
        CGFloat cellW = (curCols + span == 5) ? (W - x) : (span * unitCol);

        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.frame = CGRectMake(x, y, cellW, rowH);
        [btn setTitle:text forState:UIControlStateNormal];
        [btn setTitleColor:_theme.keyTextColor forState:UIControlStateNormal];
        btn.titleLabel.font = (i == 0) ? [UIFont systemFontOfSize:17.5 weight:UIFontWeightMedium] : font;
        btn.tag = (NSInteger)i;
        btn.accessibilityIdentifier = [NSString stringWithFormat:@"exp_cand_%lu", (unsigned long)i];
        [btn addTarget:self action:@selector(onSelect:) forControlEvents:UIControlEventTouchUpInside];
        [_scrollView addSubview:btn];

        curCols += span;
        if (curCols < 5) {
            UIView *vLine = [[UIView alloc] initWithFrame:CGRectMake(x + cellW - 0.5, y + 10.0, 0.5, rowH - 20.0)];
            vLine.backgroundColor = _theme.dividerColor;
            [_scrollView addSubview:vLine];
        }
    }
    UIView *endLine = [[UIView alloc] initWithFrame:CGRectMake(0, y + rowH - 0.5, W, 0.5)];
    endLine.backgroundColor = _theme.dividerColor;
    [_scrollView addSubview:endLine];
    _scrollView.contentSize = CGSizeMake(W, y + rowH + 6.0);
}

- (void)onSelect:(UIButton *)sender {
    [self.delegate expandedView:self didSelectCandidateAtIndex:(NSUInteger)sender.tag];
}

- (void)onCollapse {
    [self.delegate expandedViewDidTapCollapse:self];
}

- (void)onDelete {
    [self.delegate expandedViewDidTapBackspace:self];
}

- (void)onClear {
    [self.delegate expandedViewDidTapClear:self];
}

@end
