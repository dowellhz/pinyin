#import "QPExpandedCandidatesView.h"
#import "QPCharUtils.h"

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
    UIScrollView *_syllableScrollView;
    UIView *_syllableDivider;
    UIScrollView *_scrollView;
    UIView *_sidebar;
    QPSidebarCapButton *_collapseBtn;
    QPSidebarCapButton *_deleteBtn;
    QPSidebarCapButton *_clearBtn;
    NSArray<Candidate *> *_candidates;
    NSArray<NSString *> *_syllables;
    NSString *_selectedSyllable;
    CGFloat _lastWidth;
    CGRect _lastFoldInScroll;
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
    _syllables = @[];
    _selectedSyllable = nil;
    for (UIView *sub in _syllableScrollView.subviews) {
        if ([sub isKindOfClass:UIButton.class]) {
            [(UIButton *)sub setTitle:@"" forState:UIControlStateNormal];
        }
        [sub removeFromSuperview];
    }
    _syllableScrollView.contentSize = CGSizeZero;
    _syllableScrollView.hidden = YES;
    _syllableDivider.hidden = YES;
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

        _syllableScrollView = [[QPExpandedScrollView alloc] initWithFrame:CGRectZero];
        _syllableScrollView.clipsToBounds = YES;
        _syllableScrollView.showsHorizontalScrollIndicator = NO;
        _syllableScrollView.showsVerticalScrollIndicator = NO;
        _syllableScrollView.delaysContentTouches = NO;
        _syllableScrollView.canCancelContentTouches = YES;
        _syllableScrollView.alwaysBounceVertical = YES;
        _syllableScrollView.alwaysBounceHorizontal = NO;
        _syllableScrollView.hidden = YES;
        _syllableScrollView.accessibilityIdentifier = @"exp_syllable_list";
        QPConfigurePlainExpandedScrollView(_syllableScrollView);
        [_gridCard addSubview:_syllableScrollView];

        _syllableDivider = [[UIView alloc] initWithFrame:CGRectZero];
        _syllableDivider.hidden = YES;
        [_gridCard addSubview:_syllableDivider];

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
    _syllableDivider.backgroundColor = _theme.dividerColor;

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
    if (self.window) {
        if (_scrollView) QPConfigurePlainExpandedScrollView(_scrollView);
        if (_syllableScrollView) QPConfigurePlainExpandedScrollView(_syllableScrollView);
    }
}

- (void)layoutGridSubviews {
    CGFloat cardW = CGRectGetWidth(_gridCard.bounds);
    CGFloat cardH = CGRectGetHeight(_gridCard.bounds);
    BOOL showSyl = (_syllables.count > 0);
    CGFloat maxSylW = (cardW >= 540.0) ? 88.0 : 70.0;
    CGFloat sylW = showSyl ? MIN(maxSylW, MAX(58.0, round(cardW * 0.21))) : 0.0;
    _syllableScrollView.hidden = !showSyl;
    _syllableDivider.hidden = !showSyl;
    if (showSyl) {
        _syllableScrollView.frame = CGRectMake(0, 0, sylW - 0.5, cardH);
        _syllableDivider.frame = CGRectMake(sylW - 0.5, 0, 0.5, cardH);
    } else {
        _syllableScrollView.frame = CGRectZero;
        _syllableDivider.frame = CGRectZero;
    }
    _scrollView.frame = CGRectMake(sylW, 0, MAX(0.0, cardW - sylW), cardH);
}

