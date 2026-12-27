#import "QPKeyGridView.h"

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
@property(nonatomic, copy, nullable) NSString *symbolName;
@property(nonatomic) QPKeyPage targetPage;
@property(nonatomic) CGRect frame;
@property(nonatomic) BOOL systemStyle;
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

    UIFont *font = [UIFont systemFontOfSize:30.0 weight:UIFontWeightRegular];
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
    NSInteger _highlightedIndex;
    QPCalloutBubbleView *_callout;
    UIButton *_globeButton;
    NSTimer *_backspaceTimer;
    NSUInteger _backspaceTicks;
    NSTimer *_spaceHoldTimer;
    BOOL _trackpadActive;
    CGFloat _trackpadAnchorX;
    NSTimeInterval _lastShiftTap;
    CGSize _lastLayoutSize;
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

        _globeButton = [UIButton buttonWithType:UIButtonTypeCustom];
        _globeButton.backgroundColor = UIColor.clearColor;
        _globeButton.accessibilityLabel = @"切换输入法";
        [_globeButton addTarget:self action:@selector(onGlobeEvent:forEvent:)
               forControlEvents:UIControlEventAllTouchEvents];
        [self addSubview:_globeButton];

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
}

- (void)setTheme:(QPKeyboardTheme *)theme {
    _theme = theme;
    _callout.theme = theme;
    [self setNeedsDisplay];
}

- (void)setEnglishMode:(BOOL)englishMode {
    if (_englishMode == englishMode) return;
    _englishMode = englishMode;
    _shiftState = QPShiftLower;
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
    [self rebuildKeys];
}

