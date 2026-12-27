#import "QPExpandedCandidatesView.h"

@implementation QPExpandedCandidatesView {
    UIScrollView *_scrollView;
    UIView *_sidebar;
    UIView *_sidebarLine;
    UIButton *_collapseBtn;
    UIButton *_deleteBtn;
    UIButton *_clearBtn;
    NSArray<Candidate *> *_candidates;
    CGFloat _lastWidth;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _theme = [QPKeyboardTheme themeForDark:NO];

        _scrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
        _scrollView.delaysContentTouches = NO;
        _scrollView.alwaysBounceVertical = YES;
        [self addSubview:_scrollView];

        _sidebar = [[UIView alloc] initWithFrame:CGRectZero];
        [self addSubview:_sidebar];

        _sidebarLine = [[UIView alloc] initWithFrame:CGRectZero];
        [_sidebar addSubview:_sidebarLine];

        _collapseBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        [_collapseBtn addTarget:self action:@selector(onCollapse) forControlEvents:UIControlEventTouchUpInside];
        [_sidebar addSubview:_collapseBtn];

        _deleteBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        [_deleteBtn addTarget:self action:@selector(onDelete) forControlEvents:UIControlEventTouchUpInside];
        [_sidebar addSubview:_deleteBtn];

        _clearBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        [_clearBtn setTitle:@"重输" forState:UIControlStateNormal];
        _clearBtn.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightRegular];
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
    _sidebarLine.backgroundColor = _theme.dividerColor;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16.5
                                                                                      weight:UIFontWeightMedium];
    [_collapseBtn setImage:[UIImage systemImageNamed:@"chevron.up" withConfiguration:cfg]
                  forState:UIControlStateNormal];
    [_deleteBtn setImage:[UIImage systemImageNamed:@"delete.left" withConfiguration:cfg]
                forState:UIControlStateNormal];
    _collapseBtn.tintColor = _theme.keyTextColor;
    _deleteBtn.tintColor = _theme.keyTextColor;
    [_clearBtn setTitleColor:_theme.keyTextColor forState:UIControlStateNormal];

    for (UIButton *b in @[_collapseBtn, _deleteBtn, _clearBtn]) {
        b.backgroundColor = _theme.systemKeyColor;
        b.layer.cornerRadius = 6.0;
        b.layer.cornerCurve = kCACornerCurveContinuous;
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    CGFloat sideW = 58.0;
    _scrollView.frame = CGRectMake(0, 0, MAX(0, W - sideW), H);
    _sidebar.frame = CGRectMake(W - sideW, 0, sideW, H);
    _sidebarLine.frame = CGRectMake(0, 0, 0.5, H);

    CGFloat pad = 6.0;
    CGFloat btnH = floor((H - pad * 4.0) / 3.0);
    _collapseBtn.frame = CGRectMake(pad, pad, sideW - pad * 2.0, btnH);
    _deleteBtn.frame = CGRectMake(pad, pad * 2.0 + btnH, sideW - pad * 2.0, btnH);
    _clearBtn.frame = CGRectMake(pad, pad * 3.0 + btnH * 2.0, sideW - pad * 2.0, btnH);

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

    UIFont *font = [UIFont systemFontOfSize:18.0 weight:UIFontWeightRegular];
    CGFloat rowH = 44.0;
    CGFloat unitCol = W / 5.0;
    NSUInteger curCols = 0;
    CGFloat y = 0.0;

    for (NSUInteger i = 0; i < _candidates.count; ++i) {
        NSString *text = _candidates[i].text;
        CGFloat textW = ceil([text sizeWithAttributes:@{NSFontAttributeName: font}].width) + 22.0;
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
        btn.titleLabel.font = (i == 0) ? [UIFont systemFontOfSize:18.0 weight:UIFontWeightMedium] : font;
        btn.tag = (NSInteger)i;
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
    _scrollView.contentSize = CGSizeMake(W, y + rowH + 8.0);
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
