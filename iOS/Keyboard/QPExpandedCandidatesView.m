#import "QPExpandedCandidatesView.h"

@interface QPSidebarCapButton : UIButton
@property(nonatomic, strong, nullable) UIImage *capImage;
@property(nonatomic) BOOL lightPressTint;
@end

@implementation QPSidebarCapButton
- (void)setCapImage:(UIImage *)capImage {
    _capImage = capImage;
    [self setNeedsDisplay];
}
- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    if (_capImage) [self setNeedsDisplay];
}
- (void)drawRect:(CGRect)rect {
    (void)rect;
    if (_capImage) {
        [QPKeyboardTheme drawSliceImage:_capImage
                                 inRect:self.bounds
                              aspectFit:NO
                            highlighted:self.isHighlighted
                              lightTint:_lightPressTint];
    }
}
@end

@interface QPExpandedScrollView : UIScrollView
@end

@implementation QPExpandedScrollView
- (BOOL)touchesShouldCancelInContentView:(UIView *)view {
    (void)view;
    return YES;
}
@end

static void QPConfigurePlainExpandedScrollView(UIScrollView *sv) {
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

@implementation QPExpandedCandidatesView {
    UIView *_gridCard;
    UIScrollView *_scrollView;
    UIView *_sidebar;
    QPSidebarCapButton *_collapseBtn;
    QPSidebarCapButton *_deleteBtn;
    QPSidebarCapButton *_clearBtn;
    NSArray<Candidate *> *_candidates;
    CGFloat _lastWidth;
    NSInteger _activeTouchCount;
    NSInteger _pressedTag;
    Candidate *_pressedCandidate;
}

- (BOOL)hasActiveCandidateTouch {
    return _activeTouchCount > 0;
}

- (void)purgeSensitiveTitles {
    _activeTouchCount = 0;
    _pressedTag = NSNotFound;
    _pressedCandidate = nil;
    _candidates = @[];
    for (UIView *sub in _scrollView.subviews) {
        if ([sub isKindOfClass:UIButton.class]) {
            [(UIButton *)sub setTitle:@"" forState:UIControlStateNormal];
        }
        [sub removeFromSuperview];
    }
    _scrollView.contentSize = CGSizeZero;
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

        _scrollView = [[QPExpandedScrollView alloc] initWithFrame:CGRectZero];
        _scrollView.clipsToBounds = YES;
        _scrollView.showsHorizontalScrollIndicator = NO;
        _scrollView.delaysContentTouches = NO;
        _scrollView.canCancelContentTouches = YES;
        _scrollView.alwaysBounceVertical = YES;
        _scrollView.alwaysBounceHorizontal = NO;
        [_scrollView.panGestureRecognizer addTarget:self action:@selector(onScrollPan:)];
        QPConfigurePlainExpandedScrollView(_scrollView);
        [_gridCard addSubview:_scrollView];

        _sidebar = [[UIView alloc] initWithFrame:CGRectZero];
        [self addSubview:_sidebar];

        _collapseBtn = [QPSidebarCapButton buttonWithType:UIButtonTypeSystem];
        _collapseBtn.accessibilityIdentifier = @"exp_collapse";
        [_collapseBtn addTarget:self action:@selector(onCollapse) forControlEvents:UIControlEventTouchUpInside];
        [_sidebar addSubview:_collapseBtn];

        _deleteBtn = [QPSidebarCapButton buttonWithType:UIButtonTypeSystem];
        _deleteBtn.accessibilityIdentifier = @"exp_delete";
        [_deleteBtn addTarget:self action:@selector(onDelete) forControlEvents:UIControlEventTouchUpInside];
        [_sidebar addSubview:_deleteBtn];

        _clearBtn = [QPSidebarCapButton buttonWithType:UIButtonTypeSystem];
        _clearBtn.accessibilityIdentifier = @"exp_clear";
        [_clearBtn setTitle:@"重输" forState:UIControlStateNormal];
        [_clearBtn addTarget:self action:@selector(onClear) forControlEvents:UIControlEventTouchUpInside];
        [_sidebar addSubview:_clearBtn];

        [self applyTheme];
    }
    return self;
}

- (void)setTheme:(QPKeyboardTheme *)theme {
    if (_theme == theme) return;
    _theme = theme;
    [self applyTheme];
    [self rebuildGrid];
}

