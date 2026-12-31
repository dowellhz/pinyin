#import "QPKeyGridView.h"
#import "QPSharedConfig.h"

typedef NS_ENUM(NSInteger, QPKeyKind) {
    QPKeyCharacter = 0,
    QPKeyShift,
    QPKeyApostrophe,
    QPKeyBackspace,
    QPKeyPageSwitch,
    QPKeyGlobe,
    QPKeySpace,
    QPKeyLanguage,
    QPKeyReturn
};

@interface QPKeySpec : NSObject
@property(nonatomic) QPKeyKind kind;
@property(nonatomic, copy) NSString *label;
@property(nonatomic, copy) NSString *output;
@property(nonatomic, copy, nullable) NSString *numberBadge;
@property(nonatomic, copy, nullable) NSString *swipeUpOutput;
@property(nonatomic, copy, nullable) NSString *symbolName;
@property(nonatomic) QPKeyPage targetPage;
@property(nonatomic) CGRect frame;
@property(nonatomic) BOOL systemStyle;
@property(nonatomic) BOOL t9Style;
@end

@implementation QPKeySpec
@end

@interface QPCalloutBubbleView : UIView
@property(nonatomic, copy) NSString *text;
@property(nonatomic, strong) QPKeyboardTheme *theme;
@property(nonatomic) CGRect keyFrameInOverlay;
@end

@implementation QPCalloutBubbleView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.opaque = NO;
        self.userInteractionEnabled = NO;
    }
    return self;
}
- (void)drawRect:(CGRect)rect {
    (void)rect;
    if (!_text.length || !_theme || CGRectIsEmpty(_keyFrameInOverlay)) return;
    CGRect kf = _keyFrameInOverlay;
    CGFloat topW = MAX(CGRectGetWidth(kf) * 1.44, 48.0);
    CGFloat topH = 44.0;
    CGFloat topX = CGRectGetMidX(kf) - topW * 0.5;
    topX = MAX(3.0, MIN(topX, CGRectGetWidth(self.bounds) - topW - 3.0));
    CGFloat topY = CGRectGetMinY(kf) - topH - 3.0;
    CGRect upper = CGRectMake(topX, topY, topW, topH);

    // Smooth single-contour iOS keycap popup silhouette connecting upper balloon to base keycap.
    CGFloat rTop = 10.0, rBot = 5.0;
    CGFloat neckY = CGRectGetMinY(kf) + 3.0;
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path moveToPoint:CGPointMake(CGRectGetMinX(kf) + rBot, CGRectGetMaxY(kf))];
    [path addLineToPoint:CGPointMake(CGRectGetMaxX(kf) - rBot, CGRectGetMaxY(kf))];
    [path addArcWithCenter:CGPointMake(CGRectGetMaxX(kf) - rBot, CGRectGetMaxY(kf) - rBot)
                    radius:rBot startAngle:M_PI_2 endAngle:0 clockwise:NO];
    [path addLineToPoint:CGPointMake(CGRectGetMaxX(kf), neckY)];
    [path addCurveToPoint:CGPointMake(CGRectGetMaxX(upper), CGRectGetMaxY(upper) - rTop)
            controlPoint1:CGPointMake(CGRectGetMaxX(kf), neckY - 5.0)
            controlPoint2:CGPointMake(CGRectGetMaxX(upper), CGRectGetMaxY(upper) - 2.0)];
    [path addLineToPoint:CGPointMake(CGRectGetMaxX(upper), CGRectGetMinY(upper) + rTop)];
    [path addArcWithCenter:CGPointMake(CGRectGetMaxX(upper) - rTop, CGRectGetMinY(upper) + rTop)
                    radius:rTop startAngle:0 endAngle:-M_PI_2 clockwise:NO];
    [path addLineToPoint:CGPointMake(CGRectGetMinX(upper) + rTop, CGRectGetMinY(upper))];
    [path addArcWithCenter:CGPointMake(CGRectGetMinX(upper) + rTop, CGRectGetMinY(upper) + rTop)
                    radius:rTop startAngle:-M_PI_2 endAngle:M_PI clockwise:NO];
    [path addLineToPoint:CGPointMake(CGRectGetMinX(upper), CGRectGetMaxY(upper) - rTop)];
    [path addCurveToPoint:CGPointMake(CGRectGetMinX(kf), neckY)
            controlPoint1:CGPointMake(CGRectGetMinX(upper), CGRectGetMaxY(upper) - 2.0)
            controlPoint2:CGPointMake(CGRectGetMinX(kf), neckY - 5.0)];
    [path addLineToPoint:CGPointMake(CGRectGetMinX(kf), CGRectGetMaxY(kf) - rBot)];
    [path addArcWithCenter:CGPointMake(CGRectGetMinX(kf) + rBot, CGRectGetMaxY(kf) - rBot)
                    radius:rBot startAngle:M_PI endAngle:M_PI_2 clockwise:NO];
    [path closePath];

    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 3), 9.0,
                                [UIColor colorWithWhite:0 alpha:_theme.dark ? 0.45 : 0.20].CGColor);
    [_theme.calloutFillColor setFill];
    [path fill];
    CGContextRestoreGState(ctx);

    [_theme.calloutBorderColor setStroke];
    path.lineWidth = 0.5;
    [path stroke];

    UIFont *font = [_theme fontOfSize:30.0 weight:UIFontWeightRegular];
    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: _theme.keyTextColor
    };
    CGSize sz = [_text sizeWithAttributes:attrs];
    CGPoint pt = CGPointMake(CGRectGetMidX(upper) - sz.width * 0.5,
                             CGRectGetMidY(upper) - sz.height * 0.5 - 1.0);
    [_text drawAtPoint:pt withAttributes:attrs];
}
@end

@implementation QPKeyGridView {
    NSArray<QPKeySpec *> *_keys;
    NSArray<NSArray<NSNumber *> *> *_rowIndices;
    NSMapTable<UITouch *, NSNumber *> *_activeTouches;
    NSMapTable<UITouch *, NSNumber *> *_initialTouchKeys;
    NSMapTable<UITouch *, NSValue *> *_touchStartPoints;
    NSMutableSet<UITouch *> *_swipedUpTouches;
    NSInteger _highlightedIndex;
    QPCalloutBubbleView *_callout;
    UIButton *_globeButton;
    UIButton *_t9DockButton;
    NSTimer *_backspaceTimer;
    NSUInteger _backspaceTicks;
    CGPoint _backspaceStartPt;
    BOOL _backspaceSwipeCleared;
    NSTimer *_returnHoldTimer;
    BOOL _returnLongPressed;
    NSTimer *_spaceHoldTimer;
    BOOL _trackpadActive;
    CGFloat _trackpadAnchorX;
    NSTimeInterval _lastShiftTap;
    CGSize _lastLayoutSize;
    CGRect _lastFoldRect;
    CGFloat _horizontalKeyInset;
    CGFloat _splitGutterMinX;
    CGFloat _splitGutterMaxX;
    NSArray *_cachedAccessibilityElements;
    NSMutableDictionary<NSString *, UIImage *> *_symbolImageCache;
}

- (void)setVerticalFold:(CGRect)verticalFold {
    if (CGRectEqualToRect(_verticalFold, verticalFold)) return;
    _verticalFold = verticalFold;
    [self setNeedsLayout];
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.opaque = NO;
        self.multipleTouchEnabled = YES;
        self.clipsToBounds = NO;
        _theme = [QPKeyboardTheme themeForDark:NO];
        _returnTitle = @"换行";
        _highlightedIndex = NSNotFound;
        _activeTouches = [NSMapTable weakToStrongObjectsMapTable];
        _initialTouchKeys = [NSMapTable weakToStrongObjectsMapTable];
        _touchStartPoints = [NSMapTable weakToStrongObjectsMapTable];
        _swipedUpTouches = [NSMutableSet set];
        _symbolImageCache = [NSMutableDictionary dictionary];

        _globeButton = [UIButton buttonWithType:UIButtonTypeCustom];
        _globeButton.backgroundColor = UIColor.clearColor;
        _globeButton.accessibilityLabel = @"切换输入法";
        [_globeButton addTarget:self action:@selector(onGlobeEvent:forEvent:)
               forControlEvents:UIControlEventAllTouchEvents];
        [self addSubview:_globeButton];

        _t9DockButton = [UIButton buttonWithType:UIButtonTypeCustom];
        _t9DockButton.hidden = YES;
        _t9DockButton.layer.cornerRadius = 11.0;
        _t9DockButton.layer.cornerCurve = kCACornerCurveContinuous;
        _t9DockButton.layer.borderWidth = 0.6;
        _t9DockButton.accessibilityIdentifier = @"key_t9_dock";
        [_t9DockButton addTarget:self action:@selector(onT9DockFlipTap)
                forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:_t9DockButton];

        _callout = [[QPCalloutBubbleView alloc] initWithFrame:CGRectZero];
        _callout.hidden = YES;
        [self addSubview:_callout];
    }
    return self;
}

- (BOOL)enableInputClicksWhenVisible { return YES; }

- (void)dealloc {
    [_backspaceTimer invalidate];
    [_spaceHoldTimer invalidate];
    [_returnHoldTimer invalidate];
}

- (void)setTheme:(QPKeyboardTheme *)theme {
    if (_theme == theme) return;
    _theme = theme;
    _callout.theme = theme;
    [_symbolImageCache removeAllObjects];
    if (!_t9DockButton.hidden) {
        [self updateT9DockButtonVisuals:QPSharedConfig.t9DockLeft];
    }
    [self setNeedsDisplay];
}

- (void)invalidateKeyAtIndex:(NSInteger)idx {
    if (idx == NSNotFound || idx < 0 || idx >= (NSInteger)_keys.count) return;
    [self setNeedsDisplayInRect:CGRectInset(_keys[(NSUInteger)idx].frame, -3.5, -4.5)];
}

- (void)setHighlightedKeyIndex:(NSInteger)nextIdx {
    if (_highlightedIndex == nextIdx) return;
    NSInteger prev = _highlightedIndex;
    _highlightedIndex = nextIdx;
    [self invalidateKeyAtIndex:prev];
    [self invalidateKeyAtIndex:nextIdx];
}

- (void)setT9Layout:(BOOL)t9Layout {
    if (_t9Layout == t9Layout) return;
    _t9Layout = t9Layout;
    if (_page != QPKeyPageNumbers) {
        _page = QPKeyPageLetters;
    }
    [self cancelActiveInteractions];
    [self rebuildKeys];
}

- (BOOL)usesT9Grid {
    return _t9Layout && !_englishMode && (_page == QPKeyPageLetters || _page == QPKeyPageNumbers);
}