- (CGRect)activeVerticalFoldInScrollView {
    if (CGRectIsEmpty(_verticalFold)) return CGRectZero;
    // Keep the gap fixed in the viewport as the scroll view's bounds origin changes.
    CGRect gap = [self convertRect:_verticalFold toView:_scrollView];
    return CGRectOffset(gap, -_scrollView.contentOffset.x, -_scrollView.contentOffset.y);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    CGFloat sidePad = round(MIN(16.0, W * 0.014) * 2.0) * 0.5;
    if (sidePad < 5.0) sidePad = 5.0;
    CGFloat bottomPad = 11.5;
    CGFloat bodyH = MAX(60.0, H - bottomPad);
    CGFloat sideW = (W >= 600.0) ? MIN(96.0, round(W * 0.105)) : round(W * 0.135);
    CGFloat gap = 5.0;

    _gridCard.frame = CGRectMake(sidePad, 0, MAX(0, W - 2.0 * sidePad - sideW - gap), bodyH);
    [self layoutGridSubviews];
    _sidebar.frame = CGRectMake(W - sidePad - sideW, 0, sideW, bodyH);

    CGFloat vGap = 8.0;
    CGFloat btnH = floor((bodyH - vGap * 2.0) / 3.0);
    _collapseBtn.frame = CGRectMake(0, 0, sideW, btnH);
    _deleteBtn.frame = CGRectMake(0, btnH + vGap, sideW, btnH);
    _clearBtn.frame = CGRectMake(0, (btnH + vGap) * 2.0, sideW, bodyH - (btnH + vGap) * 2.0);
    [_collapseBtn setNeedsDisplay];
    [_deleteBtn setNeedsDisplay];
    [_clearBtn setNeedsDisplay];

    CGRect foldNow = [self activeVerticalFoldInScrollView];
    if (fabs(_lastWidth - CGRectGetWidth(_scrollView.bounds)) > 0.5 ||
        !CGRectEqualToRect(_lastFoldInScroll, foldNow)) {
        _lastWidth = CGRectGetWidth(_scrollView.bounds);
        _lastFoldInScroll = foldNow;
        [self rebuildGrid];
    }
}

- (void)reloadWithCandidates:(NSArray<Candidate *> *)candidates {
    [self reloadWithCandidates:candidates syllables:nil selectedSyllable:nil];
}

- (void)reloadWithCandidates:(NSArray<Candidate *> *)candidates
                   syllables:(NSArray<NSString *> *)syllables
            selectedSyllable:(NSString *)selectedSyllable {
    _candidates = [candidates copy] ?: @[];
    BOOL sylChanged = !((_syllables ?: @[]) && [(_syllables ?: @[]) isEqualToArray:(syllables ?: @[])]);
    _syllables = [syllables copy] ?: @[];
    _selectedSyllable = [selectedSyllable copy];
    [self layoutGridSubviews];
    _lastWidth = CGRectGetWidth(_scrollView.bounds);
    [self rebuildGrid];
    [_scrollView setContentOffset:CGPointZero animated:NO];
    if (sylChanged || !_selectedSyllable.length) {
        [_syllableScrollView setContentOffset:CGPointZero animated:NO];
    }
}

- (void)rebuildSyllableSidebar {
    for (UIView *sub in _syllableScrollView.subviews) {
        if ([sub isKindOfClass:UIButton.class]) {
            [(UIButton *)sub setTitle:@"" forState:UIControlStateNormal];
        }
        [sub removeFromSuperview];
    }
    if (!_syllables.count || _syllableScrollView.hidden) {
        _syllableScrollView.contentSize = CGSizeZero;
        return;
    }
    CGFloat W = CGRectGetWidth(_syllableScrollView.bounds);
    if (W < 20.0) return;
    CGFloat rowH = 38.0;
    UIFont *regFont = [_theme fontOfSize:15.0 weight:UIFontWeightMedium];
    UIFont *selFont = [_theme fontOfSize:15.5 weight:UIFontWeightSemibold];
    UIColor *activeFill = [_theme.candidatePrimaryTextColor colorWithAlphaComponent:(_theme.dark ? 0.16 : 0.10)];

    NSUInteger total = _syllables.count + 1;
    for (NSUInteger i = 0; i < total; ++i) {
        BOOL isAll = (i == 0);
        NSString *syl = isAll ? nil : _syllables[i - 1];
        NSString *title = isAll ? @"全部" : syl;
        BOOL selected = isAll ? (_selectedSyllable.length == 0)
                              : ([_selectedSyllable isEqualToString:syl]);

        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.frame = CGRectMake(0, i * rowH, W, rowH);
        if (selected) {
            UIView *pill = [[UIView alloc] initWithFrame:CGRectInset(btn.bounds, 5.0, 4.5)];
            pill.backgroundColor = activeFill;
            pill.layer.cornerRadius = 6.5;
            pill.layer.cornerCurve = kCACornerCurveContinuous;
            pill.userInteractionEnabled = NO;
            [btn addSubview:pill];
        }
        [btn setTitle:title forState:UIControlStateNormal];
        [btn setTitleColor:(selected ? _theme.candidatePrimaryTextColor : _theme.candidateSecondaryTextColor)
                  forState:UIControlStateNormal];
        [btn setTitleColor:_theme.candidatePrimaryTextColor forState:UIControlStateHighlighted];
        btn.titleLabel.font = selected ? selFont : regFont;
        btn.tag = isAll ? -1 : (NSInteger)(i - 1);
        btn.accessibilityIdentifier = isAll ? @"exp_syl_all" : [NSString stringWithFormat:@"exp_syl_%@", syl];
        [btn addTarget:self action:@selector(onSelectSyllable:) forControlEvents:UIControlEventTouchUpInside];
        [_syllableScrollView addSubview:btn];

        UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(8.0, (i + 1) * rowH - 0.5, MAX(0.0, W - 16.0), 0.5)];
        sep.backgroundColor = _theme.dividerColor;
        [_syllableScrollView addSubview:sep];
    }
    _syllableScrollView.contentSize = CGSizeMake(W, total * rowH + 6.0);
}