- (void)applyTheme {
    _gridCard.backgroundColor = _theme.candidateCardColor;
    _gridCard.layer.borderColor = _theme.candidateCardBorderColor.CGColor;
    _gridCard.layer.cornerRadius = _theme.isTextured ? 10.5 : 6.8;

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16.5
                                                                                      weight:UIFontWeightMedium];
    [_collapseBtn setImage:[UIImage systemImageNamed:@"chevron.up" withConfiguration:cfg]
                  forState:UIControlStateNormal];
    [_deleteBtn setImage:[UIImage systemImageNamed:@"delete.left" withConfiguration:cfg]
                forState:UIControlStateNormal];
    _collapseBtn.tintColor = _theme.systemKeyTextColor;
    _deleteBtn.tintColor = _theme.systemKeyTextColor;
    _clearBtn.titleLabel.font = [_theme fontOfSize:14.5 weight:UIFontWeightMedium];
    [_clearBtn setTitleColor:_theme.confirmKeyTextColor forState:UIControlStateNormal];

    BOOL darkFn = ([_theme.identifier isEqualToString:@"Typewriter"] ||
                   [_theme.identifier isEqualToString:@"Mechanical"] ||
                   [_theme.identifier isEqualToString:@"Timber"]);
    for (QPSidebarCapButton *b in @[_collapseBtn, _deleteBtn]) {
        if (_theme.isTextured && _theme.functionKeyImage) {
            b.capImage = _theme.functionKeyImage;
            b.lightPressTint = darkFn;
            b.backgroundColor = UIColor.clearColor;
            b.layer.borderWidth = 0.0;
        } else {
            b.capImage = nil;
            b.backgroundColor = _theme.systemKeyColor;
            b.layer.cornerRadius = 6.8;
            b.layer.cornerCurve = kCACornerCurveContinuous;
            b.layer.borderWidth = 0.5;
            b.layer.borderColor = _theme.keyBorderColor.CGColor;
        }
    }
    if (_theme.isTextured && _theme.confirmKeyImage) {
        _clearBtn.capImage = _theme.confirmKeyImage;
        _clearBtn.lightPressTint = YES;
        _clearBtn.backgroundColor = UIColor.clearColor;
    } else {
        _clearBtn.capImage = nil;
        _clearBtn.backgroundColor = _theme.confirmKeyColor;
        _clearBtn.layer.cornerRadius = 6.8;
        _clearBtn.layer.cornerCurve = kCACornerCurveContinuous;
    }
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window && _scrollView) {
        QPConfigurePlainExpandedScrollView(_scrollView);
    }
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
    [_collapseBtn setNeedsDisplay];
    [_deleteBtn setNeedsDisplay];
    [_clearBtn setNeedsDisplay];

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
    _activeTouchCount = 0;
    _pressedTag = NSNotFound;
    _pressedCandidate = nil;
    [UIView performWithoutAnimation:^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        for (UIView *sub in _scrollView.subviews) {
            if ([sub isKindOfClass:UIButton.class]) {
                [(UIButton *)sub setTitle:@"" forState:UIControlStateNormal];
            }
            [sub removeFromSuperview];
        }
        CGFloat W = CGRectGetWidth(_scrollView.bounds);
        if (W < 40 || !_candidates.count) {
            _scrollView.contentSize = CGSizeZero;
            [CATransaction commit];
            return;
        }

        UIFont *font = [_theme fontOfSize:17.5 weight:UIFontWeightRegular];
        UIFont *primaryFont = [_theme fontOfSize:17.5 weight:UIFontWeightMedium];
        CGFloat rowH = 43.0;
        CGFloat unitCol = W / 5.0;
        NSUInteger curCols = 0;
        CGFloat y = 0.0;

        for (NSUInteger i = 0; i < _candidates.count; ++i) {
            NSString *text = _candidates[i].text ?: @"";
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

            UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
            btn.frame = CGRectMake(x, y, cellW, rowH);
            [btn setTitle:text forState:UIControlStateNormal];
            [btn setTitleColor:_theme.candidatePrimaryTextColor forState:UIControlStateNormal];
            [btn setTitleColor:_theme.candidateSecondaryTextColor forState:UIControlStateHighlighted];
            btn.titleLabel.font = (i == 0) ? primaryFont : font;
            btn.tag = (NSInteger)i;
            btn.accessibilityIdentifier = [NSString stringWithFormat:@"exp_cand_%lu", (unsigned long)i];
            [btn addTarget:self action:@selector(onTouchDown:) forControlEvents:UIControlEventTouchDown];
            [btn addTarget:self action:@selector(onTouchCancel:)
          forControlEvents:(UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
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

- (void)onTouchDown:(UIButton *)sender {
    _activeTouchCount++;
    NSUInteger idx = (NSUInteger)sender.tag;
    _pressedTag = sender.tag;
    _pressedCandidate = (idx < _candidates.count) ? _candidates[idx] : nil;
}

- (void)onTouchCancel:(UIButton *)sender {
    if (_activeTouchCount > 0) _activeTouchCount--;
    if (_pressedTag == sender.tag) {
        _pressedTag = NSNotFound;
        _pressedCandidate = nil;
    }
}

- (void)onSelect:(UIButton *)sender {
    if (_activeTouchCount > 0) _activeTouchCount--;
    NSUInteger idx = (NSUInteger)sender.tag;
    Candidate *locked = (_pressedTag == sender.tag && _pressedCandidate)
                      ? _pressedCandidate
                      : ((idx < _candidates.count) ? _candidates[idx] : nil);
    _pressedTag = NSNotFound;
    _pressedCandidate = nil;
    [self.delegate expandedView:self didSelectCandidate:locked atIndex:idx];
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