- (void)setEnglishMode:(BOOL)englishMode {
    if (_englishMode == englishMode) return;
    _englishMode = englishMode;
    _shiftState = QPShiftLower;
    [self cancelActiveInteractions];
    [self rebuildKeys];
}

- (void)setComposing:(BOOL)composing {
    if (_composing == composing) return;
    _composing = composing;
    [self rebuildKeys];
}

- (void)setShowsGlobeKey:(BOOL)showsGlobeKey {
    if (_showsGlobeKey == showsGlobeKey) return;
    _showsGlobeKey = showsGlobeKey;
    [self cancelActiveInteractions];
    [self rebuildKeys];
}

- (void)setPage:(QPKeyPage)page {
    if (_page == page) return;
    _page = page;
    [self cancelActiveInteractions];
    [self rebuildKeys];
}

- (void)setShiftState:(QPShiftState)shiftState {
    if (_shiftState == shiftState) return;
    _shiftState = shiftState;
    [self rebuildKeys];
}

- (void)setReturnTitle:(NSString *)returnTitle {
    if ([_returnTitle isEqualToString:returnTitle]) return;
    _returnTitle = [returnTitle copy];
    [self rebuildKeys];
}

- (void)setReturnProminent:(BOOL)returnProminent {
    if (_returnProminent == returnProminent) return;
    _returnProminent = returnProminent;
    [self setNeedsDisplay];
}

- (void)onT9DockFlipTap {
    QPSharedConfig.t9DockLeft = !QPSharedConfig.t9DockLeft;
    [self.delegate keyGridPlayFeedback:self isModifier:YES];
    [self cancelActiveInteractions];
    [self rebuildKeys];
}

- (void)updateT9DockButtonVisuals:(BOOL)dockLeft {
    NSString *sym = dockLeft ? @"chevron.right.to.line" : @"chevron.left.to.line";
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16.5
                                                                                      weight:UIFontWeightMedium];
    UIImage *img = [[UIImage systemImageNamed:sym withConfiguration:cfg]
                    imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    [_t9DockButton setImage:img forState:UIControlStateNormal];
    _t9DockButton.tintColor = _theme.systemKeyTextColor;
    _t9DockButton.backgroundColor = _theme.isTextured
                                  ? [_theme.systemKeyColor colorWithAlphaComponent:0.86]
                                  : _theme.systemKeyColor;
    _t9DockButton.layer.borderColor = _theme.keyBorderColor.CGColor;
    _t9DockButton.accessibilityLabel = dockLeft ? @"九宫格停靠右侧" : @"九宫格停靠左侧";
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect fold = _verticalFold;
    BOOL geomChanged = !CGSizeEqualToSize(_lastLayoutSize, self.bounds.size) ||
                       !CGRectEqualToRect(_lastFoldRect, fold);
    if (geomChanged || !_keys.count) {
        BOOL hadKeys = (_keys.count > 0);
        _lastLayoutSize = self.bounds.size;
        _lastFoldRect = fold;
        if (geomChanged && hadKeys) {
            [self cancelActiveInteractions];
        }
        [self rebuildKeys];
    }
}

static QPKeySpec *charKey(NSString *label, NSString *output) {
    QPKeySpec *k = [QPKeySpec new];
    k.kind = QPKeyCharacter;
    k.label = label;
    k.output = output;
    return k;
}

static QPKeySpec *sysKey(QPKeyKind kind, NSString *label, NSString *symbol) {
    QPKeySpec *k = [QPKeySpec new];
    k.kind = kind;
    k.label = label;
    k.symbolName = symbol;
    k.systemStyle = YES;
    return k;
}

static QPKeySpec *t9Key(NSString *number, NSString *label, NSString *output) {
    QPKeySpec *k = [QPKeySpec new];
    k.kind = QPKeyCharacter;
    k.numberBadge = number;
    k.label = label;
    k.output = output;
    k.swipeUpOutput = number;
    k.t9Style = YES;
    return k;
}