- (void)setPage:(QPKeyPage)page {
    if (_page == page) return;
    _page = page;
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

- (void)layoutSubviews {
    [super layoutSubviews];
    if (!CGSizeEqualToSize(_lastLayoutSize, self.bounds.size) || !_keys.count) {
        _lastLayoutSize = self.bounds.size;
        [self rebuildKeys];
    }
    _callout.frame = CGRectInset(self.bounds, 0, -70);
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

- (void)rebuildKeys {
    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    if (W < 40 || H < 40) return;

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

    CGFloat sidePad = round(W * 0.014 * 2.0) * 0.5;
    if (sidePad < 5.0) sidePad = 5.0;
    CGFloat hGap = round(W * 0.0122 * 2.0) * 0.5;
    if (hGap < 4.5) hGap = 4.5;
    CGFloat topPad = 0.0;
    CGFloat bottomPad = H > 195.0 ? 11.5 : 5.0;
    CGFloat vGap = H > 195.0 ? 10.5 : 7.0;
    CGFloat keyH = floor((H - topPad - bottomPad - 3.0 * vGap) / 4.0);
    CGFloat row4H = MAX(34.0, H - topPad - bottomPad - 3.0 * (keyH + vGap));
    CGFloat unitW = (W - 2.0 * sidePad - 9.0 * hGap) / 10.0;

    NSMutableArray<QPKeySpec *> *all = [NSMutableArray arrayWithCapacity:32];
    NSMutableArray<NSArray<NSNumber *> *> *rows = [NSMutableArray arrayWithCapacity:4];

    // Row 1 (10 equal keys)
    CGFloat y0 = topPad;
    NSMutableArray<NSNumber *> *row0 = [NSMutableArray arrayWithCapacity:10];
    for (NSUInteger i = 0; i < r1.count; ++i) {
        NSString *ch = r1[i];
        NSString *disp = (_page == QPKeyPageLetters && upperDisplay) ? ch.uppercaseString : ch;
        NSString *out = (_page == QPKeyPageLetters && upperOutput) ? ch.uppercaseString : ch;
        QPKeySpec *k = charKey(disp, out);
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
    CGFloat modW = round(W * 0.1231);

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
        CGFloat r3Gap = hGap + 0.5;
        CGFloat r3KeyW = unitW + 0.3;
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

    // Row 4: Exact 5-key proportions from reference image (@393pt: 123=44.8, Globe=44.0, Space=134.1, Lang=51.9, Confirm=89.3, gap=5.4)
    CGFloat y3 = y2 + keyH + vGap;
    NSMutableArray<NSNumber *> *row3 = [NSMutableArray arrayWithCapacity:5];
    CGFloat r4Gap = round(W * 0.0137 * 2.0) * 0.5;
    CGFloat modeW = round(W * 0.1140);
    CGFloat globeW = _showsGlobeKey ? round(W * 0.1120) : 0.0;
    CGFloat langW = round(W * 0.1320);
    CGFloat retW = round(W * 0.2270);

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
        _globeButton.frame = CGRectInset(globe.frame, -2, -3);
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
    [self rebuildAccessibilityElements];
    [self setNeedsDisplay];
}

- (BOOL)isAccessibilityElement { return NO; }

- (void)rebuildAccessibilityElements {
    NSMutableArray<UIAccessibilityElement *> *els = [NSMutableArray arrayWithCapacity:_keys.count];
    for (QPKeySpec *k in _keys) {
        if (k.kind == QPKeyGlobe) continue;
        UIAccessibilityElement *el = [[UIAccessibilityElement alloc] initWithAccessibilityContainer:self];
        el.accessibilityFrameInContainerSpace = k.frame;
        el.accessibilityTraits = UIAccessibilityTraitKeyboardKey;
        switch (k.kind) {
            case QPKeyCharacter:
                el.accessibilityLabel = k.label;
                el.accessibilityIdentifier = [NSString stringWithFormat:@"key_%@", k.output];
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
                el.accessibilityLabel = k.label;
                el.accessibilityIdentifier = [NSString stringWithFormat:@"key_page_%@", k.label];
                break;
            case QPKeySpace:
                el.accessibilityLabel = k.label;
                el.accessibilityIdentifier = @"key_space";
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
    self.accessibilityElements = els;
}

- (void)onGlobeEvent:(UIButton *)sender forEvent:(UIEvent *)event {
    [self.delegate keyGrid:self handleGlobeFromView:sender withEvent:event];
}

#pragma mark - Nearest-Key Zero-Dead-Zone Hit Testing

- (NSInteger)keyIndexAtPoint:(CGPoint)pt {
    if (!_keys.count || !_rowIndices.count) return NSNotFound;
    if (pt.y < -18.0 || pt.y > CGRectGetHeight(self.bounds) + 18.0) return NSNotFound;

    // 1. Pick nearest row by vertical center distance.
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

    // 2. Pick key inside that row whose horizontal span (or center) is closest.
    NSArray<NSNumber *> *row = _rowIndices[bestRow];
    NSInteger bestKey = NSNotFound;
    CGFloat bestDX = CGFLOAT_MAX;
    for (NSNumber *num in row) {
        NSUInteger idx = num.unsignedIntegerValue;
        QPKeySpec *k = _keys[idx];
        if (k.kind == QPKeyGlobe) continue;
        CGFloat dx = 0.0;
        if (pt.x < CGRectGetMinX(k.frame)) dx = CGRectGetMinX(k.frame) - pt.x;
        else if (pt.x > CGRectGetMaxX(k.frame)) dx = pt.x - CGRectGetMaxX(k.frame);
        if (dx < bestDX) {
            bestDX = dx;
            bestKey = (NSInteger)idx;
        }
    }
    return bestKey;
}

#pragma mark - Drawing

- (void)drawLanguageLabelInRect:(CGRect)rect {
    // Match reference crisp uniform '中 / 英' label, subtly emphasizing active mode when switched to English.
    UIFont *mainFont = [UIFont systemFontOfSize:14.8 weight:UIFontWeightMedium];
    UIFont *subFont = [UIFont systemFontOfSize:14.5 weight:UIFontWeightRegular];
    UIColor *fullColor = _theme.keyTextColor;
    UIColor *softColor = _englishMode ? _theme.secondaryTextColor : _theme.keyTextColor;
    UIColor *engColor = _englishMode ? fullColor : _theme.keyTextColor;

    NSMutableAttributedString *str = [[NSMutableAttributedString alloc] init];
    [str appendAttributedString:[[NSAttributedString alloc] initWithString:@"中"
        attributes:@{NSFontAttributeName: _englishMode ? subFont : mainFont,
                     NSForegroundColorAttributeName: softColor}]];
    [str appendAttributedString:[[NSAttributedString alloc] initWithString:@" / "
        attributes:@{NSFontAttributeName: [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular],
                     NSForegroundColorAttributeName: _englishMode ? _theme.secondaryTextColor : fullColor}]];
    [str appendAttributedString:[[NSAttributedString alloc] initWithString:@"英"
        attributes:@{NSFontAttributeName: _englishMode ? mainFont : mainFont,
                     NSForegroundColorAttributeName: engColor}]];
    CGSize sz = [str size];
    [str drawAtPoint:CGPointMake(CGRectGetMidX(rect) - sz.width * 0.5,
                                 CGRectGetMidY(rect) - sz.height * 0.5)];
}

- (void)drawRect:(CGRect)rect {
    (void)rect;
    if (!_keys.count) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();

    for (NSUInteger i = 0; i < _keys.count; ++i) {
        QPKeySpec *k = _keys[i];
        BOOL active = ((NSInteger)i == _highlightedIndex);
        CGRect f = k.frame;

        UIColor *fill = nil;
        UIColor *fg = _theme.keyTextColor;
        BOOL isConfirm = (k.kind == QPKeyReturn);
        if (isConfirm) {
            // Signature monochrome high-contrast Confirm/Return key (#262626 Light / #E4E4E4 Dark).
            fill = active ? _theme.confirmKeyHighlightedColor : _theme.confirmKeyColor;
            fg = _theme.confirmKeyTextColor;
        } else if (k.kind == QPKeyShift && _shiftState != QPShiftLower) {
            fill = _theme.shiftLatchedKeyColor;
            fg = _theme.shiftLatchedTextColor;
        } else if (k.systemStyle) {
            fill = active ? _theme.systemKeyHighlightedColor : _theme.systemKeyColor;
        } else {
            fill = active ? _theme.letterKeyHighlightedColor : _theme.letterKeyColor;
        }

        UIBezierPath *cap = [UIBezierPath bezierPathWithRoundedRect:f cornerRadius:6.8];
        [fill setFill];
        [cap fill];

        [_theme.keyBorderColor setStroke];
        cap.lineWidth = 0.6;
        [cap stroke];

        // In spacebar trackpad cursor mode, hide keycap legends cleanly.
        if (_trackpadActive) continue;

        if (k.kind == QPKeyLanguage) {
            [self drawLanguageLabelInRect:f];
            continue;
        }

        if (k.symbolName.length) {
            NSString *sym = k.symbolName;
            if (k.kind == QPKeyBackspace && active) sym = @"delete.left.fill";
            CGFloat ptSize = (k.kind == QPKeyGlobe) ? 18.5 : 18.5;
            UIFontWeight symWeight = (k.kind == QPKeyBackspace) ? UIFontWeightLight : UIFontWeightRegular;
            UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:ptSize
                                                                                              weight:symWeight];
            UIImage *img = [[UIImage systemImageNamed:sym withConfiguration:cfg] imageWithTintColor:fg
                                                                                      renderingMode:UIImageRenderingModeAlwaysOriginal];
            if (img) {
                CGSize sz = img.size;
                [img drawInRect:CGRectMake(CGRectGetMidX(f) - sz.width * 0.5,
                                           CGRectGetMidY(f) - sz.height * 0.5,
                                           sz.width, sz.height)];
                continue;
            }
        }

        CGFloat fontSize = 20.0;
        UIFontWeight weight = UIFontWeightMedium;
        CGFloat yOffset = 0.0;
        if (k.kind == QPKeyCharacter) {
            BOOL lowerAscii = k.label.length == 1 && [k.label characterAtIndex:0] >= 'a' && [k.label characterAtIndex:0] <= 'z';
            fontSize = lowerAscii ? 21.0 : 19.5;
            weight = UIFontWeightMedium;
            yOffset = lowerAscii ? -1.0 : 0.0;
        } else if (k.kind == QPKeySpace) {
            fontSize = 16.0;
            weight = UIFontWeightMedium;
        } else if (k.kind == QPKeyReturn) {
            fontSize = 16.0;
            weight = UIFontWeightMedium;
        } else {
            fontSize = [k.label isEqualToString:@"123"] || [k.label isEqualToString:@"#+-"] ? 15.5 : 15.0;
            weight = UIFontWeightMedium;
        }
        UIFont *font = [UIFont systemFontOfSize:fontSize weight:weight];
        NSDictionary *attrs = @{
            NSFontAttributeName: font,
            NSForegroundColorAttributeName: fg
        };
        CGSize sz = [k.label sizeWithAttributes:attrs];
        CGContextSaveGState(ctx);
        [k.label drawAtPoint:CGPointMake(CGRectGetMidX(f) - sz.width * 0.5,
                                         CGRectGetMidY(f) - sz.height * 0.5 + yOffset)
              withAttributes:attrs];
        CGContextRestoreGState(ctx);
    }
}

#pragma mark - Callout & Timers

- (void)updateCalloutForIndex:(NSInteger)index {
    if (index == NSNotFound || index < 0 || index >= (NSInteger)_keys.count || _trackpadActive) {
        _callout.hidden = YES;
        return;
    }
    QPKeySpec *k = _keys[(NSUInteger)index];
    if (k.kind != QPKeyCharacter) {
        _callout.hidden = YES;
        return;
    }
    _callout.theme = _theme;
    _callout.text = k.label;
    _callout.keyFrameInOverlay = [self convertRect:k.frame toView:_callout];
    _callout.hidden = NO;
    [_callout setNeedsDisplay];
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
        case QPKeyPageSwitch:
            _page = k.targetPage;
            [self.delegate keyGrid:self didChangePage:_page];
            [self rebuildKeys];
            break;
        case QPKeySpace:
            if (!_trackpadActive) [self.delegate keyGridDidTapSpace:self];
            break;
        case QPKeyLanguage:
            _page = QPKeyPageLetters;
            [self.delegate keyGridDidToggleLanguage:self];
            break;
        case QPKeyReturn:
            [self.delegate keyGridDidTapReturn:self];
            break;
        case QPKeyGlobe:
            break;
    }
}

#pragma mark - Multi-Touch Rollover Handling

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    for (UITouch *touch in touches) {
        // Multi-touch rollover: commit any previous character touch still held down.
        for (UITouch *existing in [[_activeTouches keyEnumerator] allObjects]) {
            if (existing == touch) continue;
            NSInteger prevIdx = [_activeTouches objectForKey:existing].integerValue;
            [_activeTouches removeObjectForKey:existing];
            if (prevIdx >= 0 && prevIdx < (NSInteger)_keys.count &&
                _keys[(NSUInteger)prevIdx].kind == QPKeyCharacter) {
                [self commitKeyAtIndex:prevIdx];
            }
        }

        CGPoint pt = [touch locationInView:self];
        NSInteger idx = [self keyIndexAtPoint:pt];
        if (idx == NSNotFound) continue;
        [_activeTouches setObject:@(idx) forKey:touch];
        _highlightedIndex = idx;
        QPKeySpec *k = _keys[(NSUInteger)idx];
        [self.delegate keyGridPlayFeedback:self isModifier:(k.kind != QPKeyCharacter)];

        if (k.kind == QPKeyBackspace) {
            [self.delegate keyGridDidTapBackspace:self accelerated:NO];
            [self startBackspaceRepeat];
        } else if (k.kind == QPKeySpace) {
            [self startSpaceHoldAtX:pt.x];
        }
        [self updateCalloutForIndex:idx];
        [self setNeedsDisplay];
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    for (UITouch *touch in touches) {
        NSNumber *tracked = [_activeTouches objectForKey:touch];
        if (!tracked) continue;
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

        QPKeySpec *orig = _keys[tracked.unsignedIntegerValue];
        if (orig.kind == QPKeySpace && fabs(pt.x - _trackpadAnchorX) > 16.0) {
            [self stopSpaceHoldTimer];
            _trackpadActive = YES;
            _trackpadAnchorX = pt.x;
            _callout.hidden = YES;
            [self setNeedsDisplay];
            continue;
        }
        if (orig.kind == QPKeyBackspace) continue;

        NSInteger idx = [self keyIndexAtPoint:pt];
        if (idx == NSNotFound && pt.y < -26.0) {
            // Finger slid well above the keyboard top edge: cancel current touch cleanly.
            [_activeTouches removeObjectForKey:touch];
            _highlightedIndex = NSNotFound;
            _callout.hidden = YES;
            [self setNeedsDisplay];
            continue;
        }
        if (idx != NSNotFound && idx != tracked.integerValue) {
            [self stopSpaceHoldTimer];
            [_activeTouches setObject:@(idx) forKey:touch];
            _highlightedIndex = idx;
            [self updateCalloutForIndex:idx];
            [self setNeedsDisplay];
        }
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    for (UITouch *touch in touches) {
        NSNumber *tracked = [_activeTouches objectForKey:touch];
        [_activeTouches removeObjectForKey:touch];
        [self stopBackspaceTimer];
        [self stopSpaceHoldTimer];
        if (tracked) {
            [self commitKeyAtIndex:tracked.integerValue];
        }
        if (_trackpadActive) {
            _trackpadActive = NO;
        }
    }
    if (_activeTouches.count == 0) {
        _highlightedIndex = NSNotFound;
        _callout.hidden = YES;
    }
    [self setNeedsDisplay];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    for (UITouch *touch in touches) {
        [_activeTouches removeObjectForKey:touch];
    }
    [self stopBackspaceTimer];
    [self stopSpaceHoldTimer];
    _trackpadActive = NO;
    _highlightedIndex = NSNotFound;
    _callout.hidden = YES;
    [self setNeedsDisplay];
}

@end