- (void)rebuildGrid {
    _activeTouchCount = 0;
    _pressedTag = NSNotFound;
    _pressedCandidate = nil;
    [UIView performWithoutAnimation:^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [self rebuildSyllableSidebar];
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

        CGRect foldInScroll = [self activeVerticalFoldInScrollView];
        BOOL splitFold = !CGRectIsEmpty(foldInScroll) &&
                         CGRectGetMinX(foldInScroll) > 110.0 &&
                         CGRectGetMaxX(foldInScroll) < (W - 110.0);
        CGFloat leftPaneW = splitFold ? floor(CGRectGetMinX(foldInScroll) - 4.0) : W;
        CGFloat rightPaneX = splitFold ? ceil(CGRectGetMaxX(foldInScroll) + 4.0) : 0.0;
        CGFloat rightPaneW = splitFold ? MAX(80.0, W - rightPaneX) : 0.0;
        NSUInteger leftCols = (_syllables.count > 0) ? 3u : 4u;
        NSUInteger rightCols = 4u;

        NSUInteger maxCols = (_syllables.count > 0) ? 4u : 5u;
        if (W >= 880.0) {
            maxCols = (_syllables.count > 0) ? 8u : 9u;
        } else if (W >= 540.0) {
            maxCols = (_syllables.count > 0) ? 6u : 7u;
        }
        UIFont *font = [_theme fontOfSize:17.5 weight:UIFontWeightRegular];
        UIFont *primaryFont = [_theme fontOfSize:17.5 weight:UIFontWeightMedium];
        UIFont *noteFont = [_theme fontOfSize:13.5 weight:UIFontWeightRegular];
        CGFloat rowH = 43.0;
        NSUInteger pane = 0; // 0 = single/left pane, 1 = right pane when splitFold
        NSUInteger curCols = 0;
        CGFloat y = 0.0;

        for (NSUInteger i = 0; i < _candidates.count; ++i) {
            NSString *text = _candidates[i].annotatedText.length ? _candidates[i].annotatedText : (_candidates[i].text ?: @"");
            UIFont *itemFont = (i == 0) ? primaryFont : font;
            NSAttributedString *styledNormal = QPStyledCandidateLabel(
                text,
                @{NSFontAttributeName: itemFont, NSForegroundColorAttributeName: _theme.candidatePrimaryTextColor},
                @{NSFontAttributeName: noteFont, NSForegroundColorAttributeName: _theme.candidateSecondaryTextColor,
                  NSBaselineOffsetAttributeName: @(0.5)});
            CGFloat rawW = styledNormal ? styledNormal.size.width : [text sizeWithAttributes:@{NSFontAttributeName: itemFont}].width;
            CGFloat textW = ceil(rawW) + 20.0;

            NSUInteger paneMaxCols = splitFold ? (pane == 0 ? leftCols : rightCols) : maxCols;
            CGFloat paneW = splitFold ? (pane == 0 ? leftPaneW : rightPaneW) : W;
            CGFloat paneOriginX = splitFold ? (pane == 0 ? 0.0 : rightPaneX) : 0.0;
            CGFloat unitCol = paneW / (CGFloat)paneMaxCols;
            NSUInteger span = MAX(1u, MIN(paneMaxCols, (NSUInteger)ceil(textW / unitCol)));

            if (curCols + span > paneMaxCols) {
                if (splitFold && pane == 0) {
                    pane = 1;
                    curCols = 0;
                    paneMaxCols = rightCols;
                    paneW = rightPaneW;
                    paneOriginX = rightPaneX;
                    unitCol = paneW / (CGFloat)paneMaxCols;
                    span = MAX(1u, MIN(paneMaxCols, (NSUInteger)ceil(textW / unitCol)));
                } else {
                    if (splitFold) {
                        UIView *lLine = [[UIView alloc] initWithFrame:CGRectMake(0, y + rowH - 0.5, leftPaneW, 0.5)];
                        lLine.backgroundColor = _theme.dividerColor;
                        [_scrollView addSubview:lLine];
                        UIView *rLine = [[UIView alloc] initWithFrame:CGRectMake(rightPaneX, y + rowH - 0.5, rightPaneW, 0.5)];
                        rLine.backgroundColor = _theme.dividerColor;
                        [_scrollView addSubview:rLine];
                    } else {
                        UIView *rowLine = [[UIView alloc] initWithFrame:CGRectMake(0, y + rowH - 0.5, W, 0.5)];
                        rowLine.backgroundColor = _theme.dividerColor;
                        [_scrollView addSubview:rowLine];
                    }
                    y += rowH;
                    pane = 0;
                    curCols = 0;
                    paneMaxCols = splitFold ? leftCols : maxCols;
                    paneW = splitFold ? leftPaneW : W;
                    paneOriginX = 0.0;
                    unitCol = paneW / (CGFloat)paneMaxCols;
                    span = MAX(1u, MIN(paneMaxCols, (NSUInteger)ceil(textW / unitCol)));
                }
            }
            CGFloat localX = curCols * unitCol;
            CGFloat cellW = (curCols + span == paneMaxCols) ? (paneW - localX) : (span * unitCol);
            CGFloat x = paneOriginX + localX;

            UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
            btn.frame = CGRectMake(x, y, cellW, rowH);
            if (styledNormal) {
                NSAttributedString *styledHi = QPStyledCandidateLabel(
                    text,
                    @{NSFontAttributeName: itemFont, NSForegroundColorAttributeName: _theme.candidateSecondaryTextColor},
                    @{NSFontAttributeName: noteFont, NSForegroundColorAttributeName: _theme.candidateSecondaryTextColor,
                      NSBaselineOffsetAttributeName: @(0.5)});
                [btn setAttributedTitle:styledNormal forState:UIControlStateNormal];
                [btn setAttributedTitle:styledHi forState:UIControlStateHighlighted];
            } else {
                [btn setTitle:text forState:UIControlStateNormal];
                [btn setTitleColor:_theme.candidatePrimaryTextColor forState:UIControlStateNormal];
                [btn setTitleColor:_theme.candidateSecondaryTextColor forState:UIControlStateHighlighted];
            }
            btn.titleLabel.font = itemFont;
            btn.tag = (NSInteger)i;
            btn.accessibilityIdentifier = [NSString stringWithFormat:@"exp_cand_%lu", (unsigned long)i];
            [btn addTarget:self action:@selector(onTouchDown:) forControlEvents:UIControlEventTouchDown];
            [btn addTarget:self action:@selector(onTouchCancel:)
          forControlEvents:(UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
            [btn addTarget:self action:@selector(onSelect:) forControlEvents:UIControlEventTouchUpInside];
            [_scrollView addSubview:btn];

            curCols += span;
            if (curCols < paneMaxCols) {
                UIView *vLine = [[UIView alloc] initWithFrame:CGRectMake(x + cellW - 0.5, y + 10.0, 0.5, rowH - 20.0)];
                vLine.backgroundColor = _theme.dividerColor;
                [_scrollView addSubview:vLine];
            }
        }
        if (splitFold) {
            UIView *lEnd = [[UIView alloc] initWithFrame:CGRectMake(0, y + rowH - 0.5, leftPaneW, 0.5)];
            lEnd.backgroundColor = _theme.dividerColor;
            [_scrollView addSubview:lEnd];
            UIView *rEnd = [[UIView alloc] initWithFrame:CGRectMake(rightPaneX, y + rowH - 0.5, rightPaneW, 0.5)];
            rEnd.backgroundColor = _theme.dividerColor;
            [_scrollView addSubview:rEnd];
        } else {
            UIView *endLine = [[UIView alloc] initWithFrame:CGRectMake(0, y + rowH - 0.5, W, 0.5)];
            endLine.backgroundColor = _theme.dividerColor;
            [_scrollView addSubview:endLine];
        }
        _scrollView.contentSize = CGSizeMake(W, y + rowH + 6.0);
        [CATransaction commit];
    }];
}

- (void)onSelectSyllable:(UIButton *)sender {
    NSString *syl = (sender.tag >= 0 && (NSUInteger)sender.tag < _syllables.count)
                  ? _syllables[(NSUInteger)sender.tag]
                  : nil;
    if ([self.delegate respondsToSelector:@selector(expandedView:didSelectSyllable:)]) {
        [self.delegate expandedView:self didSelectSyllable:syl];
    }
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