- (void)rebuildT9KeysWithWidth:(CGFloat)fullW height:(CGFloat)H {
    _splitGutterMinX = 0.0;
    _splitGutterMaxX = 0.0;
    CGRect foldRect = _verticalFold;
    BOOL foldedWide = !CGRectIsEmpty(foldRect);
    CGFloat W = fullW;
    CGFloat originX = 0.0;
    if (foldedWide) {
        BOOL dockLeft = QPSharedConfig.t9DockLeft;
        CGFloat foldMid = CGRectGetMidX(foldRect);
        CGFloat foldHalf = MAX(18.0, CGRectGetWidth(foldRect) * 0.5 + 8.0);
        CGFloat leftLimit = foldMid - foldHalf;
        CGFloat rightStart = foldMid + foldHalf;
        CGFloat outerPad = 8.0;
        CGFloat availHalf = dockLeft ? leftLimit - outerPad : fullW - outerPad - rightStart;
        W = MIN(availHalf, 442.0);
        originX = dockLeft ? outerPad : (fullW - outerPad - W);

        CGFloat btnW = 48.0, btnH = 44.0;
        CGFloat btnX = dockLeft ? (fullW - outerPad - btnW - 6.0) : (outerPad + 6.0);
        _t9DockButton.frame = CGRectMake(btnX, round((H - btnH) * 0.5), btnW, btnH);
        [self updateT9DockButtonVisuals:dockLeft];
        _t9DockButton.hidden = NO;
    } else {
        _t9DockButton.hidden = YES;
        _t9DockButton.frame = CGRectZero;
        if (fullW >= 560.0) {
            W = MIN(fullW, (H >= 280.0 ? 540.0 : (H >= 230.0 ? 480.0 : 430.0)));
            originX = round((fullW - W) * 0.5);
        }
    }
    CGFloat sidePad = round(W * (4.0 / 393.0) * 2.0) * 0.5;
    if (sidePad < 4.0) sidePad = 4.0;
    CGFloat hGap = round(W * (3.0 / 393.0) * 2.0) * 0.5;
    if (hGap < 3.0) hGap = 3.0;
    CGFloat topPad = H > 195.0 ? 3.0 : 1.5;
    CGFloat bottomPad = H > 195.0 ? 5.5 : 3.0;
    CGFloat vGap = H > 195.0 ? 6.0 : 4.5;
    CGFloat keyH = floor((H - topPad - bottomPad - 3.0 * vGap) / 4.0);
    CGFloat row4H = MAX(34.0, H - topPad - bottomPad - 3.0 * (keyH + vGap));

    CGFloat sideW = round(W * (50.0 / 393.0));
    CGFloat t9W = (W - 2.0 * sidePad - 2.0 * sideW - 4.0 * hGap) / 3.0;
    CGFloat x0 = originX + sidePad;
    CGFloat x1 = x0 + sideW + hGap;
    CGFloat x2 = x1 + t9W + hGap;
    CGFloat x3 = x2 + t9W + hGap;
    CGFloat x4 = originX + W - sidePad - sideW;

    NSMutableArray<QPKeySpec *> *all = [NSMutableArray arrayWithCapacity:20];
    NSMutableArray<NSArray<NSNumber *> *> *rows = [NSMutableArray arrayWithCapacity:4];

    if (_page == QPKeyPageLetters) {
        NSArray<NSArray *> *specRows = @[
            @[
                sysKey(QPKeyApostrophe, @"分词", nil),
                ({
                    QPKeySpec *s1 = [QPKeySpec new];
                    s1.kind = QPKeyPageSwitch;
                    s1.targetPage = QPKeyPageSymbols;
                    s1.numberBadge = @"1";
                    s1.label = @"符号";
                    s1.output = @"1";
                    s1.swipeUpOutput = @"1";
                    s1.t9Style = YES;
                    s1;
                }),
                t9Key(@"2", @"ABC", @"2"),
                t9Key(@"3", @"DEF", @"3"),
                sysKey(QPKeyBackspace, @"⌫", @"delete.left")
            ],
            @[
                ({ QPKeySpec *p = charKey(@"，", @"，"); p.systemStyle = YES; p; }),
                t9Key(@"4", @"GHI", @"4"),
                t9Key(@"5", @"JKL", @"5"),
                t9Key(@"6", @"MNO", @"6"),
                ({ QPKeySpec *p = charKey(@"？", @"？"); p.systemStyle = YES; p; })
            ],
            @[
                ({ QPKeySpec *p = charKey(@"。", @"。"); p.systemStyle = YES; p; }),
                t9Key(@"7", @"PQRS", @"7"),
                t9Key(@"8", @"TUV", @"8"),
                t9Key(@"9", @"WXYZ", @"9"),
                ({ QPKeySpec *p = charKey(@"！", @"！"); p.systemStyle = YES; p; })
            ]
        ];
        const CGFloat xs[5] = {x0, x1, x2, x3, x4};
        const CGFloat ws[5] = {sideW, t9W, t9W, t9W, sideW};
        for (NSUInteger r = 0; r < 3; ++r) {
            CGFloat yr = topPad + r * (keyH + vGap);
            NSMutableArray<NSNumber *> *rIdx = [NSMutableArray arrayWithCapacity:5];
            NSArray<QPKeySpec *> *rkList = specRows[r];
            for (NSUInteger c = 0; c < 5; ++c) {
                QPKeySpec *k = rkList[c];
                k.frame = CGRectMake(xs[c], yr, ws[c], keyH);
                [rIdx addObject:@(all.count)];
                [all addObject:k];
            }
            [rows addObject:rIdx];
        }

        // Row 4: 123 | [🌐] | 选词 / 空格 | 中/英 | 确认
        CGFloat y3 = topPad + 3.0 * (keyH + vGap);
        NSMutableArray<NSNumber *> *row3 = [NSMutableArray arrayWithCapacity:5];
        CGFloat modeW = _showsGlobeKey ? round(W * 0.122) : round(W * (57.0 / 393.0));
        CGFloat globeW = _showsGlobeKey ? round(W * 0.108) : 0.0;
        CGFloat langW = round(W * (57.0 / 393.0));
        CGFloat retW = round(W * (86.0 / 393.0));

        QPKeySpec *pageKey = sysKey(QPKeyPageSwitch, @"123", nil);
        pageKey.targetPage = QPKeyPageNumbers;
        CGFloat curX = originX + sidePad;
        pageKey.frame = CGRectMake(curX, y3, modeW, row4H);
        [row3 addObject:@(all.count)];
        [all addObject:pageKey];
        curX += modeW + hGap;

        if (_showsGlobeKey) {
            QPKeySpec *globe = sysKey(QPKeyGlobe, @"🌐", @"globe");
            globe.frame = CGRectMake(curX, y3, globeW, row4H);
            _globeButton.hidden = NO;
            _globeButton.frame = globe.frame;
            [row3 addObject:@(all.count)];
            [all addObject:globe];
            curX += globeW + hGap;
        } else {
            _globeButton.hidden = YES;
            _globeButton.frame = CGRectZero;
        }

        CGFloat rightEdge = originX + W;
        CGFloat rightUsed = langW + hGap + retW + sidePad;
        CGFloat spaceW = MAX(60.0, rightEdge - curX - rightUsed - hGap);
        QPKeySpec *spaceKey = [QPKeySpec new];
        spaceKey.kind = QPKeySpace;
        spaceKey.label = _composing ? @"选词" : @"空格";
        spaceKey.output = @" ";
        spaceKey.frame = CGRectMake(curX, y3, spaceW, row4H);
        [row3 addObject:@(all.count)];
        [all addObject:spaceKey];
        curX += spaceW + hGap;

        QPKeySpec *langKey = sysKey(QPKeyLanguage, @"中/英", nil);
        langKey.frame = CGRectMake(curX, y3, langW, row4H);
        [row3 addObject:@(all.count)];
        [all addObject:langKey];
        curX += langW + hGap;

        NSString *rTitle = _composing ? @"确认" : (_returnTitle.length ? _returnTitle : @"换行");
        QPKeySpec *retKey = sysKey(QPKeyReturn, rTitle, nil);
        retKey.frame = CGRectMake(curX, y3, rightEdge - sidePad - curX, row4H);
        [row3 addObject:@(all.count)];
        [all addObject:retKey];
        [rows addObject:row3];
    } else {
        // T9 3x4 Large-Key Numeric Pad (QPKeyPageNumbers)
        NSArray<NSArray *> *numRows = @[
            @[
                ({ QPKeySpec *p = charKey(@"+", @"+"); p.systemStyle = YES; p; }),
                ({ QPKeySpec *d = charKey(@"1", @"1"); d.t9Style = YES; d; }),
                ({ QPKeySpec *d = charKey(@"2", @"2"); d.t9Style = YES; d; }),
                ({ QPKeySpec *d = charKey(@"3", @"3"); d.t9Style = YES; d; }),
                sysKey(QPKeyBackspace, @"⌫", @"delete.left")
            ],
            @[
                ({ QPKeySpec *p = charKey(@"-", @"-"); p.systemStyle = YES; p; }),
                ({ QPKeySpec *d = charKey(@"4", @"4"); d.t9Style = YES; d; }),
                ({ QPKeySpec *d = charKey(@"5", @"5"); d.t9Style = YES; d; }),
                ({ QPKeySpec *d = charKey(@"6", @"6"); d.t9Style = YES; d; }),
                ({ QPKeySpec *p = charKey(@".", @"."); p.systemStyle = YES; p; })
            ],
            @[
                ({ QPKeySpec *p = charKey(@"：", @"："); p.systemStyle = YES; p; }),
                ({ QPKeySpec *d = charKey(@"7", @"7"); d.t9Style = YES; d; }),
                ({ QPKeySpec *d = charKey(@"8", @"8"); d.t9Style = YES; d; }),
                ({ QPKeySpec *d = charKey(@"9", @"9"); d.t9Style = YES; d; }),
                ({ QPKeySpec *p = charKey(@"@", @"@"); p.systemStyle = YES; p; })
            ]
        ];
        const CGFloat xs[5] = {x0, x1, x2, x3, x4};
        const CGFloat ws[5] = {sideW, t9W, t9W, t9W, sideW};
        for (NSUInteger r = 0; r < 3; ++r) {
            CGFloat yr = topPad + r * (keyH + vGap);
            NSMutableArray<NSNumber *> *rIdx = [NSMutableArray arrayWithCapacity:5];
            NSArray<QPKeySpec *> *rkList = numRows[r];
            for (NSUInteger c = 0; c < 5; ++c) {
                QPKeySpec *k = rkList[c];
                k.frame = CGRectMake(xs[c], yr, ws[c], keyH);
                [rIdx addObject:@(all.count)];
                [all addObject:k];
            }
            [rows addObject:rIdx];
        }

        CGFloat y3 = topPad + 3.0 * (keyH + vGap);
        NSMutableArray<NSNumber *> *row3 = [NSMutableArray arrayWithCapacity:6];
        CGFloat modeW = _showsGlobeKey ? round(W * 0.122) : round(W * (57.0 / 393.0));
        CGFloat globeW = _showsGlobeKey ? round(W * 0.108) : 0.0;
        CGFloat backW = round(W * (57.0 / 393.0));
        CGFloat retW = round(W * (86.0 / 393.0));

        QPKeySpec *symKey = sysKey(QPKeyPageSwitch, @"符号", nil);
        symKey.targetPage = QPKeyPageSymbols;
        CGFloat curX = originX + sidePad;
        symKey.frame = CGRectMake(curX, y3, modeW, row4H);
        [row3 addObject:@(all.count)];
        [all addObject:symKey];
        curX += modeW + hGap;

        if (_showsGlobeKey) {
            QPKeySpec *globe = sysKey(QPKeyGlobe, @"🌐", @"globe");
            globe.frame = CGRectMake(curX, y3, globeW, row4H);
            _globeButton.hidden = NO;
            _globeButton.frame = globe.frame;
            [row3 addObject:@(all.count)];
            [all addObject:globe];
            curX += globeW + hGap;
        } else {
            _globeButton.hidden = YES;
            _globeButton.frame = CGRectZero;
        }

        CGFloat rightEdge = originX + W;
        CGFloat rightUsed = backW + hGap + retW + sidePad;
        CGFloat centerAvail = MAX(80.0, rightEdge - curX - rightUsed - hGap);
        CGFloat commaW = round(centerAvail * 0.30);
        QPKeySpec *commaKey = charKey(@"，", @"，");
        commaKey.systemStyle = YES;
        commaKey.frame = CGRectMake(curX, y3, commaW, row4H);
        [row3 addObject:@(all.count)];
        [all addObject:commaKey];
        curX += commaW + hGap;

        CGFloat zeroW = MAX(44.0, centerAvail - commaW - hGap);
        QPKeySpec *zeroKey = charKey(@"0", @"0");
        zeroKey.t9Style = YES;
        zeroKey.frame = CGRectMake(curX, y3, zeroW, row4H);
        [row3 addObject:@(all.count)];
        [all addObject:zeroKey];
        curX += zeroW + hGap;

        QPKeySpec *pyKey = sysKey(QPKeyPageSwitch, @"拼音", nil);
        pyKey.targetPage = QPKeyPageLetters;
        pyKey.frame = CGRectMake(curX, y3, backW, row4H);
        [row3 addObject:@(all.count)];
        [all addObject:pyKey];
        curX += backW + hGap;

        NSString *rTitle = _returnTitle.length ? _returnTitle : @"换行";
        QPKeySpec *retKey = sysKey(QPKeyReturn, rTitle, nil);
        retKey.frame = CGRectMake(curX, y3, rightEdge - sidePad - curX, row4H);
        [row3 addObject:@(all.count)];
        [all addObject:retKey];
        [rows addObject:row3];
    }

    _keys = all;
    _rowIndices = rows;
    _cachedAccessibilityElements = nil;
    [self setNeedsDisplay];
}

- (void)rebuildSplit26KeysWithWidth:(CGFloat)W
                             height:(CGFloat)H
                           foldRect:(CGRect)foldRect
                                 r1:(NSArray<NSString *> *)r1
                                 r2:(NSArray<NSString *> *)r2
                                 r3:(NSArray<NSString *> *)r3
                       upperDisplay:(BOOL)upperDisplay
                        upperOutput:(BOOL)upperOutput {
    CGFloat sidePad = 10.0;
    CGFloat hGap = 7.0;
    CGFloat topPad = 0.0;
    CGFloat bottomPad = 8.5;
    CGFloat vGap = 8.5;
    CGFloat keyH = floor((H - topPad - bottomPad - 3.0 * vGap) / 4.0);
    CGFloat row4H = MAX(34.0, H - topPad - bottomPad - 3.0 * (keyH + vGap));

    // Keep the two thumb groups at the edges, even when the crease is off-center.
    CGFloat available = MIN(CGRectGetMinX(foldRect), W - CGRectGetMaxX(foldRect)) - sidePad - 8.0;
    CGFloat unitW = MIN(MAX(44.0, floor(keyH * 1.2)), (available - 4.0 * hGap) / 5.0);
    CGFloat groupW = 5.0 * unitW + 4.0 * hGap;
    CGFloat leftMinX = sidePad;
    CGFloat leftMaxX = leftMinX + groupW;
    CGFloat rightMaxX = W - sidePad;
    CGFloat rightMinX = rightMaxX - groupW;
    _splitGutterMinX = leftMaxX;
    _splitGutterMaxX = rightMinX;

    NSMutableArray<QPKeySpec *> *all = [NSMutableArray arrayWithCapacity:34];
    NSMutableArray<NSArray<NSNumber *> *> *rows = [NSMutableArray arrayWithCapacity:4];

    // Row 1: 5 keys Left (Q W E R T) | fold gutter | 5 keys Right (Y U I O P)
    NSArray<NSString *> *topDigits = @[@"1",@"2",@"3",@"4",@"5",@"6",@"7",@"8",@"9",@"0"];
    CGFloat y0 = topPad;
    NSMutableArray<NSNumber *> *row0 = [NSMutableArray arrayWithCapacity:r1.count];
    for (NSUInteger i = 0; i < r1.count; ++i) {
        NSString *ch = r1[i];
        NSString *disp = (_page == QPKeyPageLetters && upperDisplay) ? ch.uppercaseString : ch;
        NSString *out = (_page == QPKeyPageLetters && upperOutput) ? ch.uppercaseString : ch;
        QPKeySpec *k = charKey(disp, out);
        if (_page == QPKeyPageLetters && i < topDigits.count) {
            k.swipeUpOutput = topDigits[i];
        }
        if (i < 5) {
            k.frame = CGRectMake(leftMinX + i * (unitW + hGap), y0, unitW, keyH);
        } else {
            NSUInteger ri = i - 5;
            k.frame = CGRectMake(rightMinX + ri * (unitW + hGap), y0, unitW, keyH);
        }
        [row0 addObject:@(all.count)];
        [all addObject:k];
    }
    [rows addObject:row0];

    // Row 2: 5 keys Left (A S D F G) | fold gutter | 4 or 5 keys Right (H J K L / symbols)
    CGFloat y1 = y0 + keyH + vGap;
    NSMutableArray<NSNumber *> *row1 = [NSMutableArray arrayWithCapacity:r2.count];
    NSUInteger r2LeftCount = MIN(5u, r2.count);
    NSUInteger r2RightCount = r2.count - r2LeftCount;
    CGFloat r2RightW = (r2RightCount == 4u)
                     ? (4.0 * unitW + 3.0 * hGap)
                     : groupW;
    CGFloat r2RightStartX = rightMinX + (groupW - r2RightW) * 0.5;
    for (NSUInteger i = 0; i < r2.count; ++i) {
        NSString *ch = r2[i];
        NSString *disp = (_page == QPKeyPageLetters && upperDisplay) ? ch.uppercaseString : ch;
        NSString *out = (_page == QPKeyPageLetters && upperOutput) ? ch.uppercaseString : ch;
        QPKeySpec *k = charKey(disp, out);
        if (i < r2LeftCount) {
            k.frame = CGRectMake(leftMinX + i * (unitW + hGap), y1, unitW, keyH);
        } else {
            NSUInteger ri = i - r2LeftCount;
            CGFloat kw = (r2RightCount == 4u) ? unitW : ((groupW - (r2RightCount - 1u) * hGap) / r2RightCount);
            k.frame = CGRectMake(r2RightStartX + ri * (kw + hGap), y1, kw, keyH);
        }
        [row1 addObject:@(all.count)];
        [all addObject:k];
    }
    [rows addObject:row1];

    // Row 3: [LeftMod + Z X C V] | fold gutter | [B N M + Backspace]
    CGFloat y2 = y1 + keyH + vGap;
    NSMutableArray<NSNumber *> *row2 = [NSMutableArray arrayWithCapacity:r3.count + 2];
    CGFloat modW = unitW;
    QPKeySpec *leftMod = nil;
    if (_page == QPKeyPageLetters) {
        if (!_englishMode && _composing) {
            leftMod = sysKey(QPKeyApostrophe, @"分词", nil);
        } else {
            NSString *sym = _shiftState == QPShiftCaps ? @"capslock.fill"
                          : (_shiftState == QPShiftOnce ? @"shift.fill" : @"shift");
            leftMod = sysKey(QPKeyShift, @"⇧", sym);
        }
    } else if (_page == QPKeyPageNumbers) {
        leftMod = sysKey(QPKeyPageSwitch, @"#+=", nil);
        leftMod.targetPage = QPKeyPageSymbols;
    } else {
        leftMod = sysKey(QPKeyPageSwitch, @"123", nil);
        leftMod.targetPage = QPKeyPageNumbers;
    }
    leftMod.frame = CGRectMake(leftMinX, y2, modW, keyH);
    [row2 addObject:@(all.count)];
    [all addObject:leftMod];

    NSUInteger r3LeftCount = (_page == QPKeyPageLetters) ? 4u : ((r3.count + 1u) / 2u);
    NSUInteger r3RightCount = r3.count - r3LeftCount;
    CGFloat leftInnerStart = leftMinX + modW + hGap;
    CGFloat leftInnerAvail = MAX(80.0, leftMaxX - leftInnerStart);
    CGFloat leftKeyW = (leftInnerAvail - (r3LeftCount - 1u) * hGap) / (CGFloat)r3LeftCount;
    for (NSUInteger i = 0; i < r3LeftCount; ++i) {
        NSString *ch = r3[i];
        NSString *disp = (_page == QPKeyPageLetters && upperDisplay) ? ch.uppercaseString : ch;
        NSString *out = (_page == QPKeyPageLetters && upperOutput) ? ch.uppercaseString : ch;
        QPKeySpec *k = charKey(disp, out);
        k.frame = CGRectMake(leftInnerStart + i * (leftKeyW + hGap), y2, leftKeyW, keyH);
        [row2 addObject:@(all.count)];
        [all addObject:k];
    }

    CGFloat stagger = (_page == QPKeyPageLetters) ? (unitW + hGap) * 0.5 : 0.0;
    CGFloat rightModW = unitW + stagger;
    CGFloat rightInnerStart = rightMinX + stagger;
    CGFloat rightInnerEnd = rightMaxX - rightModW - hGap;
    CGFloat rightInnerAvail = MAX(80.0, rightInnerEnd - rightInnerStart);
    CGFloat rightKeyW = (rightInnerAvail - (r3RightCount - 1u) * hGap) / (CGFloat)MAX(1u, r3RightCount);
    for (NSUInteger ri = 0; ri < r3RightCount; ++ri) {
        NSString *ch = r3[r3LeftCount + ri];
        NSString *disp = (_page == QPKeyPageLetters && upperDisplay) ? ch.uppercaseString : ch;
        NSString *out = (_page == QPKeyPageLetters && upperOutput) ? ch.uppercaseString : ch;
        QPKeySpec *k = charKey(disp, out);
        k.frame = CGRectMake(rightInnerStart + ri * (rightKeyW + hGap), y2, rightKeyW, keyH);
        [row2 addObject:@(all.count)];
        [all addObject:k];
    }

    QPKeySpec *delKey = sysKey(QPKeyBackspace, @"⌫", @"delete.left");
    delKey.frame = CGRectMake(rightMaxX - rightModW, y2, rightModW, keyH);
    [row2 addObject:@(all.count)];
    [all addObject:delKey];
    [rows addObject:row2];

    // Row 4: Dual Thumb Spacebars — Left: [123] ([🌐]) [空格/选词] | fold gutter | Right: [空格/选词] [中/英] [确认]
    CGFloat y3 = y2 + keyH + vGap;
    NSMutableArray<NSNumber *> *row3 = [NSMutableArray arrayWithCapacity:6];
    CGFloat modeW = round(unitW * 1.05);
    CGFloat globeW = _showsGlobeKey ? round(unitW * 0.95) : 0.0;
    QPKeySpec *pageKey = nil;
    if (_page == QPKeyPageLetters) {
        pageKey = sysKey(QPKeyPageSwitch, @"123", nil);
        pageKey.targetPage = QPKeyPageNumbers;
    } else {
        pageKey = sysKey(QPKeyPageSwitch, _englishMode ? @"ABC" : @"拼音", nil);
        pageKey.targetPage = QPKeyPageLetters;
    }
    CGFloat curL = leftMinX;
    pageKey.frame = CGRectMake(curL, y3, modeW, row4H);
    [row3 addObject:@(all.count)];
    [all addObject:pageKey];
    curL += modeW + hGap;

    if (_showsGlobeKey) {
        QPKeySpec *globe = sysKey(QPKeyGlobe, @"🌐", @"globe");
        globe.frame = CGRectMake(curL, y3, globeW, row4H);
        _globeButton.hidden = NO;
        _globeButton.frame = globe.frame;
        [row3 addObject:@(all.count)];
        [all addObject:globe];
        curL += globeW + hGap;
    } else {
        _globeButton.hidden = YES;
        _globeButton.frame = CGRectZero;
    }

    NSString *spaceTitle = _englishMode ? @"space" : (_composing ? @"选词" : @"空格");
    QPKeySpec *leftSpace = [QPKeySpec new];
    leftSpace.kind = QPKeySpace;
    leftSpace.label = spaceTitle;
    leftSpace.output = @" ";
    leftSpace.frame = CGRectMake(curL, y3, MAX(60.0, leftMaxX - curL), row4H);
    [row3 addObject:@(all.count)];
    [all addObject:leftSpace];

    CGFloat langW = round(unitW * 1.02);
    CGFloat retW = round(unitW * 1.56);
    CGFloat rightSpaceW = MAX(60.0, groupW - langW - retW - 2.0 * hGap);
    CGFloat curR = rightMinX;

    QPKeySpec *rightSpace = [QPKeySpec new];
    rightSpace.kind = QPKeySpace;
    rightSpace.label = spaceTitle;
    rightSpace.output = @" ";
    rightSpace.frame = CGRectMake(curR, y3, rightSpaceW, row4H);
    [row3 addObject:@(all.count)];
    [all addObject:rightSpace];
    curR += rightSpaceW + hGap;

    QPKeySpec *langKey = sysKey(QPKeyLanguage, @"中/英", nil);
    langKey.frame = CGRectMake(curR, y3, langW, row4H);
    [row3 addObject:@(all.count)];
    [all addObject:langKey];
    curR += langW + hGap;

    NSString *rTitle = (!_englishMode && _composing) ? @"确认" : (_returnTitle.length ? _returnTitle : @"换行");
    QPKeySpec *retKey = sysKey(QPKeyReturn, rTitle, nil);
    retKey.frame = CGRectMake(curR, y3, MAX(50.0, rightMaxX - curR), row4H);
    [row3 addObject:@(all.count)];
    [all addObject:retKey];
    [rows addObject:row3];

    _keys = all;
    _rowIndices = rows;
    _cachedAccessibilityElements = nil;
    [self setNeedsDisplay];
}

- (void)rebuildKeys {
    _horizontalKeyInset = 0.0;
    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    if (W < 40 || H < 40) return;

    if ([self usesT9Grid]) {
        [self rebuildT9KeysWithWidth:W height:H];
        return;
    }
    _t9DockButton.hidden = YES;
    _t9DockButton.frame = CGRectZero;
    _splitGutterMinX = 0.0;
    _splitGutterMaxX = 0.0;

    BOOL upperDisplay = !_englishMode || (_shiftState != QPShiftLower);
    BOOL upperOutput = (_shiftState != QPShiftLower);

    NSArray<NSString *> *r1, *r2, *r3;
    if (_page == QPKeyPageLetters) {
        r1 = @[@"q",@"w",@"e",@"r",@"t",@"y",@"u",@"i",@"o",@"p"];
        r2 = @[@"a",@"s",@"d",@"f",@"g",@"h",@"j",@"k",@"l"];
        r3 = @[@"z",@"x",@"c",@"v",@"b",@"n",@"m"];
    } else if (_page == QPKeyPageNumbers) {
        r1 = @[@"1",@"2",@"3",@"4",@"5",@"6",@"7",@"8",@"9",@"0"];
        r2 = _englishMode ? @[@"-",@"/",@":",@";",@"(",@")",@"$",@"&",@"@",@"\""]
                          : @[@"-",@"/",@"：",@"；",@"（",@"）",@"¥",@"@",@"“",@"”"];
        r3 = _englishMode ? @[@".",@",",@"?",@"!",@"'"]
                          : @[@"。",@"，",@"、",@"？",@"！",@"."];
    } else {
        r1 = _englishMode ? @[@"[",@"]",@"{",@"}",@"#",@"%",@"^",@"*",@"+",@"="]
                          : @[@"【",@"】",@"｛",@"｝",@"#",@"%",@"^",@"*",@"+",@"="];
        r2 = _englishMode ? @[@"_",@"\\",@"|",@"~",@"<",@">",@"€",@"£",@"¥",@"•"]
                          : @[@"_",@"—",@"\\",@"|",@"～",@"《",@"》",@"$",@"&",@"·"];
        r3 = _englishMode ? @[@".",@",",@"?",@"!",@"'"]
                          : @[@"…",@"，",@"、",@"？",@"！",@"'"];
    }

    CGRect foldRect = _verticalFold;
    if (!CGRectIsEmpty(foldRect)) {
        [self rebuildSplit26KeysWithWidth:W
                                   height:H
                                 foldRect:foldRect
                                       r1:r1
                                       r2:r2
                                       r3:r3
                             upperDisplay:upperDisplay
                              upperOutput:upperOutput];
        return;
    }

    BOOL isPadWide = (W >= 600.0 && H >= 230.0);
    CGFloat sidePad = isPadWide ? round(MIN(16.0, W * 0.014) * 2.0) * 0.5
                                : round(W * 0.014 * 2.0) * 0.5;
    if (sidePad < 5.0) sidePad = 5.0;
    CGFloat hGap = isPadWide ? 7.5 + MIN(1.5, MAX(0.0, (W - 834.0) / 132.0))
                             : round(W * 0.0122 * 2.0) * 0.5;
    if (hGap < 4.5) hGap = 4.5;
    CGFloat topPad = 0.0;
    CGFloat bottomPad = isPadWide ? 10.5 : (H > 195.0 ? 11.5 : 5.0);
    CGFloat vGap = isPadWide ? ((H >= 280.0) ? 11.0 : 9.5) : (H > 195.0 ? 10.5 : 7.0);
    CGFloat keyH = floor((H - topPad - bottomPad - 3.0 * vGap) / 4.0);
    CGFloat row4H = MAX(34.0, H - topPad - bottomPad - 3.0 * (keyH + vGap));
    if (isPadWide) {
        CGFloat maxKeyW = MIN(92.0, round(keyH * 1.4));
        sidePad = MAX(sidePad, (W - 10.0 * maxKeyW - 9.0 * hGap) * 0.5);
        _horizontalKeyInset = sidePad;
    }
    CGFloat unitW = (W - 2.0 * sidePad - 9.0 * hGap) / 10.0;

    NSMutableArray<QPKeySpec *> *all = [NSMutableArray arrayWithCapacity:32];
    NSMutableArray<NSArray<NSNumber *> *> *rows = [NSMutableArray arrayWithCapacity:4];

    // Row 1 (10 equal keys; on Letters page Q-P carry swipe-up digits 1-9, 0)
    NSArray<NSString *> *topDigits = @[@"1",@"2",@"3",@"4",@"5",@"6",@"7",@"8",@"9",@"0"];
    CGFloat y0 = topPad;
    NSMutableArray<NSNumber *> *row0 = [NSMutableArray arrayWithCapacity:10];
    for (NSUInteger i = 0; i < r1.count; ++i) {
        NSString *ch = r1[i];
        NSString *disp = (_page == QPKeyPageLetters && upperDisplay) ? ch.uppercaseString : ch;
        NSString *out = (_page == QPKeyPageLetters && upperOutput) ? ch.uppercaseString : ch;
        QPKeySpec *k = charKey(disp, out);
        if (_page == QPKeyPageLetters && i < topDigits.count) {
            k.swipeUpOutput = topDigits[i];
        }
        k.frame = CGRectMake(sidePad + i * (unitW + hGap), y0, unitW, keyH);
        [row0 addObject:@(all.count)];
        [all addObject:k];
    }
    [rows addObject:row0];

    // Row 2 (9 centered keys on Letters page, 10 equal keys on Numbers/Symbols)
    CGFloat y1 = y0 + keyH + vGap;
    NSMutableArray<NSNumber *> *row1 = [NSMutableArray arrayWithCapacity:r2.count];
    CGFloat r2Gap = (_page == QPKeyPageLetters) ? (hGap + 0.25) : hGap;
    CGFloat r2TotalW = r2.count * unitW + (r2.count - 1) * r2Gap;
    CGFloat r2StartX = (W - r2TotalW) * 0.5;
    for (NSUInteger i = 0; i < r2.count; ++i) {
        NSString *ch = r2[i];
        NSString *disp = (_page == QPKeyPageLetters && upperDisplay) ? ch.uppercaseString : ch;
        NSString *out = (_page == QPKeyPageLetters && upperOutput) ? ch.uppercaseString : ch;
        QPKeySpec *k = charKey(disp, out);
        k.frame = CGRectMake(r2StartX + i * (unitW + r2Gap), y1, unitW, keyH);
        [row1 addObject:@(all.count)];
        [all addObject:k];
    }
    [rows addObject:row1];

    // Row 3: Left modifier (0.1231*W = 48.4pt @393) + center keys + Backspace (0.1231*W)
    CGFloat y2 = y1 + keyH + vGap;
    NSMutableArray<NSNumber *> *row2 = [NSMutableArray arrayWithCapacity:r3.count + 2];
    CGFloat modW = isPadWide ? MIN(116.0, round(unitW * 1.35)) : round(W * 0.1231);

    QPKeySpec *leftMod = nil;
    if (_page == QPKeyPageLetters) {
        if (!_englishMode && _composing) {
            leftMod = sysKey(QPKeyApostrophe, @"分词", nil);
        } else {
            NSString *sym = _shiftState == QPShiftCaps ? @"capslock.fill"
                          : (_shiftState == QPShiftOnce ? @"shift.fill" : @"shift");
            leftMod = sysKey(QPKeyShift, @"⇧", sym);
        }
    } else if (_page == QPKeyPageNumbers) {
        leftMod = sysKey(QPKeyPageSwitch, @"#+=", nil);
        leftMod.targetPage = QPKeyPageSymbols;
    } else {
        leftMod = sysKey(QPKeyPageSwitch, @"123", nil);
        leftMod.targetPage = QPKeyPageNumbers;
    }
    leftMod.frame = CGRectMake(sidePad, y2, modW, keyH);
    [row2 addObject:@(all.count)];
    [all addObject:leftMod];

    if (_page == QPKeyPageLetters) {
        CGFloat r3Gap = isPadWide ? hGap : hGap + 0.5;
        CGFloat r3KeyW = isPadWide ? unitW : unitW + 0.3;
        CGFloat r3TotalW = r3.count * r3KeyW + (r3.count - 1) * r3Gap;
        CGFloat r3StartX = (W - r3TotalW) * 0.5;
        for (NSUInteger i = 0; i < r3.count; ++i) {
            NSString *ch = r3[i];
            NSString *disp = upperDisplay ? ch.uppercaseString : ch;
            NSString *out = upperOutput ? ch.uppercaseString : ch;
            QPKeySpec *k = charKey(disp, out);
            k.frame = CGRectMake(r3StartX + i * (r3KeyW + r3Gap), y2, r3KeyW, keyH);
            [row2 addObject:@(all.count)];
            [all addObject:k];
        }
    } else {
        CGFloat innerGap = 7.0;
        CGFloat availCenter = W - 2.0 * sidePad - 2.0 * modW - 2.0 * innerGap;
        CGFloat puncW = (availCenter - (r3.count - 1) * hGap) / r3.count;
        CGFloat startX = sidePad + modW + innerGap;
        for (NSUInteger i = 0; i < r3.count; ++i) {
            NSString *ch = r3[i];
            QPKeySpec *k = charKey(ch, ch);
            k.frame = CGRectMake(startX + i * (puncW + hGap), y2, puncW, keyH);
            [row2 addObject:@(all.count)];
            [all addObject:k];
        }
    }

    QPKeySpec *delKey = sysKey(QPKeyBackspace, @"⌫", @"delete.left");
    delKey.frame = CGRectMake(W - sidePad - modW, y2, modW, keyH);
    [row2 addObject:@(all.count)];
    [all addObject:delKey];
    [rows addObject:row2];

    // Row 4: Clean adaptive layout — when showsGlobeKey is NO (Face ID iPhones with system bottom-left Globe),
    // '123' aligns cleanly with Row 3's left modifier and Spacebar gains +45pt width to prevent mistouches.
    CGFloat y3 = y2 + keyH + vGap;
    NSMutableArray<NSNumber *> *row3 = [NSMutableArray arrayWithCapacity:5];
    CGFloat r4Gap = isPadWide ? hGap : round(W * 0.0137 * 2.0) * 0.5;
    CGFloat modeW = _showsGlobeKey
                  ? (isPadWide ? MIN(104.0, round(W * 0.096)) : round(W * 0.1140))
                  : modW;
    CGFloat globeW = _showsGlobeKey
                   ? (isPadWide ? MIN(96.0, round(W * 0.088)) : round(W * 0.1120))
                   : 0.0;
    CGFloat langW = isPadWide ? MIN(118.0, round(W * 0.108)) : round(W * 0.1340);
    CGFloat retW = isPadWide ? MIN(184.0, round(W * 0.172)) : round(W * 0.2270);

    QPKeySpec *pageKey = nil;
    if (_page == QPKeyPageLetters) {
        pageKey = sysKey(QPKeyPageSwitch, @"123", nil);
        pageKey.targetPage = QPKeyPageNumbers;
    } else {
        pageKey = sysKey(QPKeyPageSwitch, _englishMode ? @"ABC" : @"拼音", nil);
        pageKey.targetPage = QPKeyPageLetters;
    }
    CGFloat curX = sidePad;
    pageKey.frame = CGRectMake(curX, y3, modeW, row4H);
    [row3 addObject:@(all.count)];
    [all addObject:pageKey];
    curX += modeW + r4Gap;

    if (_showsGlobeKey) {
        QPKeySpec *globe = sysKey(QPKeyGlobe, @"🌐", @"globe");
        globe.frame = CGRectMake(curX, y3, globeW, row4H);
        _globeButton.hidden = NO;
        _globeButton.frame = globe.frame;
        [row3 addObject:@(all.count)];
        [all addObject:globe];
        curX += globeW + r4Gap;
    } else {
        _globeButton.hidden = YES;
        _globeButton.frame = CGRectZero;
    }

    CGFloat rightUsed = langW + r4Gap + retW + sidePad;
    CGFloat spaceW = MAX(60.0, W - curX - rightUsed - r4Gap);
    NSString *spaceTitle = _englishMode ? @"space" : (_composing ? @"选词" : @"空格");
    QPKeySpec *spaceKey = [QPKeySpec new];
    spaceKey.kind = QPKeySpace;
    spaceKey.label = spaceTitle;
    spaceKey.output = @" ";
    spaceKey.frame = CGRectMake(curX, y3, spaceW, row4H);
    [row3 addObject:@(all.count)];
    [all addObject:spaceKey];
    curX += spaceW + r4Gap;

    QPKeySpec *langKey = sysKey(QPKeyLanguage, @"中/英", nil);
    langKey.frame = CGRectMake(curX, y3, langW, row4H);
    [row3 addObject:@(all.count)];
    [all addObject:langKey];
    curX += langW + r4Gap;

    NSString *rTitle = (!_englishMode && _composing) ? @"确认" : (_returnTitle.length ? _returnTitle : @"换行");
    QPKeySpec *retKey = sysKey(QPKeyReturn, rTitle, nil);
    retKey.frame = CGRectMake(curX, y3, W - sidePad - curX, row4H);
    [row3 addObject:@(all.count)];
    [all addObject:retKey];
    [rows addObject:row3];

    _keys = all;
    _rowIndices = rows;
    _cachedAccessibilityElements = nil;
    [self setNeedsDisplay];
}

- (BOOL)isAccessibilityElement { return NO; }

- (NSArray *)accessibilityElements {
    if (_cachedAccessibilityElements) return _cachedAccessibilityElements;
    NSMutableArray<UIAccessibilityElement *> *els = [NSMutableArray arrayWithCapacity:_keys.count];
    NSUInteger spaceSeen = 0;
    for (QPKeySpec *k in _keys) {
        if (k.kind == QPKeyGlobe) continue;
        UIAccessibilityElement *el = [[UIAccessibilityElement alloc] initWithAccessibilityContainer:self];
        el.accessibilityFrameInContainerSpace = k.frame;
        el.accessibilityTraits = UIAccessibilityTraitKeyboardKey;
        switch (k.kind) {
            case QPKeyCharacter:
                if (k.t9Style && k.numberBadge.length) {
                    el.accessibilityLabel = [NSString stringWithFormat:@"%@ %@", k.numberBadge, k.label];
                    el.accessibilityIdentifier = [NSString stringWithFormat:@"key_t9_%@", k.numberBadge];
                } else {
                    el.accessibilityLabel = k.label;
                    el.accessibilityIdentifier = [NSString stringWithFormat:@"key_%@", k.output];
                }
                break;
            case QPKeyShift:
                el.accessibilityLabel = @"Shift";
                el.accessibilityIdentifier = @"key_shift";
                break;
            case QPKeyApostrophe:
                el.accessibilityLabel = @"分词";
                el.accessibilityIdentifier = @"key_apostrophe";
                break;
            case QPKeyBackspace:
                el.accessibilityLabel = @"删除";
                el.accessibilityIdentifier = @"key_backspace";
                break;
            case QPKeyPageSwitch:
                if (k.t9Style && k.numberBadge.length) {
                    el.accessibilityLabel = [NSString stringWithFormat:@"%@ %@", k.numberBadge, k.label];
                    el.accessibilityIdentifier = [NSString stringWithFormat:@"key_t9_%@", k.numberBadge];
                } else {
                    el.accessibilityLabel = k.label;
                    el.accessibilityIdentifier = [NSString stringWithFormat:@"key_page_%@", k.label];
                }
                break;
            case QPKeySpace:
                el.accessibilityLabel = k.label;
                el.accessibilityIdentifier = (spaceSeen == 0) ? @"key_space" : @"key_space_right";
                spaceSeen++;
                break;
            case QPKeyLanguage:
                el.accessibilityLabel = @"中英切换";
                el.accessibilityIdentifier = @"key_lang";
                break;
            case QPKeyReturn:
                el.accessibilityLabel = k.label;
                el.accessibilityIdentifier = @"key_return";
                break;
            case QPKeyGlobe:
                break;
        }
        [els addObject:el];
    }
    if (!_globeButton.hidden) [els addObject:(id)_globeButton];
    if (!_t9DockButton.hidden) [els addObject:(id)_t9DockButton];
    _cachedAccessibilityElements = els;
    return _cachedAccessibilityElements;
}

- (void)onGlobeEvent:(UIButton *)sender forEvent:(UIEvent *)event {
    UITouch *touch = event.allTouches.anyObject;
    NSInteger globeIdx = NSNotFound;
    for (NSUInteger i = 0; i < _keys.count; ++i) {
        if (_keys[i].kind == QPKeyGlobe) { globeIdx = (NSInteger)i; break; }
    }
    if (touch) {
        if (touch.phase == UITouchPhaseBegan) {
            [self setHighlightedKeyIndex:globeIdx];
            [self.delegate keyGridPlayFeedback:self isModifier:YES];
        } else if (touch.phase == UITouchPhaseEnded || touch.phase == UITouchPhaseCancelled) {
            if (_highlightedIndex == globeIdx) {
                [self setHighlightedKeyIndex:NSNotFound];
            }
        }
    }
    [self.delegate keyGrid:self handleGlobeFromView:sender withEvent:event];
}

- (void)cancelActiveInteractions {
    [_activeTouches removeAllObjects];
    [_initialTouchKeys removeAllObjects];
    [_touchStartPoints removeAllObjects];
    [_swipedUpTouches removeAllObjects];
    [self stopBackspaceTimer];
    [self stopSpaceHoldTimer];
    [self stopReturnHoldTimer];
    _backspaceSwipeCleared = NO;
    _returnLongPressed = NO;
    _trackpadActive = NO;
    _highlightedIndex = NSNotFound;
    _callout.hidden = YES;
    [self setNeedsDisplay];
}

#pragma mark - Bayesian Gaussian Touch Model & Mandarin Pinyin Spatial Priors

// Returns log-prior bias for ambiguous border touches based on Mandarin Pinyin phonology.
// Note: 'i', 'u', 'v' can NEVER start a new Pinyin syllable (initial-less syllables use y/w),
// so impossible nucleus transitions like g/k/h + i or f + i are invalid in both full AND brief Pinyin!
static CGFloat pinyinTransitionPrior(NSString *tail, unichar c) {
    if (!tail.length || c < 'a' || c > 'z') return 0.0;
    unichar p1 = [tail characterAtIndex:tail.length - 1];
    unichar p2 = (tail.length >= 2) ? [tail characterAtIndex:tail.length - 2] : 0;

    // 1. After vowel + 'n' (an/en/in/on/un): 'g' completes nasal velar final (ang/eng/ing/ong),
    // protecting 'g' against adjacent 'f' and 'h' border slips.
    if (p1 == 'n' && (p2 == 'a' || p2 == 'e' || p2 == 'i' || p2 == 'o' || p2 == 'u' || p2 == 'v')) {
        if (c == 'g') return 0.52;
        if (c == 'f' || c == 'h') return -0.18;
    }
    // 2. After retroflex digraphs zh/ch/sh or 'r':
    if ((p1 == 'h' && (p2 == 'z' || p2 == 'c' || p2 == 's')) || p1 == 'r') {
        if (c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u') return 0.30;
        if (c == 'v') return -0.55;
        return 0.0;
    }
    // 3. After palatals j/q/x: ONLY i, u, v can be nuclei; protects U from Y and I from O!
    if (p1 == 'j' || p1 == 'q' || p1 == 'x') {
        if (c == 'i' || c == 'u' || c == 'v') return 0.45;
        if (c == 'a' || c == 'e' || c == 'o' || c == 'y' || c == 'p') return -0.45;
        return 0.0;
    }
    // 4. After velars g/k/h: 'i' and 'v' are 100% impossible (protects U from adjacent I!).
    if (p1 == 'g' || p1 == 'k' || p1 == 'h') {
        if (c == 'a' || c == 'e' || c == 'o' || c == 'u') return 0.30;
        if (c == 'i' || c == 'v') return -0.60;
        return 0.0;
    }
    // 5. After labials b/p/m/f and alveolars d/t:
    if (p1 == 'b' || p1 == 'p' || p1 == 'm' || p1 == 'f' || p1 == 'd' || p1 == 't') {
        if (p1 == 'f' && c == 'i') return -0.60; // 'fi' does not exist in Mandarin
        if (c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u') return 0.25;
        if (c == 'v') return -0.55;
        return 0.0;
    }
    // 6. After z/c/s: 'h' (zh/ch/sh) and core vowels are primary continuations.
    if (p1 == 'z' || p1 == 'c' || p1 == 's') {
        if (c == 'h') return 0.40;
        if (c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u') return 0.24;
        if (c == 'v') return -0.55;
        return 0.0;
    }
    // 7. After vowel nuclei: nasal 'n' (protected from b/m) & 'g' and valid diphthong tails.
    if (p1 == 'a' || p1 == 'e' || p1 == 'i' || p1 == 'o' || p1 == 'u' || p1 == 'v') {
        if (c == 'n') return 0.34;
        if (c == 'g' && p2 == 'n') return 0.45;
        if ((p1 == 'a' && (c == 'i' || c == 'o')) ||
            (p1 == 'e' && (c == 'i' || c == 'r')) ||
            (p1 == 'i' && (c == 'a' || c == 'e' || c == 'o' || c == 'u')) ||
            (p1 == 'o' && c == 'u') ||
            (p1 == 'u' && (c == 'a' || c == 'e' || c == 'i' || c == 'o'))) {
            return 0.22;
        }
    }
    return 0.0;
}

- (CGRect)effectiveHitRectForKey:(QPKeySpec *)k {
    CGRect f = k.frame;
    // Asymmetric guard zones on destructive / mode-switch keys so adjacent letters ('m', 'z', Row 3) win border taps!
    if (k.kind == QPKeyBackspace) {
        f.origin.x += 4.5;
        f.size.width = MAX(20.0, f.size.width - 4.5);
    } else if ((k.kind == QPKeyShift || k.kind == QPKeyApostrophe) && _page == QPKeyPageLetters) {
        f.size.width = MAX(20.0, f.size.width - 3.5);
    } else if (k.kind == QPKeyPageSwitch || k.kind == QPKeyLanguage || k.kind == QPKeyReturn) {
        f.origin.y += 3.0;
        f.size.height = MAX(20.0, f.size.height - 3.0);
    } else if (k.kind == QPKeyCharacter && _page == QPKeyPageLetters) {
        if ([k.output.lowercaseString isEqualToString:@"m"]) {
            f.size.width += 4.0;
        } else if ([k.output.lowercaseString isEqualToString:@"z"]) {
            f.origin.x -= 3.5;
            f.size.width += 3.5;
        }
    }
    return f;
}

- (NSInteger)keyIndexAtPoint:(CGPoint)pt priorIndex:(NSInteger)priorIdx {
    if (!_keys.count || !_rowIndices.count) return NSNotFound;
    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    if (pt.y < -18.0 || pt.y > H + 18.0) return NSNotFound;

    if (_horizontalKeyInset > 16.0 &&
        (pt.x < _horizontalKeyInset - 12.0 || pt.x > W - _horizontalKeyInset + 12.0)) return NSNotFound;

    // Exclude active vertical fold/hinge reserved region BEFORE any press-lock or edge tolerance.
    CGRect foldRect = _verticalFold;
    if (!CGRectIsEmpty(foldRect) &&
        pt.x >= CGRectGetMinX(foldRect) - 2.0 && pt.x <= CGRectGetMaxX(foldRect) + 2.0) {
        return NSNotFound;
    }

    // 1. Press-lock hysteresis: keep currently held key during slight thumb roll-off on release (~5.5pt collar).
    if (priorIdx != NSNotFound && priorIdx >= 0 && priorIdx < (NSInteger)_keys.count) {
        QPKeySpec *held = _keys[(NSUInteger)priorIdx];
        if (held.kind != QPKeyGlobe && CGRectContainsPoint(CGRectInset(held.frame, -5.5, -6.5), pt)) {
            return priorIdx;
        }
    }

    if ([self usesT9Grid]) {
        if (W >= 560.0) {
            CGFloat minX = CGFLOAT_MAX, maxX = -CGFLOAT_MAX;
            for (QPKeySpec *k in _keys) {
                minX = MIN(minX, CGRectGetMinX(k.frame));
                maxX = MAX(maxX, CGRectGetMaxX(k.frame));
            }
            if (pt.x < minX - 24.0 || pt.x > maxX + 24.0) return NSNotFound;
        }
        for (NSUInteger i = 0; i < _keys.count; ++i) {
            QPKeySpec *k = _keys[i];
            if (k.kind != QPKeyGlobe && CGRectContainsPoint(CGRectInset(k.frame, -1.2, -2.0), pt)) {
                return (NSInteger)i;
            }
        }
        NSUInteger bestRow = 0;
        CGFloat bestDY = CGFLOAT_MAX;
        for (NSUInteger r = 0; r < _rowIndices.count; ++r) {
            NSArray<NSNumber *> *row = _rowIndices[r];
            if (!row.count) continue;
            CGRect f = _keys[row.firstObject.unsignedIntegerValue].frame;
            CGFloat dy = fabs(pt.y - CGRectGetMidY(f));
            if (dy < bestDY) {
                bestDY = dy;
                bestRow = r;
            }
        }
        NSInteger bestKey = NSNotFound;
        CGFloat bestDX = CGFLOAT_MAX;
        for (NSNumber *num in _rowIndices[bestRow]) {
            NSUInteger idx = num.unsignedIntegerValue;
            QPKeySpec *k = _keys[idx];
            if (k.kind == QPKeyGlobe) continue;
            CGFloat dx = 0.0;
            if (pt.x < CGRectGetMinX(k.frame)) dx = CGRectGetMinX(k.frame) - pt.x;
            else if (pt.x > CGRectGetMaxX(k.frame)) dx = pt.x - CGRectGetMaxX(k.frame);
            else dx = -1000.0 + fabs(pt.x - CGRectGetMidX(k.frame)) * 0.01;
            if (dx < bestDX) {
                bestDX = dx;
                bestKey = (NSInteger)idx;
            }
        }
        return bestKey;
    }

    if (_splitGutterMaxX > _splitGutterMinX + 20.0 &&
        pt.x > _splitGutterMinX + 14.0 && pt.x < _splitGutterMaxX - 14.0) {
        return NSNotFound;
    }

    // 2. Sweet-Spot Core Guarantee (LatinIME Neutral Area): if touch falls firmly inside a letter key's
    // inner 66% core (shifted +2.2pt down for thumb-pad contact centroid), select it immediately.
    if (_page == QPKeyPageLetters) {
        for (NSUInteger i = 0; i < _keys.count; ++i) {
            QPKeySpec *k = _keys[i];
            if (k.kind != QPKeyCharacter) continue;
            CGRect core = CGRectInset(k.frame, CGRectGetWidth(k.frame) * 0.17, CGRectGetHeight(k.frame) * 0.17);
            core.origin.y += 2.0;
            if (CGRectContainsPoint(core, pt)) {
                return (NSInteger)i;
            }
        }
    }

    // 3. Bayesian Touch Criterion (Bi & Zhai, UIST 2013) across letter candidates on Letters page:
    // Combines 2D anisotropic Gaussian touch distribution (with ergonomic thumb centroid & bezel-reach offsets)
    // and Mandarin Pinyin transition log-priors for touches in ambiguous border/gap zones!
    if (_page == QPKeyPageLetters && _rowIndices.count >= 4) {
        CGRect r4Sample = _keys[_rowIndices[3].firstObject.unsignedIntegerValue].frame;
        // Only run 2D letter Bayesian arbitration above Row 4's guarded boundary.
        if (pt.y < CGRectGetMinY(r4Sample) + 3.0) {
            BOOL overRow4Space = (pt.y >= CGRectGetMinY(r4Sample) - 1.5);
            if (overRow4Space) {
                BOOL inSpaceX = NO;
                for (NSNumber *num in _rowIndices[3]) {
                    QPKeySpec *rk = _keys[num.unsignedIntegerValue];
                    if (rk.kind == QPKeySpace && pt.x >= CGRectGetMinX(rk.frame) && pt.x <= CGRectGetMaxX(rk.frame)) {
                        inSpaceX = YES;
                        break;
                    }
                }
                if (!inSpaceX) overRow4Space = NO;
            }
            if (!overRow4Space) {
                NSInteger bestLetter = NSNotFound;
                CGFloat bestScore = -1e9;
                for (NSUInteger r = 0; r < 3; ++r) {
                    for (NSNumber *num in _rowIndices[r]) {
                        NSUInteger idx = num.unsignedIntegerValue;
                        QPKeySpec *k = _keys[idx];
                        if (k.kind == QPKeyGlobe) continue;
                        CGRect hf = [self effectiveHitRectForKey:k];
                        // Ergonomic sweet-spot mean: +2.4pt downward thumb-pad bias, +/-1.2pt inward bezel bias on Q/A/P/L.
                        CGFloat muX = CGRectGetMidX(hf);
                        if (muX < W * 0.11 && k.kind == QPKeyCharacter) muX += 1.2;
                        else if (muX > W * 0.89 && k.kind == QPKeyCharacter) muX -= 1.2;
                        CGFloat muY = CGRectGetMidY(hf) + (k.kind == QPKeyCharacter ? 2.4 : 1.5);
                        CGFloat sigX = MAX(14.0, CGRectGetWidth(hf) * 0.53);
                        CGFloat sigY = MAX(16.0, CGRectGetHeight(hf) * 0.55);
                        if (k.kind == QPKeyBackspace) sigX *= 0.86; // steeper falloff on Backspace left border

                        CGFloat dx = (pt.x - muX) / sigX;
                        CGFloat dy = (pt.y - muY) / sigY;
                        CGFloat logLikelihood = -0.5 * (dx * dx + dy * dy);
                        CGFloat logPrior = 0.0;
                        if (!_englishMode && k.kind == QPKeyCharacter && _pinyinTail.length && k.output.length == 1) {
                            unichar ch = [k.output.lowercaseString characterAtIndex:0];
                            logPrior = pinyinTransitionPrior(_pinyinTail, ch);
                        }
                        CGFloat posterior = logLikelihood + logPrior;
                        if (posterior > bestScore) {
                            bestScore = posterior;
                            bestLetter = (NSInteger)idx;
                        }
                    }
                }
                if (bestLetter != NSNotFound) return bestLetter;
            }
        }
    }

    // 4. General row/column geometric fallback (Row 4 & 123/#+= symbol pages).
    CGFloat adjY = pt.y - 2.4;
    NSUInteger bestRow = 0;
    CGFloat bestDY = CGFLOAT_MAX;
    for (NSUInteger r = 0; r < _rowIndices.count; ++r) {
        NSArray<NSNumber *> *row = _rowIndices[r];
        if (!row.count) continue;
        CGRect f = _keys[row.firstObject.unsignedIntegerValue].frame;
        CGFloat rowMidY = CGRectGetMidY(f) + (r == 3 ? 2.5 : 0.0);
        CGFloat dy = fabs(adjY - rowMidY);
        if (dy < bestDY) {
            bestDY = dy;
            bestRow = r;
        }
    }

    NSArray<NSNumber *> *row = _rowIndices[bestRow];
    NSInteger bestKey = NSNotFound;
    CGFloat bestDX = CGFLOAT_MAX;
    for (NSNumber *num in row) {
        NSUInteger idx = num.unsignedIntegerValue;
        QPKeySpec *k = _keys[idx];
        if (k.kind == QPKeyGlobe) continue;
        CGRect hf = [self effectiveHitRectForKey:k];
        CGFloat dx = 0.0;
        if (pt.x < CGRectGetMinX(hf)) dx = CGRectGetMinX(hf) - pt.x;
        else if (pt.x > CGRectGetMaxX(hf)) dx = pt.x - CGRectGetMaxX(hf);
        else dx = -1000.0 + fabs(pt.x - CGRectGetMidX(hf)) * 0.01;
        if (dx < bestDX) {
            bestDX = dx;
            bestKey = (NSInteger)idx;
        }
    }
    return bestKey;
}

- (NSInteger)keyIndexAtPoint:(CGPoint)pt {
    return [self keyIndexAtPoint:pt priorIndex:NSNotFound];
}

#pragma mark - Drawing

- (void)drawLanguageLabelInRect:(CGRect)rect {
    UIFont *mainFont = [_theme fontOfSize:14.8 weight:UIFontWeightMedium];
    UIFont *subFont = [_theme fontOfSize:14.5 weight:UIFontWeightRegular];
    UIColor *fullColor = _theme.systemKeyTextColor;
    UIColor *dimColor = _theme.isTextured ? [fullColor colorWithAlphaComponent:0.58] : _theme.secondaryTextColor;
    UIColor *softColor = _englishMode ? dimColor : fullColor;
    UIColor *engColor = fullColor;

    NSMutableAttributedString *str = [[NSMutableAttributedString alloc] init];
    [str appendAttributedString:[[NSAttributedString alloc] initWithString:@"中"
        attributes:@{NSFontAttributeName: _englishMode ? subFont : mainFont,
                     NSForegroundColorAttributeName: softColor}]];
    [str appendAttributedString:[[NSAttributedString alloc] initWithString:@" / "
        attributes:@{NSFontAttributeName: [_theme fontOfSize:13.0 weight:UIFontWeightRegular],
                     NSForegroundColorAttributeName: _englishMode ? dimColor : fullColor}]];
    [str appendAttributedString:[[NSAttributedString alloc] initWithString:@"英"
        attributes:@{NSFontAttributeName: mainFont,
                     NSForegroundColorAttributeName: engColor}]];
    CGSize sz = [str size];
    [str drawAtPoint:CGPointMake(CGRectGetMidX(rect) - sz.width * 0.5,
                                 CGRectGetMidY(rect) - sz.height * 0.5 + _theme.keyLegendYOffset)];
}

- (void)drawRect:(CGRect)rect {
    (void)rect;
    if (!_keys.count) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();

    for (NSUInteger i = 0; i < _keys.count; ++i) {
        QPKeySpec *k = _keys[i];
        CGRect f = k.frame;
        if (!CGRectIsEmpty(rect) && !CGRectIntersectsRect(rect, CGRectInset(f, -3.5, -4.5))) continue;
        BOOL active = ((NSInteger)i == _highlightedIndex);

        UIColor *fg = nil;
        BOOL isConfirm = (k.kind == QPKeyReturn);
        BOOL shiftLatched = (k.kind == QPKeyShift && _shiftState != QPShiftLower);

        if (_theme.isTextured) {
            UIImage *capImg = nil;
            BOOL aspectFit = NO;
            BOOL lightTint = NO;
            if (isConfirm) {
                capImg = _theme.confirmKeyImage;
                fg = _theme.confirmKeyTextColor;
                lightTint = YES;
            } else if (shiftLatched) {
                BOOL darkConfirm = ([_theme.identifier isEqualToString:@"Typewriter"] ||
                                    [_theme.identifier isEqualToString:@"Timber"]);
                if (darkConfirm) {
                    capImg = [_theme.identifier isEqualToString:@"Typewriter"]
                           ? (_theme.selectKeyImage ?: _theme.letterKeyImage)
                           : _theme.letterKeyImage;
                    fg = _theme.keyTextColor;
                } else {
                    capImg = _theme.confirmKeyImage ?: _theme.functionKeyImage;
                    fg = _theme.confirmKeyTextColor;
                    lightTint = YES;
                }
            } else if (k.kind == QPKeySpace) {
                capImg = _theme.selectKeyImage ?: _theme.letterKeyImage;
                fg = _theme.spaceKeyTextColor;
                lightTint = [_theme.identifier isEqualToString:@"Timber"];
            } else if (k.t9Style) {
                capImg = _theme.t9KeyImage ?: _theme.letterKeyImage;
                fg = _theme.keyTextColor;
                aspectFit = NO;
            } else if (k.systemStyle) {
                capImg = _theme.functionKeyImage;
                fg = _theme.systemKeyTextColor;
                lightTint = ([_theme.identifier isEqualToString:@"Typewriter"] ||
                             [_theme.identifier isEqualToString:@"Mechanical"] ||
                             [_theme.identifier isEqualToString:@"Timber"]);
            } else {
                BOOL wideSelectCap = (_theme.t9UsesSelectSurface &&
                                      CGRectGetWidth(f) > CGRectGetHeight(f) * 1.25);
                capImg = wideSelectCap ? (_theme.t9KeyImage ?: _theme.letterKeyImage) : _theme.letterKeyImage;
                fg = _theme.keyTextColor;
                aspectFit = wideSelectCap ? NO : _theme.letterUsesAspectFit;
            }
            CGRect capRect = CGRectInset(f, -0.8, -1.7);
            [QPKeyboardTheme drawSliceImage:capImg
                                     inRect:capRect
                                  aspectFit:aspectFit
                                highlighted:active
                                  lightTint:lightTint];
        } else {
            UIColor *fill = nil;
            if (isConfirm) {
                fill = active ? _theme.confirmKeyHighlightedColor : _theme.confirmKeyColor;
                fg = _theme.confirmKeyTextColor;
            } else if (shiftLatched) {
                fill = _theme.shiftLatchedKeyColor;
                fg = _theme.shiftLatchedTextColor;
            } else if (k.systemStyle) {
                fill = active ? _theme.systemKeyHighlightedColor : _theme.systemKeyColor;
                fg = _theme.systemKeyTextColor;
            } else {
                fill = active ? _theme.letterKeyHighlightedColor : _theme.letterKeyColor;
                fg = (k.kind == QPKeySpace) ? _theme.spaceKeyTextColor : _theme.keyTextColor;
            }

            UIBezierPath *cap = [UIBezierPath bezierPathWithRoundedRect:f cornerRadius:6.8];
            [fill setFill];
            [cap fill];

            [_theme.keyBorderColor setStroke];
            cap.lineWidth = 0.6;
            [cap stroke];
        }

        // In spacebar trackpad cursor mode, hide keycap legends cleanly.
        if (_trackpadActive) continue;

        CGFloat pressY = (_theme.isTextured && active) ? 0.8 : 0.0;
        if (k.kind == QPKeyLanguage) {
            [self drawLanguageLabelInRect:CGRectOffset(f, 0.0, pressY)];
            continue;
        }

        CGFloat legendBiasY = _theme.keyLegendYOffset + pressY;
        if (k.symbolName.length) {
            NSString *sym = k.symbolName;
            if (k.kind == QPKeyBackspace && active) sym = @"delete.left.fill";
            NSString *cacheKey = [NSString stringWithFormat:@"%@|%d|%p", sym, (int)k.kind, (__bridge void *)fg];
            UIImage *img = _symbolImageCache[cacheKey];
            if (!img) {
                UIFontWeight symWeight = (k.kind == QPKeyBackspace) ? UIFontWeightLight : UIFontWeightRegular;
                UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:18.5
                                                                                                  weight:symWeight];
                img = [[UIImage systemImageNamed:sym withConfiguration:cfg] imageWithTintColor:fg
                                                                                 renderingMode:UIImageRenderingModeAlwaysOriginal];
                if (img) _symbolImageCache[cacheKey] = img;
            }
            if (img) {
                CGSize sz = img.size;
                [img drawInRect:CGRectMake(CGRectGetMidX(f) - sz.width * 0.5,
                                           CGRectGetMidY(f) - sz.height * 0.5 + legendBiasY,
                                           sz.width, sz.height)];
                continue;
            }
        }

        if (k.t9Style && k.numberBadge.length) {
            UIFont *numFont = [_theme fontOfSize:11.8 weight:UIFontWeightRegular];
            UIColor *numCol = [fg colorWithAlphaComponent:0.88];
            NSDictionary *numAttrs = @{NSFontAttributeName: numFont, NSForegroundColorAttributeName: numCol};
            CGSize numSz = [k.numberBadge sizeWithAttributes:numAttrs];

            BOOL isCjkLabel = ([k.label characterAtIndex:0] > 0x7F);
            UIFont *mainFont = [_theme fontOfSize:(isCjkLabel ? 18.0 : 19.2)
                                           weight:(isCjkLabel ? UIFontWeightRegular : UIFontWeightMedium)];
            NSMutableDictionary *mainAttrs = [NSMutableDictionary dictionaryWithDictionary:@{
                NSFontAttributeName: mainFont,
                NSForegroundColorAttributeName: fg
            }];
            if (!isCjkLabel) mainAttrs[NSKernAttributeName] = @0.65;
            CGSize mainSz = [k.label sizeWithAttributes:mainAttrs];

            CGFloat totalH = numSz.height + mainSz.height - 1.5;
            CGFloat topY = CGRectGetMidY(f) - totalH * 0.5 + legendBiasY - 0.5;
            [k.numberBadge drawAtPoint:CGPointMake(CGRectGetMidX(f) - numSz.width * 0.5, topY)
                        withAttributes:numAttrs];
            [k.label drawAtPoint:CGPointMake(CGRectGetMidX(f) - mainSz.width * 0.5 + (isCjkLabel ? 0.0 : 0.3),
                                             topY + numSz.height - 1.5)
                  withAttributes:mainAttrs];
            continue;
        }

        CGFloat fontSize;
        UIFontWeight weight = UIFontWeightMedium;
        CGFloat yOffset = legendBiasY;
        CGFloat xOpticalBias = 0.0;
        BOOL isSidePunct = NO;
        if (k.systemStyle && k.label.length == 1) {
            unichar pc = [k.label characterAtIndex:0];
            if (pc == 0xFF0C || pc == 0x3002 || pc == 0xFF1F || pc == 0xFF01 || pc == 0xFF1A) {
                isSidePunct = YES;
                xOpticalBias = 3.2;
            }
        }
        if (k.t9Style) {
            fontSize = 21.5;
        } else if (isSidePunct) {
            fontSize = 19.5;
        } else if (k.kind == QPKeyCharacter && !k.systemStyle) {
            BOOL lowerAscii = k.label.length == 1 && [k.label characterAtIndex:0] >= 'a' && [k.label characterAtIndex:0] <= 'z';
            fontSize = lowerAscii ? 21.0 : 19.5;
            yOffset += lowerAscii ? -1.0 : 0.0;
            if (k.swipeUpOutput.length && !_theme.letterUsesAspectFit) {
                yOffset += 2.2;
                CGFloat subPt = _theme.isTextured ? 10.0 : 11.0;
                UIFont *subFont = [UIFont monospacedDigitSystemFontOfSize:subPt weight:UIFontWeightMedium];
                UIColor *subCol = _theme.isTextured
                                ? [fg colorWithAlphaComponent:0.48]
                                : (_theme.dark ? [UIColor colorWithWhite:0.70 alpha:1.0]
                                               : [UIColor colorWithRed:0.40 green:0.396 blue:0.38 alpha:1.0]);
                NSDictionary *subAttrs = @{NSFontAttributeName: subFont, NSForegroundColorAttributeName: subCol};
                CGSize subSz = [k.swipeUpOutput sizeWithAttributes:subAttrs];
                CGFloat subPadR = _theme.isTextured ? 5.8 : 4.0;
                CGFloat subPadT = (_theme.isTextured ? 3.4 : 2.4) + pressY;
                [k.swipeUpOutput drawAtPoint:CGPointMake(CGRectGetMaxX(f) - subSz.width - subPadR,
                                                         CGRectGetMinY(f) + subPadT)
                              withAttributes:subAttrs];
            }
        } else if (k.kind == QPKeySpace || k.kind == QPKeyReturn) {
            fontSize = 16.0;
        } else {
            fontSize = [k.label isEqualToString:@"123"] || [k.label isEqualToString:@"#+-"] ? 15.5 : 15.0;
        }
        UIFont *font = [_theme fontOfSize:fontSize weight:weight];
        NSDictionary *attrs = @{
            NSFontAttributeName: font,
            NSForegroundColorAttributeName: fg
        };
        CGSize sz = [k.label sizeWithAttributes:attrs];
        CGContextSaveGState(ctx);
        [k.label drawAtPoint:CGPointMake(CGRectGetMidX(f) - sz.width * 0.5 + xOpticalBias,
                                         CGRectGetMidY(f) - sz.height * 0.5 + yOffset)
              withAttributes:attrs];
        CGContextRestoreGState(ctx);
    }
}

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

@end
