#import "HomeViewController.h"
#import "QPSharedConfig.h"
#import "QPKeyboardTheme.h"
#import <CoreFoundation/CoreFoundation.h>

static UIColor *QPHex(uint32_t hex) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0
                           green:((hex >> 8) & 0xFF) / 255.0
                            blue:(hex & 0xFF) / 255.0
                           alpha:1.0];
}

static UIColor *QPDualColor(uint32_t lightHex, uint32_t darkHex) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        return (tc.userInterfaceStyle == UIUserInterfaceStyleDark) ? QPHex(darkHex) : QPHex(lightHex);
    }];
}

static void QPDisableEdgeEffects(UIScrollView *sv) {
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

#pragma mark - Miniature Keyboard Preview Renderer

static void QPDrawPreviewKey(QPKeyboardTheme *theme,
                             CGRect f,
                             NSString *label,
                             BOOL isFunction,
                             BOOL isSelect,
                             BOOL isConfirm) {
    UIColor *fg = nil;
    if (theme.isTextured) {
        UIImage *img = nil;
        BOOL aspectFit = NO;
        if (isConfirm) {
            img = theme.confirmKeyImage;
            fg = theme.confirmKeyTextColor;
        } else if (isSelect) {
            img = theme.selectKeyImage ?: theme.letterKeyImage;
            fg = theme.spaceKeyTextColor;
        } else if (isFunction) {
            img = theme.functionKeyImage;
            fg = theme.systemKeyTextColor;
        } else {
            img = theme.letterKeyImage;
            fg = theme.keyTextColor;
            aspectFit = theme.letterUsesAspectFit;
        }
        [QPKeyboardTheme drawSliceImage:img
                                 inRect:CGRectInset(f, -0.8, -1.6)
                              aspectFit:aspectFit
                            highlighted:NO
                              lightTint:NO];
    } else {
        UIColor *fill = isConfirm ? theme.confirmKeyColor
                      : (isFunction ? theme.systemKeyColor : theme.letterKeyColor);
        fg = isConfirm ? theme.confirmKeyTextColor
           : (isFunction ? theme.systemKeyTextColor
                         : (isSelect ? theme.spaceKeyTextColor : theme.keyTextColor));
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:f cornerRadius:6.8];
        [fill setFill];
        [path fill];
        [theme.keyBorderColor setStroke];
        path.lineWidth = 0.6;
        [path stroke];
    }

    if (!label.length) return;
    if ([label isEqualToString:@"⌫"]) {
        UIImageSymbolConfiguration *scfg = [UIImageSymbolConfiguration configurationWithPointSize:18.0
                                                                                           weight:UIFontWeightLight];
        UIImage *simg = [[UIImage systemImageNamed:@"delete.left" withConfiguration:scfg]
            imageWithTintColor:fg renderingMode:UIImageRenderingModeAlwaysOriginal];
        if (simg) {
            CGSize sz = simg.size;
            [simg drawInRect:CGRectMake(CGRectGetMidX(f) - sz.width * 0.5,
                                        CGRectGetMidY(f) - sz.height * 0.5 + theme.keyLegendYOffset,
                                        sz.width, sz.height)];
            return;
        }
    }
    CGFloat ptSize = (isConfirm || isSelect) ? 16.0 : (isFunction ? 15.0 : 20.0);
    UIFont *font = [theme fontOfSize:ptSize weight:UIFontWeightMedium];
    NSDictionary *attrs = @{NSFontAttributeName: font, NSForegroundColorAttributeName: fg};
    CGSize sz = [label sizeWithAttributes:attrs];
    [label drawAtPoint:CGPointMake(CGRectGetMidX(f) - sz.width * 0.5,
                                   CGRectGetMidY(f) - sz.height * 0.5 + theme.keyLegendYOffset)
        withAttributes:attrs];
}

static void QPDrawPreviewT9Key(QPKeyboardTheme *theme,
                               CGRect f,
                               NSString *number,
                               NSString *label) {
    UIColor *fg = theme.keyTextColor;
    if (theme.isTextured) {
        UIImage *img = theme.t9KeyImage ?: theme.letterKeyImage;
        [QPKeyboardTheme drawSliceImage:img
                                 inRect:CGRectInset(f, -0.8, -1.6)
                              aspectFit:NO
                            highlighted:NO
                              lightTint:NO];
    } else {
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:f cornerRadius:6.8];
        [theme.letterKeyColor setFill];
        [path fill];
        [theme.keyBorderColor setStroke];
        path.lineWidth = 0.6;
        [path stroke];
    }
    UIFont *numFont = [theme fontOfSize:11.8 weight:UIFontWeightRegular];
    NSDictionary *numAttrs = @{
        NSFontAttributeName: numFont,
        NSForegroundColorAttributeName: [fg colorWithAlphaComponent:0.86]
    };
    CGSize numSz = [number sizeWithAttributes:numAttrs];
    BOOL cjk = (label.length > 0 && [label characterAtIndex:0] > 0x7F);
    UIFont *lblFont = [theme fontOfSize:(cjk ? 18.0 : 19.2) weight:(cjk ? UIFontWeightRegular : UIFontWeightMedium)];
    NSMutableDictionary *lblAttrs = [NSMutableDictionary dictionaryWithDictionary:@{
        NSFontAttributeName: lblFont,
        NSForegroundColorAttributeName: fg
    }];
    if (!cjk) lblAttrs[NSKernAttributeName] = @0.65;
    CGSize lblSz = [label sizeWithAttributes:lblAttrs];
    CGFloat totalH = numSz.height + lblSz.height - 1.5;
    CGFloat topY = CGRectGetMidY(f) - totalH * 0.5 + theme.keyLegendYOffset - 0.5;
    [number drawAtPoint:CGPointMake(CGRectGetMidX(f) - numSz.width * 0.5, topY) withAttributes:numAttrs];
    [label drawAtPoint:CGPointMake(CGRectGetMidX(f) - lblSz.width * 0.5, topY + numSz.height - 1.5)
        withAttributes:lblAttrs];
}

static UIImage *QPRenderT9ThemePreviewImage(NSString *identifier, BOOL dark) {
    @autoreleasepool {
        const CGFloat refW = 393.0;
        const CGFloat refH = 260.0;
        const CGFloat outW = 196.5;
        const CGFloat outH = 130.0;

        QPKeyboardTheme *theme = [QPKeyboardTheme themeWithIdentifier:identifier dark:dark];
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = 2.0;
        fmt.opaque = YES;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(outW, outH)
                                                                                   format:fmt];
        return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
            CGContextRef ctx = rctx.CGContext;
            CGContextScaleCTM(ctx, outW / refW, outH / refH);

            [theme.keyboardBackground setFill];
            CGContextFillRect(ctx, CGRectMake(0, 0, refW, refH));
            if (theme.backgroundImage) {
                CGSize imgSz = theme.backgroundImage.size;
                CGFloat sc = MAX(refW / MAX(1.0, imgSz.width), refH / MAX(1.0, imgSz.height));
                CGFloat dw = imgSz.width * sc;
                CGFloat dh = imgSz.height * sc;
                [theme.backgroundImage drawInRect:CGRectMake((refW - dw) * 0.5, (refH - dh) * 0.5, dw, dh)];
            }

            // Candidate bar (exact layout.json: x:4, y:4, w:385, h:36)
            CGRect barFrame = CGRectMake(4.0, 4.0, refW - 8.0, 36.0);
            if (theme.candidateImage) {
                [QPKeyboardTheme drawSliceImage:theme.candidateImage
                                         inRect:CGRectInset(barFrame, -1.0, -1.5)
                                      aspectFit:NO
                                    highlighted:NO
                                      lightTint:NO];
            } else {
                UIBezierPath *bp = [UIBezierPath bezierPathWithRoundedRect:barFrame cornerRadius:6.5];
                [theme.candidateCardColor setFill];
                [bp fill];
                [theme.candidateCardBorderColor setStroke];
                bp.lineWidth = 0.6;
                [bp stroke];
            }
            NSString *sample = @"请帮我检查一下";
            UIFont *candFont = [theme fontOfSize:18.0 weight:UIFontWeightMedium];
            NSDictionary *candAttrs = @{
                NSFontAttributeName: candFont,
                NSForegroundColorAttributeName: theme.candidatePrimaryTextColor
            };
            CGSize candSz = [sample sizeWithAttributes:candAttrs];
            [sample drawAtPoint:CGPointMake(CGRectGetMinX(barFrame) + 14.0,
                                            CGRectGetMidY(barFrame) - candSz.height * 0.5)
                 withAttributes:candAttrs];

            // 4 T9 key rows (exact layout.json: y = 47, 101, 155, 209; h = 48; sideW = 50; t9W = 91; gap = 3)
            CGFloat sidePad = 4.0, hGap = 3.0, rowStep = 54.0, keyH = 48.0;
            CGFloat sideW = 50.0, t9W = 91.0;
            CGFloat y0 = 47.0;
            NSArray<NSArray<NSString *> *> *t9Labels = @[
                @[@"1", @"符号", @"2", @"ABC", @"3", @"DEF"],
                @[@"4", @"GHI", @"5", @"JKL", @"6", @"MNO"],
                @[@"7", @"PQRS", @"8", @"TUV", @"9", @"WXYZ"]
            ];
            NSArray<NSString *> *leftFn = @[@"分词", @"，", @"。"];
            NSArray<NSString *> *rightFn = @[@"⌫", @"？", @"！"];
            for (NSUInteger r = 0; r < 3; ++r) {
                CGFloat yr = y0 + r * rowStep;
                QPDrawPreviewKey(theme, CGRectMake(sidePad, yr, sideW, keyH), leftFn[r], YES, NO, NO);
                for (NSUInteger c = 0; c < 3; ++c) {
                    CGFloat xc = sidePad + sideW + hGap + c * (t9W + hGap);
                    QPDrawPreviewT9Key(theme, CGRectMake(xc, yr, t9W, keyH),
                                       t9Labels[r][c * 2], t9Labels[r][c * 2 + 1]);
                }
                QPDrawPreviewKey(theme, CGRectMake(refW - sidePad - sideW, yr, sideW, keyH), rightFn[r], YES, NO, NO);
            }

            CGFloat y3 = y0 + 3.0 * rowStep;
            QPDrawPreviewKey(theme, CGRectMake(4.0, y3, 57.0, keyH), @"123", YES, NO, NO);
            QPDrawPreviewKey(theme, CGRectMake(64.0, y3, 176.0, keyH), @"选词", NO, YES, NO);
            QPDrawPreviewKey(theme, CGRectMake(243.0, y3, 57.0, keyH), @"中/英", YES, NO, NO);
            QPDrawPreviewKey(theme, CGRectMake(303.0, y3, 86.0, keyH), @"确认", NO, NO, YES);
        }];
    }
}

static UIImage *QPRenderThemePreviewImage(NSString *identifier, BOOL dark) {
    @autoreleasepool {
        const CGFloat refW = 393.0;
        const CGFloat refH = 260.0;
        const CGFloat outW = 196.5;
        const CGFloat outH = 130.0;

        QPKeyboardTheme *theme = [QPKeyboardTheme themeWithIdentifier:identifier dark:dark];
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = 2.0;
        fmt.opaque = YES;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(outW, outH)
                                                                                   format:fmt];
        return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
        CGContextRef ctx = rctx.CGContext;
        CGContextScaleCTM(ctx, outW / refW, outH / refH);

        [theme.keyboardBackground setFill];
        CGContextFillRect(ctx, CGRectMake(0, 0, refW, refH));
        if (theme.backgroundImage) {
            CGSize imgSz = theme.backgroundImage.size;
            CGFloat sc = MAX(refW / MAX(1.0, imgSz.width), refH / MAX(1.0, imgSz.height));
            CGFloat dw = imgSz.width * sc;
            CGFloat dh = imgSz.height * sc;
            [theme.backgroundImage drawInRect:CGRectMake((refW - dw) * 0.5, (refH - dh) * 0.5, dw, dh)];
        }

        // Candidate bar
        CGRect barFrame = CGRectMake(5.5, 6.0, refW - 11.0, 36.0);
        if (theme.candidateImage) {
            [QPKeyboardTheme drawSliceImage:theme.candidateImage
                                     inRect:CGRectInset(barFrame, -1.0, -1.5)
                                  aspectFit:NO
                                highlighted:NO
                                  lightTint:NO];
        } else {
            UIBezierPath *bp = [UIBezierPath bezierPathWithRoundedRect:barFrame cornerRadius:6.5];
            [theme.candidateCardColor setFill];
            [bp fill];
            [theme.candidateCardBorderColor setStroke];
            bp.lineWidth = 0.6;
            [bp stroke];
        }
        NSString *sample = @"请帮我检查一下";
        UIFont *candFont = [theme fontOfSize:18.0 weight:UIFontWeightMedium];
        NSDictionary *candAttrs = @{
            NSFontAttributeName: candFont,
            NSForegroundColorAttributeName: theme.candidatePrimaryTextColor
        };
        CGSize candSz = [sample sizeWithAttributes:candAttrs];
        [sample drawAtPoint:CGPointMake(CGRectGetMinX(barFrame) + 14.0,
                                        CGRectGetMidY(barFrame) - candSz.height * 0.5)
             withAttributes:candAttrs];

        // 4 key rows
        CGFloat sidePad = 5.5, hGap = 4.8, vGap = 10.0, keyH = 42.5;
        CGFloat unitW = (refW - 2.0 * sidePad - 9.0 * hGap) / 10.0;
        CGFloat y0 = 50.0;

        NSArray<NSString *> *r1 = @[@"Q",@"W",@"E",@"R",@"T",@"Y",@"U",@"I",@"O",@"P"];
        for (NSUInteger i = 0; i < r1.count; ++i) {
            CGRect kf = CGRectMake(sidePad + i * (unitW + hGap), y0, unitW, keyH);
            QPDrawPreviewKey(theme, kf, r1[i], NO, NO, NO);
        }

        NSArray<NSString *> *r2 = @[@"A",@"S",@"D",@"F",@"G",@"H",@"J",@"K",@"L"];
        CGFloat y1 = y0 + keyH + vGap;
        CGFloat r2Gap = hGap + 0.25;
        CGFloat r2W = r2.count * unitW + (r2.count - 1) * r2Gap;
        CGFloat r2X = (refW - r2W) * 0.5;
        for (NSUInteger i = 0; i < r2.count; ++i) {
            CGRect kf = CGRectMake(r2X + i * (unitW + r2Gap), y1, unitW, keyH);
            QPDrawPreviewKey(theme, kf, r2[i], NO, NO, NO);
        }

        NSArray<NSString *> *r3 = @[@"Z",@"X",@"C",@"V",@"B",@"N",@"M"];
        CGFloat y2 = y1 + keyH + vGap;
        CGFloat modW = round(refW * 0.1231);
        QPDrawPreviewKey(theme, CGRectMake(sidePad, y2, modW, keyH), @"分词", YES, NO, NO);
        CGFloat r3Gap = hGap + 0.5;
        CGFloat r3KeyW = unitW + 0.3;
        CGFloat r3W = r3.count * r3KeyW + (r3.count - 1) * r3Gap;
        CGFloat r3X = (refW - r3W) * 0.5;
        for (NSUInteger i = 0; i < r3.count; ++i) {
            CGRect kf = CGRectMake(r3X + i * (r3KeyW + r3Gap), y2, r3KeyW, keyH);
            QPDrawPreviewKey(theme, kf, r3[i], NO, NO, NO);
        }
        QPDrawPreviewKey(theme, CGRectMake(refW - sidePad - modW, y2, modW, keyH), @"⌫", YES, NO, NO);

        CGFloat y3 = y2 + keyH + vGap;
        CGFloat r4Gap = 5.5;
        CGFloat langW = round(refW * 0.1340);
        CGFloat retW = round(refW * 0.2270);
        CGFloat curX = sidePad;
        QPDrawPreviewKey(theme, CGRectMake(curX, y3, modW, keyH), @"123", YES, NO, NO);
        curX += modW + r4Gap;
        CGFloat spaceW = refW - curX - (langW + r4Gap + retW + sidePad) - r4Gap;
        QPDrawPreviewKey(theme, CGRectMake(curX, y3, spaceW, keyH), @"选词", NO, YES, NO);
        curX += spaceW + r4Gap;
        QPDrawPreviewKey(theme, CGRectMake(curX, y3, langW, keyH), @"中/英", YES, NO, NO);
        curX += langW + r4Gap;
        QPDrawPreviewKey(theme, CGRectMake(curX, y3, refW - sidePad - curX, keyH), @"确认", NO, NO, YES);
        }];
    }
}

#pragma mark - Theme Card Control

@interface QPThemeCardControl : UIControl
@property(nonatomic, copy, readonly) NSString *themeIdentifier;
@property(nonatomic) BOOL activeTheme;
- (instancetype)initWithIdentifier:(NSString *)identifier
                             title:(NSString *)title
                      previewImage:(UIImage *)previewImage
                             scale:(CGFloat)scale;
- (void)updatePreviewImage:(UIImage *)image;
- (void)applySelectionStyleForDark:(BOOL)dark
                      primaryColor:(UIColor *)primaryColor
                    secondaryColor:(UIColor *)secondaryColor
                      surfaceColor:(UIColor *)surfaceColor
                       borderColor:(UIColor *)borderColor;
@end

@implementation QPThemeCardControl {
    UIImageView *_previewView;
    UILabel *_titleLabel;
    UIView *_indicatorDot;
    CGFloat _scale;
}

- (instancetype)initWithIdentifier:(NSString *)identifier
                             title:(NSString *)title
                      previewImage:(UIImage *)previewImage
                             scale:(CGFloat)scale {
    if ((self = [super initWithFrame:CGRectZero])) {
        _themeIdentifier = [identifier copy];
        _scale = scale;
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.layer.cornerRadius = round(11.0 * scale);
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.clipsToBounds = YES;
        self.isAccessibilityElement = YES;
        self.accessibilityLabel = title;
        self.accessibilityIdentifier = [NSString stringWithFormat:@"theme_card_%@", identifier];

        CGFloat pad = round(6.0 * scale);
        _previewView = [[UIImageView alloc] initWithImage:previewImage];
        _previewView.contentMode = UIViewContentModeScaleAspectFill;
        _previewView.layer.cornerRadius = round(7.0 * scale);
        _previewView.layer.cornerCurve = kCACornerCurveContinuous;
        _previewView.layer.borderWidth = 0.4;
        _previewView.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:0.08].CGColor;
        _previewView.clipsToBounds = YES;
        _previewView.userInteractionEnabled = NO;
        _previewView.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:_previewView];

        _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _titleLabel.text = title;
        _titleLabel.font = [UIFont systemFontOfSize:round(13.2 * scale * 2.0) * 0.5 weight:UIFontWeightMedium];
        _titleLabel.userInteractionEnabled = NO;
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:_titleLabel];

        CGFloat dotD = round(7.5 * scale);
        _indicatorDot = [[UIView alloc] initWithFrame:CGRectZero];
        _indicatorDot.layer.cornerRadius = dotD * 0.5;
        _indicatorDot.userInteractionEnabled = NO;
        _indicatorDot.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:_indicatorDot];

        CGFloat footerH = round(27.0 * scale);
        [NSLayoutConstraint activateConstraints:@[
            [_previewView.topAnchor constraintEqualToAnchor:self.topAnchor constant:pad],
            [_previewView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:pad],
            [_previewView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-pad],
            [_previewView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-footerH],

            [_titleLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:pad + 3.0],
            [_titleLabel.centerYAnchor constraintEqualToAnchor:self.bottomAnchor constant:-footerH * 0.5 - 0.5],
            [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_indicatorDot.leadingAnchor constant:-4.0],

            [_indicatorDot.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-(pad + 3.0)],
            [_indicatorDot.centerYAnchor constraintEqualToAnchor:_titleLabel.centerYAnchor],
            [_indicatorDot.widthAnchor constraintEqualToConstant:dotD],
            [_indicatorDot.heightAnchor constraintEqualToConstant:dotD]
        ]];
    }
    return self;
}

- (void)updatePreviewImage:(UIImage *)image {
    _previewView.image = image;
}

- (void)applySelectionStyleForDark:(BOOL)dark
                      primaryColor:(UIColor *)primaryColor
                    secondaryColor:(UIColor *)secondaryColor
                      surfaceColor:(UIColor *)surfaceColor
                       borderColor:(UIColor *)borderColor {
    self.backgroundColor = surfaceColor;
    self.accessibilityTraits = UIAccessibilityTraitButton | (_activeTheme ? UIAccessibilityTraitSelected : 0);
    _previewView.layer.borderColor = (dark ? [UIColor colorWithWhite:1.0 alpha:0.10]
                                           : [UIColor colorWithWhite:0.0 alpha:0.08]).CGColor;
    if (_activeTheme) {
        self.layer.borderWidth = 1.7;
        self.layer.borderColor = primaryColor.CGColor;
        _titleLabel.textColor = primaryColor;
        _titleLabel.font = [UIFont systemFontOfSize:round(13.2 * _scale * 2.0) * 0.5 weight:UIFontWeightSemibold];
        _indicatorDot.backgroundColor = primaryColor;
        _indicatorDot.layer.borderWidth = 0.0;
    } else {
        self.layer.borderWidth = 0.6;
        self.layer.borderColor = borderColor.CGColor;
        _titleLabel.textColor = secondaryColor;
        _titleLabel.font = [UIFont systemFontOfSize:round(13.2 * _scale * 2.0) * 0.5 weight:UIFontWeightRegular];
        _indicatorDot.backgroundColor = UIColor.clearColor;
        _indicatorDot.layer.borderWidth = 1.2;
        _indicatorDot.layer.borderColor = [secondaryColor colorWithAlphaComponent:0.55].CGColor;
    }
}

@end

#pragma mark - Full 2-Column Theme Gallery Sheet

@interface QPThemeGalleryViewController : UIViewController
@property(nonatomic, copy) void (^onSelectTheme)(NSString *identifier);
- (instancetype)initWithPreviewProvider:(UIImage *(^)(NSString *identifier, BOOL dark))provider;
@end

@implementation QPThemeGalleryViewController {
    UIImage *(^_previewProvider)(NSString *identifier, BOOL dark);
    UIScrollView *_scrollView;
    UIView *_gridContainer;
    NSMutableArray<QPThemeCardControl *> *_cards;
    CGFloat _lastWidth;
}

- (instancetype)initWithPreviewProvider:(UIImage *(^)(NSString *identifier, BOOL dark))provider {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _previewProvider = [provider copy];
        _cards = [NSMutableArray array];
    }
    return self;
}

- (UIColor *)canvasColor { return QPDualColor(0xEEEDE9, 0x121212); }
- (UIColor *)surfaceColor { return QPDualColor(0xFEFEFE, 0x1E1E1E); }
- (UIColor *)primaryTextColor { return QPDualColor(0x181818, 0xE8E8E8); }
- (UIColor *)secondaryTextColor { return QPDualColor(0x6E6D6A, 0x9A9A9A); }
- (UIColor *)borderColor { return QPDualColor(0xD8D7D3, 0x2C2C2C); }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [self canvasColor];

    UIView *topBar = [[UIView alloc] initWithFrame:CGRectZero];
    topBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:topBar];

    UILabel *titleLbl = [[UILabel alloc] initWithFrame:CGRectZero];
    titleLbl.text = @"键盘主题";
    titleLbl.font = [UIFont systemFontOfSize:17.5 weight:UIFontWeightSemibold];
    titleLbl.textColor = [self primaryTextColor];
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [topBar addSubview:titleLbl];

    UIButton *doneBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [doneBtn setTitle:@"完成" forState:UIControlStateNormal];
    [doneBtn setTitleColor:[self primaryTextColor] forState:UIControlStateNormal];
    doneBtn.titleLabel.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightMedium];
    doneBtn.accessibilityIdentifier = @"ThemeGalleryDoneButton";
    [doneBtn addTarget:self action:@selector(closeSheet) forControlEvents:UIControlEventTouchUpInside];
    doneBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [topBar addSubview:doneBtn];

    _scrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    _scrollView.alwaysBounceVertical = YES;
    _scrollView.showsVerticalScrollIndicator = NO;
    QPDisableEdgeEffects(_scrollView);
    [self.view addSubview:_scrollView];

    _gridContainer = [[UIView alloc] initWithFrame:CGRectZero];
    _gridContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [_scrollView addSubview:_gridContainer];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [topBar.topAnchor constraintEqualToAnchor:safe.topAnchor constant:6.0],
        [topBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [topBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [topBar.heightAnchor constraintEqualToConstant:44.0],

        [titleLbl.centerXAnchor constraintEqualToAnchor:topBar.centerXAnchor],
        [titleLbl.centerYAnchor constraintEqualToAnchor:topBar.centerYAnchor],
        [doneBtn.trailingAnchor constraintEqualToAnchor:topBar.trailingAnchor constant:-18.0],
        [doneBtn.centerYAnchor constraintEqualToAnchor:topBar.centerYAnchor],

        [_scrollView.topAnchor constraintEqualToAnchor:topBar.bottomAnchor],
        [_scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [_gridContainer.topAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.topAnchor],
        [_gridContainer.leadingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.leadingAnchor],
        [_gridContainer.trailingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.trailingAnchor],
        [_gridContainer.bottomAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.bottomAnchor],
        [_gridContainer.widthAnchor constraintEqualToAnchor:_scrollView.frameLayoutGuide.widthAnchor]
    ]];

    [self rebuildGrid];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = CGRectGetWidth(self.view.bounds);
    if (w > 200.0 && fabs(w - _lastWidth) > 2.0) {
        _lastWidth = w;
        [self rebuildGrid];
    }
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection &&
        previousTraitCollection.userInterfaceStyle != self.traitCollection.userInterfaceStyle) {
        [self rebuildGrid];
    }
}

- (void)rebuildGrid {
    for (UIView *sub in _gridContainer.subviews) [sub removeFromSuperview];
    [_cards removeAllObjects];

    CGFloat W = CGRectGetWidth(self.view.bounds);
    if (W < 200.0) W = 393.0;
    CGFloat padX = 16.0;
    CGFloat gap = 12.0;
    CGFloat foldGap = 0.0;
#if defined(__IPHONE_27_1) && __IPHONE_OS_VERSION_MAX_ALLOWED >= 270100
    if (@available(iOS 27.1, *)) {
        NSArray<UIViewReservedRegion *> *divs =
            [self.view reservedRegionsOfKind:[UIViewReservedRegionKind divisionRegionKind]];
        for (UIViewReservedRegion *r in divs) {
            if (r.isActive && CGRectGetMidX(r.frame) > W * 0.30 && CGRectGetMidX(r.frame) < W * 0.70) {
                foldGap = MAX(foldGap, CGRectGetWidth(r.frame) + 16.0);
            }
        }
    }
#endif
    BOOL isDuoFoldSheet = (foldGap > 0.0) ||
                          (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone && W >= 800.0);
    NSUInteger cols = (!isDuoFoldSheet && W >= 620.0) ? 3u : 2u;
    if (isDuoFoldSheet && cols == 2u && foldGap < 36.0) foldGap = 36.0;
    CGFloat effGap = (cols == 2u && foldGap > gap) ? foldGap : gap;
    CGFloat maxGridW = (cols == 3u) ? MIN(W, 860.0) : (isDuoFoldSheet ? MIN(W, 780.0) : W);
    CGFloat startX = round((W - maxGridW) * 0.5) + padX;
    CGFloat cardW = floor((maxGridW - padX * 2.0 - effGap * (CGFloat)(cols - 1u)) / (CGFloat)cols);
    CGFloat previewH = round((cardW - 12.0) * (260.0 / 393.0));
    CGFloat cardH = previewH + 34.0;

    BOOL dark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    NSString *currentID = QPSharedConfig.themeIdentifier;
    NSArray<NSString *> *allIDs = [QPKeyboardTheme availableThemeIdentifiers];

    UIView *lastRowAnchorView = nil;
    for (NSUInteger i = 0; i < allIDs.count; ++i) {
        NSString *ident = allIDs[i];
        NSString *title = [QPKeyboardTheme displayNameForIdentifier:ident];
        UIImage *img = _previewProvider ? _previewProvider(ident, dark) : nil;
        QPThemeCardControl *card = [[QPThemeCardControl alloc] initWithIdentifier:ident
                                                                            title:title
                                                                     previewImage:img
                                                                            scale:1.0];
        card.activeTheme = [ident isEqualToString:currentID];
        [card applySelectionStyleForDark:dark
                            primaryColor:[self primaryTextColor]
                          secondaryColor:[self secondaryTextColor]
                            surfaceColor:[self surfaceColor]
                             borderColor:[self borderColor]];
        [card addTarget:self action:@selector(onCardTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_gridContainer addSubview:card];
        [_cards addObject:card];

        NSUInteger row = i / cols;
        NSUInteger col = i % cols;
        CGFloat x = startX + col * (cardW + effGap);
        CGFloat y = 8.0 + row * (cardH + gap);
        [NSLayoutConstraint activateConstraints:@[
            [card.leadingAnchor constraintEqualToAnchor:_gridContainer.leadingAnchor constant:x],
            [card.topAnchor constraintEqualToAnchor:_gridContainer.topAnchor constant:y],
            [card.widthAnchor constraintEqualToConstant:cardW],
            [card.heightAnchor constraintEqualToConstant:cardH]
        ]];
        lastRowAnchorView = card;
    }
    if (lastRowAnchorView) {
        [lastRowAnchorView.bottomAnchor constraintEqualToAnchor:_gridContainer.bottomAnchor constant:-28.0].active = YES;
    }
}

- (void)onCardTapped:(QPThemeCardControl *)sender {
    UISelectionFeedbackGenerator *gen = [UISelectionFeedbackGenerator new];
    [gen selectionChanged];
    NSString *ident = sender.themeIdentifier;
    if (self.onSelectTheme) self.onSelectTheme(ident);
    BOOL dark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    for (QPThemeCardControl *c in _cards) {
        c.activeTheme = [c.themeIdentifier isEqualToString:ident];
        [c applySelectionStyleForDark:dark
                         primaryColor:[self primaryTextColor]
                       secondaryColor:[self secondaryTextColor]
                         surfaceColor:[self surfaceColor]
                          borderColor:[self borderColor]];
    }
}

- (void)closeSheet {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

#pragma mark - Proportional Minimalist Pill Toggle

@interface QPMonochromeSwitch : UIControl
@property (nonatomic, getter=isOn) BOOL on;
- (instancetype)initWithWidth:(CGFloat)width height:(CGFloat)height;
- (void)setOn:(BOOL)on animated:(BOOL)animated;
- (void)refreshColorsForDark:(BOOL)dark;
@end

@implementation QPMonochromeSwitch {
    UIView *_track;
    UIView *_thumb;
    CGFloat _swW;
    CGFloat _swH;
    CGFloat _inset;
    CGFloat _knob;
}

- (instancetype)initWithWidth:(CGFloat)width height:(CGFloat)height {
    if ((self = [super initWithFrame:CGRectMake(0, 0, width, height)])) {
        _swW = width;
        _swH = height;
        _inset = round(height * 0.09 * 2.0) * 0.5;
        if (_inset < 2.0) _inset = 2.0;
        _knob = height - _inset * 2.0;

        self.translatesAutoresizingMaskIntoConstraints = NO;
        [NSLayoutConstraint activateConstraints:@[
            [self.widthAnchor constraintEqualToConstant:width],
            [self.heightAnchor constraintEqualToConstant:height]
        ]];
        self.isAccessibilityElement = YES;
        self.accessibilityTraits = UIAccessibilityTraitButton;

        _track = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, height)];
        _track.layer.cornerRadius = height * 0.5;
        _track.layer.cornerCurve = kCACornerCurveCircular;
        _track.userInteractionEnabled = NO;
        [self addSubview:_track];

        _thumb = [[UIView alloc] initWithFrame:CGRectMake(_inset, _inset, _knob, _knob)];
        _thumb.layer.cornerRadius = _knob * 0.5;
        _thumb.layer.cornerCurve = kCACornerCurveCircular;
        _thumb.layer.shadowColor = UIColor.blackColor.CGColor;
        _thumb.layer.shadowOpacity = 0.22;
        _thumb.layer.shadowRadius = 1.6;
        _thumb.layer.shadowOffset = CGSizeMake(0, 0.8);
        _thumb.userInteractionEnabled = NO;
        [self addSubview:_thumb];

        [self addTarget:self action:@selector(handleTap) forControlEvents:UIControlEventTouchUpInside];
        [self refreshColorsForDark:(self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark)];
    }
    return self;
}

- (void)setOn:(BOOL)on {
    [self setOn:on animated:NO];
}

- (void)setOn:(BOOL)on animated:(BOOL)animated {
    _on = on;
    self.accessibilityValue = on ? @"1" : @"0";
    BOOL dark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    CGFloat targetX = on ? (_swW - _knob - _inset) : _inset;
    dispatch_block_t apply = ^{
        self->_thumb.frame = CGRectMake(targetX, self->_inset, self->_knob, self->_knob);
        [self refreshColorsForDark:dark];
    };
    if (animated) {
        [UIView animateWithDuration:0.17 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:apply completion:nil];
    } else {
        apply();
    }
}

- (void)refreshColorsForDark:(BOOL)dark {
    if (dark) {
        _track.backgroundColor = _on ? QPHex(0x5E5E5E) : QPHex(0x262626);
        _thumb.backgroundColor = _on ? QPHex(0xF5F5F5) : QPHex(0x767676);
    } else {
        _track.backgroundColor = _on ? QPHex(0x222222) : QPHex(0xD2D1CF);
        _thumb.backgroundColor = QPHex(0xFFFFFF);
    }
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self refreshColorsForDark:(self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark)];
}

- (void)handleTap {
    [self setOn:!_on animated:YES];
    UISelectionFeedbackGenerator *gen = [UISelectionFeedbackGenerator new];
    [gen selectionChanged];
    [self sendActionsForControlEvents:UIControlEventValueChanged];
}

@end

#pragma mark - HomeViewController

@interface HomeViewController () <UITextFieldDelegate>
@end

@implementation HomeViewController {
    UIScrollView *_scrollView;
    UIView *_container;
    UITextField *_trialField;
    UIView *_statusDot;
    UILabel *_statusLbl;
    UIButton *_layout26Btn;
    UIButton *_layout9Btn;
    UIScrollView *_themeStrip;
    UILabel *_currentThemeValueLbl;
    NSMutableArray<QPThemeCardControl *> *_themeCards;
    NSMutableDictionary<NSString *, UIImage *> *_previewCache;
    QPKeyboardLayoutMode _displayedLayoutMode;
    BOOL _keyboardEnabled;
    BOOL _rebuildingLayout;
    CGFloat _lastLaidOutWidth;
}

- (UIColor *)canvasColor { return QPDualColor(0xEEEDE9, 0x121212); }
- (UIColor *)surfaceColor { return QPDualColor(0xFEFEFE, 0x1E1E1E); }
- (UIColor *)logoSurfaceColor { return QPDualColor(0xFBF4DF, 0xFBF4DF); }
- (UIColor *)primaryTextColor { return QPDualColor(0x181818, 0xE8E8E8); }
- (UIColor *)secondaryTextColor { return QPDualColor(0x6E6D6A, 0x9A9A9A); }
- (UIColor *)placeholderColor { return QPDualColor(0x787774, 0x8A8A8A); }
- (UIColor *)hairlineColor { return QPDualColor(0xDCDBD7, 0x252525); }
- (UIColor *)inputDividerColor { return QPDualColor(0xD4D3CF, 0x383838); }
- (UIColor *)cardBorderColor { return QPDualColor(0xDAD9D5, 0x2B2B2B); }

- (CGFloat)effectiveColumnWidth {
    CGFloat w = CGRectGetWidth(self.view.bounds);
    if (w < 200.0 && self.view.window.windowScene) {
        w = CGRectGetWidth(self.view.window.windowScene.screen.bounds);
    }
    if (w < 200.0) w = CGRectGetWidth(UIScreen.mainScreen.bounds);
    return MIN(w, 640.0);
}

- (CGFloat)layoutScale {
    CGFloat w = [self effectiveColumnWidth];
    CGFloat s = MIN(w, 460.0) / 375.0;
    if (s < 0.96) s = 0.96;
    if (s > 1.22) s = 1.22;
    return s;
}

- (UIImage *)previewImageForTheme:(NSString *)identifier dark:(BOOL)dark {
    if (!_previewCache) _previewCache = [NSMutableDictionary dictionary];
    BOOL isT9 = (QPSharedConfig.keyboardLayoutMode == QPKeyboardLayout9Key);
    NSString *modeTag = isT9 ? @"t9" : @"26";
    NSString *baseKey = [identifier isEqualToString:@"default"]
                      ? (dark ? @"default:dark" : @"default:light")
                      : identifier;
    NSString *cacheKey = [NSString stringWithFormat:@"%@:%@", modeTag, baseKey];
    UIImage *cached = _previewCache[cacheKey];
    if (cached) return cached;
    UIImage *rendered = isT9 ? QPRenderT9ThemePreviewImage(identifier, dark)
                             : QPRenderThemePreviewImage(identifier, dark);
    if (rendered) _previewCache[cacheKey] = rendered;
    return rendered;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    _themeCards = [NSMutableArray array];
    _previewCache = [NSMutableDictionary dictionary];
    self.view.backgroundColor = [self canvasColor];

    _scrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    _scrollView.backgroundColor = [self canvasColor];
    _scrollView.alwaysBounceVertical = YES;
    _scrollView.showsVerticalScrollIndicator = NO;
    _scrollView.showsHorizontalScrollIndicator = NO;
    _scrollView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    QPDisableEdgeEffects(_scrollView);
    [self.view addSubview:_scrollView];

    _container = [[UIView alloc] initWithFrame:CGRectZero];
    _container.translatesAutoresizingMaskIntoConstraints = NO;
    [_scrollView addSubview:_container];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    UILayoutGuide *content = _scrollView.contentLayoutGuide;
    UILayoutGuide *frame = _scrollView.frameLayoutGuide;
    NSLayoutConstraint *fillWidth = [_container.widthAnchor constraintEqualToAnchor:frame.widthAnchor];
    fillWidth.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [_scrollView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [_scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [content.widthAnchor constraintEqualToAnchor:frame.widthAnchor],
        [_container.topAnchor constraintEqualToAnchor:content.topAnchor],
        [_container.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [_container.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [_container.leadingAnchor constraintGreaterThanOrEqualToAnchor:content.leadingAnchor],
        [_container.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor],
        [_container.widthAnchor constraintLessThanOrEqualToConstant:640.0],
        fillWidth
    ]];

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(refreshKeyboardStatus)
                                               name:UIApplicationWillEnterForegroundNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(refreshKeyboardStatus)
                                               name:UITextInputCurrentInputModeDidChangeNotification
                                             object:nil];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge const void *)self,
                                    onHomeDarwinThemeNotification,
                                    (__bridge CFStringRef)QPDarwinThemeChangedNotification,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    _keyboardEnabled = [self detectKeyboardEnabled];
    [self rebuildLayout];
}

static void onHomeDarwinThemeNotification(CFNotificationCenterRef center,
                                          void *observer,
                                          CFNotificationName name,
                                          const void *object,
                                          CFDictionaryRef userInfo) {
    (void)center; (void)name; (void)object; (void)userInfo;
    HomeViewController *vc = (__bridge HomeViewController *)observer;
    if (!vc) return;
    dispatch_block_t work = ^{
        [vc refreshThemeCardSelectionInPlace:NO];
    };
    if (NSThread.isMainThread) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = CGRectGetWidth(self.view.bounds);
    if (w > 200.0 && fabs(w - _lastLaidOutWidth) > 2.0) {
        [self rebuildLayout];
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if ([NSProcessInfo.processInfo.arguments containsObject:@"--auto-focus-trial"]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self->_trialField becomeFirstResponder];
        });
    }
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (!_rebuildingLayout && previousTraitCollection &&
        previousTraitCollection.userInterfaceStyle != self.traitCollection.userInterfaceStyle) {
        [self rebuildLayout];
    }
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                       (__bridge const void *)self,
                                       (__bridge CFStringRef)QPDarwinThemeChangedNotification,
                                       NULL);
}

- (BOOL)detectKeyboardEnabled {
    NSString *prefix = [NSBundle.mainBundle.bundleIdentifier ?: @"local.inputmethod.QingPin" stringByAppendingString:@"."];
    NSArray *keyboards = [NSUserDefaults.standardUserDefaults arrayForKey:@"AppleKeyboards"];
    for (id item in keyboards) {
        if ([item isKindOfClass:NSString.class] && [(NSString *)item hasPrefix:prefix]) {
            return YES;
        }
    }
    for (UITextInputMode *mode in UITextInputMode.activeInputModes) {
        @try {
            id ident = [mode valueForKey:@"identifier"];
            if ([ident isKindOfClass:NSString.class] && [(NSString *)ident hasPrefix:prefix]) {
                return YES;
            }
        } @catch (NSException *e) { (void)e; }
    }
    return NO;
}

- (void)applyStatusIndicatorState {
    if (!_statusDot || !_statusLbl) return;
    if (_keyboardEnabled) {
        _statusDot.backgroundColor = [self primaryTextColor];
        _statusDot.layer.borderWidth = 0.0;
    } else {
        _statusDot.backgroundColor = UIColor.clearColor;
        _statusDot.layer.borderWidth = 1.4;
        _statusDot.layer.borderColor = [self secondaryTextColor].CGColor;
    }
    _statusLbl.text = _keyboardEnabled ? @"已启用" : @"待启用";
    _statusLbl.textColor = _keyboardEnabled ? [self primaryTextColor] : [self secondaryTextColor];
}

- (void)refreshKeyboardStatus {
    BOOL enabled = [self detectKeyboardEnabled];
    if (!_container.subviews.count) {
        _keyboardEnabled = enabled;
        [self rebuildLayout];
        return;
    }
    [self refreshThemeCardSelectionInPlace:NO];
    if (enabled == _keyboardEnabled) return;
    _keyboardEnabled = enabled;
    [self applyStatusIndicatorState];
}

#pragma mark - Row & Divider Builders

- (UIView *)makeHairlineDivider {
    UIView *line = [[UIView alloc] initWithFrame:CGRectZero];
    line.backgroundColor = [self hairlineColor];
    line.translatesAutoresizingMaskIntoConstraints = NO;
    [line.heightAnchor constraintEqualToConstant:0.6].active = YES;
    return line;
}

- (UILabel *)makeSectionLabel:(NSString *)title scale:(CGFloat)s {
    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectZero];
    lbl.text = title;
    lbl.font = [UIFont systemFontOfSize:round(14.8 * s * 2.0) * 0.5 weight:UIFontWeightRegular];
    lbl.textColor = [self secondaryTextColor];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    return lbl;
}

- (UIView *)makeChevronRowWithTitle:(NSString *)title action:(SEL)action scale:(CGFloat)s {
    CGFloat padX = round(20.0 * s);
    CGFloat rowH = round(49.0 * s);
    UIControl *row = [[UIControl alloc] initWithFrame:CGRectZero];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [row addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];

    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectZero];
    lbl.text = title;
    lbl.font = [UIFont systemFontOfSize:round(17.2 * s * 2.0) * 0.5 weight:UIFontWeightRegular];
    lbl.textColor = [self primaryTextColor];
    lbl.userInteractionEnabled = NO;
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:lbl];

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:round(13.5 * s)
                                                                                      weight:UIFontWeightSemibold];
    UIImageView *chev = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"
                                                                   withConfiguration:cfg]];
    chev.tintColor = [self primaryTextColor];
    chev.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:chev];

    UIView *div = [self makeHairlineDivider];
    [row addSubview:div];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:rowH],
        [lbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:padX],
        [lbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [chev.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-padX],
        [chev.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [div.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:padX],
        [div.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-padX],
        [div.bottomAnchor constraintEqualToAnchor:row.bottomAnchor]
    ]];
    return row;
}

- (UIView *)makeToggleRowWithTitle:(NSString *)title on:(BOOL)on tag:(NSInteger)tag scale:(CGFloat)s {
    CGFloat padX = round(20.0 * s);
    CGFloat rowH = round(48.0 * s);
    CGFloat swW = round(47.0 * s);
    CGFloat swH = round(25.5 * s);

    UIView *row = [[UIView alloc] initWithFrame:CGRectZero];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectZero];
    lbl.text = title;
    lbl.font = [UIFont systemFontOfSize:round(17.2 * s * 2.0) * 0.5 weight:UIFontWeightRegular];
    lbl.textColor = [self primaryTextColor];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:lbl];

    QPMonochromeSwitch *sw = [[QPMonochromeSwitch alloc] initWithWidth:swW height:swH];
    sw.tag = tag;
    sw.accessibilityLabel = title;
    [sw setOn:on animated:NO];
    [sw addTarget:self action:@selector(onSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    [row addSubview:sw];

    UIView *div = [self makeHairlineDivider];
    [row addSubview:div];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:rowH],
        [lbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:padX],
        [lbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [lbl.trailingAnchor constraintLessThanOrEqualToAnchor:sw.leadingAnchor constant:-12.0],
        [sw.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-padX],
        [sw.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [div.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:padX],
        [div.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-padX],
        [div.bottomAnchor constraintEqualToAnchor:row.bottomAnchor]
    ]];
    return row;
}

#pragma mark - Theme Selection Strip

- (void)applyLayoutSegmentVisuals {
    BOOL isT9 = (QPSharedConfig.keyboardLayoutMode == QPKeyboardLayout9Key);
    BOOL dark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    UIColor *activeBg = [self surfaceColor];
    UIColor *activeText = [self primaryTextColor];
    UIColor *idleText = [self secondaryTextColor];
    UIColor *border = dark ? [UIColor colorWithWhite:1.0 alpha:0.12]
                           : [UIColor colorWithWhite:0.0 alpha:0.10];

    NSArray<UIButton *> *btns = (_layout26Btn && _layout9Btn) ? @[_layout26Btn, _layout9Btn] : @[];
    for (NSUInteger i = 0; i < btns.count; ++i) {
        UIButton *b = btns[i];
        BOOL sel = (i == 1) ? isT9 : !isT9;
        b.backgroundColor = sel ? activeBg : UIColor.clearColor;
        [b setTitleColor:(sel ? activeText : idleText) forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:b.titleLabel.font.pointSize
                                              weight:(sel ? UIFontWeightSemibold : UIFontWeightRegular)];
        b.layer.borderWidth = sel ? 0.6 : 0.0;
        b.layer.borderColor = sel ? border.CGColor : UIColor.clearColor.CGColor;
        b.accessibilityTraits = UIAccessibilityTraitButton | (sel ? UIAccessibilityTraitSelected : 0);
    }
    if (_trialField) {
        NSString *ph = isT9 ? @"点此试用，九宫格输入 7295299" : @"点此试用，输入 qbwjcyx";
        _trialField.attributedPlaceholder = [[NSAttributedString alloc]
            initWithString:ph
                attributes:@{NSForegroundColorAttributeName: [self placeholderColor]}];
    }
}

- (void)refreshThemeCardSelectionInPlace:(BOOL)scrollToActive {
    BOOL dark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    QPKeyboardLayoutMode curMode = QPSharedConfig.keyboardLayoutMode;
    BOOL modeChanged = (curMode != _displayedLayoutMode);
    _displayedLayoutMode = curMode;
    [self applyLayoutSegmentVisuals];

    NSString *currentID = QPSharedConfig.themeIdentifier;
    _currentThemeValueLbl.text = [NSString stringWithFormat:@"%@ · 全部",
                                  [QPKeyboardTheme displayNameForIdentifier:currentID]];

    QPThemeCardControl *activeCard = nil;
    for (QPThemeCardControl *card in _themeCards) {
        card.activeTheme = [card.themeIdentifier isEqualToString:currentID];
        if (modeChanged || [card.themeIdentifier isEqualToString:@"default"]) {
            [card updatePreviewImage:[self previewImageForTheme:card.themeIdentifier dark:dark]];
        }
        [card applySelectionStyleForDark:dark
                            primaryColor:[self primaryTextColor]
                          secondaryColor:[self secondaryTextColor]
                            surfaceColor:[self surfaceColor]
                             borderColor:[self cardBorderColor]];
        if (card.activeTheme) activeCard = card;
    }
    if (modeChanged) {
        (void)[QPKeyboardTheme currentThemeForDark:dark];
    }
    if (scrollToActive && activeCard && _themeStrip.bounds.size.width > 40.0) {
        [_themeStrip layoutIfNeeded];
        CGRect target = CGRectInset(activeCard.frame, -16.0, 0.0);
        [_themeStrip scrollRectToVisible:target animated:YES];
    }
}

- (void)selectThemeWithIdentifier:(NSString *)identifier scrollIntoView:(BOOL)scrollIntoView {
    QPSharedConfig.themeIdentifier = identifier;
    // Prime the active theme in QPKeyboardTheme's single-slot cache.
    BOOL dark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    (void)[QPKeyboardTheme currentThemeForDark:dark];
    [self refreshThemeCardSelectionInPlace:scrollIntoView];
}

#pragma mark - Full Screen Layout

- (void)rebuildLayout {
    if (_rebuildingLayout) return;
    _rebuildingLayout = YES;
    _lastLaidOutWidth = CGRectGetWidth(self.view.bounds);

    NSString *savedText = _trialField.text;
    BOOL wasFirstResponder = _trialField.isFirstResponder;

    for (UIView *sub in _container.subviews) {
        [sub removeFromSuperview];
    }
    [_themeCards removeAllObjects];

    CGFloat s = [self layoutScale];
    CGFloat padX = round(20.0 * s);
    CGFloat cardInset = round(15.0 * s);
    CGFloat logoSize = round(49.0 * s);
    CGFloat cardH = round(48.0 * s);

    BOOL dark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    QPKeyboardTheme *baseTheme = [QPKeyboardTheme themeForDark:dark];

    // 1. Header: [ Icon ]  字在 / 字在输入法 · 8M 模型                  ● 已启用
    UIView *logoBox = [[UIView alloc] initWithFrame:CGRectZero];
    logoBox.backgroundColor = [self logoSurfaceColor];
    logoBox.layer.cornerRadius = round(11.5 * s);
    logoBox.layer.cornerCurve = kCACornerCurveContinuous;
    logoBox.clipsToBounds = YES;
    logoBox.layer.borderWidth = 0.5;
    logoBox.layer.borderColor = dark ? [UIColor colorWithWhite:1.0 alpha:0.08].CGColor
                                     : [UIColor colorWithWhite:0.0 alpha:0.08].CGColor;
    logoBox.translatesAutoresizingMaskIntoConstraints = NO;
    [_container addSubview:logoBox];

    UIImage *logoImage = [UIImage imageNamed:@"ZizaiLogo"];
    UIImageView *logoImgView = nil;
    UILabel *logoGlyph = nil;
    if (logoImage) {
        logoImgView = [[UIImageView alloc] initWithImage:logoImage];
        logoImgView.contentMode = UIViewContentModeScaleAspectFill;
        logoImgView.translatesAutoresizingMaskIntoConstraints = NO;
        [logoBox addSubview:logoImgView];
    } else {
        logoGlyph = [[UILabel alloc] initWithFrame:CGRectZero];
        logoGlyph.text = @"字";
        logoGlyph.font = [UIFont systemFontOfSize:round(26.0 * s * 2.0) * 0.5 weight:UIFontWeightSemibold];
        logoGlyph.textColor = [self primaryTextColor];
        logoGlyph.translatesAutoresizingMaskIntoConstraints = NO;
        [logoBox addSubview:logoGlyph];
    }

    UILabel *titleLbl = [[UILabel alloc] initWithFrame:CGRectZero];
    titleLbl.text = @"字在";
    titleLbl.font = [UIFont systemFontOfSize:round(24.0 * s * 2.0) * 0.5 weight:UIFontWeightBold];
    titleLbl.textColor = [self primaryTextColor];
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [_container addSubview:titleLbl];

    UILabel *subLbl = [[UILabel alloc] initWithFrame:CGRectZero];
    subLbl.text = @"字在输入法 · 8M 模型";
    subLbl.font = [UIFont systemFontOfSize:round(14.0 * s * 2.0) * 0.5 weight:UIFontWeightRegular];
    subLbl.textColor = [self secondaryTextColor];
    subLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [_container addSubview:subLbl];

    CGFloat dotD = round(7.5 * s);
    UIView *statusDot = [[UIView alloc] initWithFrame:CGRectZero];
    statusDot.layer.cornerRadius = dotD * 0.5;
    statusDot.translatesAutoresizingMaskIntoConstraints = NO;
    [_container addSubview:statusDot];
    _statusDot = statusDot;

    UILabel *statusLbl = [[UILabel alloc] initWithFrame:CGRectZero];
    statusLbl.font = [UIFont systemFontOfSize:round(14.5 * s * 2.0) * 0.5 weight:UIFontWeightRegular];
    statusLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [_container addSubview:statusLbl];
    _statusLbl = statusLbl;
    [self applyStatusIndicatorState];

    // 2. Trial Input Bar: [ ⌨  |  点此试用，输入 qbwjcyx ]
    UIView *trialCard = [[UIView alloc] initWithFrame:CGRectZero];
    trialCard.backgroundColor = [self surfaceColor];
    trialCard.layer.cornerRadius = round(9.5 * s);
    trialCard.layer.cornerCurve = kCACornerCurveContinuous;
    trialCard.layer.borderWidth = 0.5;
    trialCard.layer.borderColor = baseTheme.candidateCardBorderColor.CGColor;
    trialCard.translatesAutoresizingMaskIntoConstraints = NO;
    [_container addSubview:trialCard];

    UIImageSymbolConfiguration *kbdCfg = [UIImageSymbolConfiguration configurationWithPointSize:round(18.5 * s)
                                                                                         weight:UIFontWeightRegular];
    UIImageView *kbdIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"keyboard"
                                                                      withConfiguration:kbdCfg]];
    kbdIcon.tintColor = [self primaryTextColor];
    kbdIcon.contentMode = UIViewContentModeScaleAspectFit;
    kbdIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [trialCard addSubview:kbdIcon];

    UIView *vSep = [[UIView alloc] initWithFrame:CGRectZero];
    vSep.backgroundColor = [self inputDividerColor];
    vSep.translatesAutoresizingMaskIntoConstraints = NO;
    [trialCard addSubview:vSep];

    if (!_trialField) {
        _trialField = [[UITextField alloc] initWithFrame:CGRectZero];
        _trialField.accessibilityIdentifier = @"TrialInputField";
        _trialField.clearButtonMode = UITextFieldViewModeWhileEditing;
        _trialField.returnKeyType = UIReturnKeyDone;
        _trialField.delegate = self;
        _trialField.translatesAutoresizingMaskIntoConstraints = NO;
    } else {
        [_trialField removeFromSuperview];
    }
    _trialField.font = [UIFont systemFontOfSize:round(16.8 * s * 2.0) * 0.5 weight:UIFontWeightRegular];
    _trialField.text = savedText;
    _trialField.textColor = [self primaryTextColor];
    _trialField.tintColor = [self primaryTextColor];
    _trialField.attributedPlaceholder = [[NSAttributedString alloc]
        initWithString:@"点此试用，输入 qbwjcyx"
            attributes:@{NSForegroundColorAttributeName: [self placeholderColor]}];
    [trialCard addSubview:_trialField];

    // 3. Standalone Keyboard Settings Row + Keyboard Layout Selector Row ('26 键' / '九宫格')
    UIView *kbdSetRow = [self makeChevronRowWithTitle:@"键盘设置" action:@selector(openSystemSettings) scale:s];
    [_container addSubview:kbdSetRow];

    UIView *layoutRow = [[UIView alloc] initWithFrame:CGRectZero];
    layoutRow.translatesAutoresizingMaskIntoConstraints = NO;
    [_container addSubview:layoutRow];

    UILabel *layoutLbl = [[UILabel alloc] initWithFrame:CGRectZero];
    layoutLbl.text = @"键盘布局";
    layoutLbl.font = [UIFont systemFontOfSize:round(17.2 * s * 2.0) * 0.5 weight:UIFontWeightRegular];
    layoutLbl.textColor = [self primaryTextColor];
    layoutLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [layoutRow addSubview:layoutLbl];

    UIView *segTrack = [[UIView alloc] initWithFrame:CGRectZero];
    segTrack.backgroundColor = QPDualColor(0xE3E2DE, 0x252525);
    segTrack.layer.cornerRadius = round(8.0 * s);
    segTrack.layer.cornerCurve = kCACornerCurveContinuous;
    segTrack.translatesAutoresizingMaskIntoConstraints = NO;
    [layoutRow addSubview:segTrack];

    CGFloat segBtnW = round(68.0 * s);
    CGFloat segBtnH = round(27.0 * s);
    CGFloat segFontPt = round(13.8 * s * 2.0) * 0.5;

    UIButton *btn26 = [UIButton buttonWithType:UIButtonTypeCustom];
    btn26.tag = 0;
    btn26.accessibilityIdentifier = @"LayoutMode26Button";
    [btn26 setTitle:@"26 键" forState:UIControlStateNormal];
    btn26.titleLabel.font = [UIFont systemFontOfSize:segFontPt weight:UIFontWeightMedium];
    btn26.layer.cornerRadius = round(6.5 * s);
    btn26.layer.cornerCurve = kCACornerCurveContinuous;
    btn26.translatesAutoresizingMaskIntoConstraints = NO;
    [btn26 addTarget:self action:@selector(onLayoutModeTapped:) forControlEvents:UIControlEventTouchUpInside];
    [segTrack addSubview:btn26];
    _layout26Btn = btn26;

    UIButton *btn9 = [UIButton buttonWithType:UIButtonTypeCustom];
    btn9.tag = 1;
    btn9.accessibilityIdentifier = @"LayoutMode9Button";
    [btn9 setTitle:@"九宫格" forState:UIControlStateNormal];
    btn9.titleLabel.font = [UIFont systemFontOfSize:segFontPt weight:UIFontWeightMedium];
    btn9.layer.cornerRadius = round(6.5 * s);
    btn9.layer.cornerCurve = kCACornerCurveContinuous;
    btn9.translatesAutoresizingMaskIntoConstraints = NO;
    [btn9 addTarget:self action:@selector(onLayoutModeTapped:) forControlEvents:UIControlEventTouchUpInside];
    [segTrack addSubview:btn9];
    _layout9Btn = btn9;

    UIView *layoutDiv = [self makeHairlineDivider];
    [layoutRow addSubview:layoutDiv];

    [NSLayoutConstraint activateConstraints:@[
        [layoutRow.heightAnchor constraintEqualToConstant:round(49.0 * s)],
        [layoutLbl.leadingAnchor constraintEqualToAnchor:layoutRow.leadingAnchor constant:padX],
        [layoutLbl.centerYAnchor constraintEqualToAnchor:layoutRow.centerYAnchor],
        [segTrack.trailingAnchor constraintEqualToAnchor:layoutRow.trailingAnchor constant:-padX],
        [segTrack.centerYAnchor constraintEqualToAnchor:layoutRow.centerYAnchor],
        [segTrack.widthAnchor constraintEqualToConstant:segBtnW * 2.0 + 4.0],
        [segTrack.heightAnchor constraintEqualToConstant:segBtnH + 4.0],
        [btn26.leadingAnchor constraintEqualToAnchor:segTrack.leadingAnchor constant:2.0],
        [btn26.centerYAnchor constraintEqualToAnchor:segTrack.centerYAnchor],
        [btn26.widthAnchor constraintEqualToConstant:segBtnW],
        [btn26.heightAnchor constraintEqualToConstant:segBtnH],
        [btn9.trailingAnchor constraintEqualToAnchor:segTrack.trailingAnchor constant:-2.0],
        [btn9.centerYAnchor constraintEqualToAnchor:segTrack.centerYAnchor],
        [btn9.widthAnchor constraintEqualToConstant:segBtnW],
        [btn9.heightAnchor constraintEqualToConstant:segBtnH],
        [layoutDiv.leadingAnchor constraintEqualToAnchor:layoutRow.leadingAnchor constant:padX],
        [layoutDiv.trailingAnchor constraintEqualToAnchor:layoutRow.trailingAnchor constant:-padX],
        [layoutDiv.bottomAnchor constraintEqualToAnchor:layoutRow.bottomAnchor]
    ]];
    _displayedLayoutMode = QPSharedConfig.keyboardLayoutMode;
    [self applyLayoutSegmentVisuals];

    // 4. Keyboard Theme Section ('键盘主题')
    UILabel *themeHdr = [self makeSectionLabel:@"键盘主题" scale:s];
    [_container addSubview:themeHdr];

    UIControl *galleryBtn = [[UIControl alloc] initWithFrame:CGRectZero];
    galleryBtn.accessibilityIdentifier = @"ThemeGalleryButton";
    galleryBtn.accessibilityLabel = @"查看全部键盘主题";
    galleryBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [galleryBtn addTarget:self action:@selector(openThemeGallery) forControlEvents:UIControlEventTouchUpInside];
    [_container addSubview:galleryBtn];

    UILabel *themeValLbl = [[UILabel alloc] initWithFrame:CGRectZero];
    themeValLbl.font = [UIFont systemFontOfSize:round(14.0 * s * 2.0) * 0.5 weight:UIFontWeightRegular];
    themeValLbl.textColor = [self secondaryTextColor];
    themeValLbl.userInteractionEnabled = NO;
    themeValLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [galleryBtn addSubview:themeValLbl];
    _currentThemeValueLbl = themeValLbl;

    UIImageSymbolConfiguration *miniChevCfg = [UIImageSymbolConfiguration configurationWithPointSize:round(11.5 * s)
                                                                                              weight:UIFontWeightSemibold];
    UIImageView *miniChev = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"
                                                                       withConfiguration:miniChevCfg]];
    miniChev.tintColor = [self secondaryTextColor];
    miniChev.translatesAutoresizingMaskIntoConstraints = NO;
    [galleryBtn addSubview:miniChev];

    [NSLayoutConstraint activateConstraints:@[
        [themeValLbl.leadingAnchor constraintEqualToAnchor:galleryBtn.leadingAnchor],
        [themeValLbl.centerYAnchor constraintEqualToAnchor:galleryBtn.centerYAnchor],
        [miniChev.leadingAnchor constraintEqualToAnchor:themeValLbl.trailingAnchor constant:4.0],
        [miniChev.trailingAnchor constraintEqualToAnchor:galleryBtn.trailingAnchor],
        [miniChev.centerYAnchor constraintEqualToAnchor:galleryBtn.centerYAnchor],
        [galleryBtn.heightAnchor constraintEqualToConstant:round(28.0 * s)]
    ]];

    UIScrollView *themeStrip = [[UIScrollView alloc] initWithFrame:CGRectZero];
    themeStrip.accessibilityIdentifier = @"ThemeHorizontalStrip";
    themeStrip.showsHorizontalScrollIndicator = NO;
    themeStrip.showsVerticalScrollIndicator = NO;
    themeStrip.alwaysBounceHorizontal = YES;
    themeStrip.delaysContentTouches = NO;
    themeStrip.canCancelContentTouches = YES;
    themeStrip.translatesAutoresizingMaskIntoConstraints = NO;
    QPDisableEdgeEffects(themeStrip);
    [_container addSubview:themeStrip];
    _themeStrip = themeStrip;

    CGFloat tCardW = round(142.0 * s);
    CGFloat tPreviewH = round((tCardW - round(12.0 * s)) * (260.0 / 393.0));
    CGFloat tCardH = tPreviewH + round(33.0 * s);
    CGFloat tGap = round(10.5 * s);

    NSArray<NSString *> *allThemes = [QPKeyboardTheme availableThemeIdentifiers];
    UIView *prevCard = nil;
    for (NSUInteger i = 0; i < allThemes.count; ++i) {
        NSString *ident = allThemes[i];
        NSString *tName = [QPKeyboardTheme displayNameForIdentifier:ident];
        UIImage *preview = [self previewImageForTheme:ident dark:dark];
        QPThemeCardControl *card = [[QPThemeCardControl alloc] initWithIdentifier:ident
                                                                            title:tName
                                                                     previewImage:preview
                                                                            scale:s];
        [card addTarget:self action:@selector(onThemeCardTapped:) forControlEvents:UIControlEventTouchUpInside];
        [themeStrip addSubview:card];
        [_themeCards addObject:card];

        [NSLayoutConstraint activateConstraints:@[
            [card.topAnchor constraintEqualToAnchor:themeStrip.contentLayoutGuide.topAnchor],
            [card.bottomAnchor constraintEqualToAnchor:themeStrip.contentLayoutGuide.bottomAnchor],
            [card.widthAnchor constraintEqualToConstant:tCardW],
            [card.heightAnchor constraintEqualToConstant:tCardH],
            prevCard ? [card.leadingAnchor constraintEqualToAnchor:prevCard.trailingAnchor constant:tGap]
                     : [card.leadingAnchor constraintEqualToAnchor:themeStrip.contentLayoutGuide.leadingAnchor
                                                          constant:cardInset]
        ]];
        prevCard = card;
    }
    if (prevCard) {
        [prevCard.trailingAnchor constraintEqualToAnchor:themeStrip.contentLayoutGuide.trailingAnchor
                                                constant:-cardInset].active = YES;
    }
    [self refreshThemeCardSelectionInPlace:NO];
    (void)[QPKeyboardTheme currentThemeForDark:dark];

    // 5. Input Section ('输入')
    UILabel *inputHdr = [self makeSectionLabel:@"输入" scale:s];
    [_container addSubview:inputHdr];

    UIView *rSmart = [self makeToggleRowWithTitle:@"智能选词" on:QPSharedConfig.smartRankingEnabled tag:100 scale:s];
    UIView *rCorr  = [self makeToggleRowWithTitle:@"拼音纠错" on:QPSharedConfig.correctionsEnabled tag:101 scale:s];
    UIView *rPred  = [self makeToggleRowWithTitle:@"下一词联想" on:QPSharedConfig.predictionsEnabled tag:102 scale:s];
    UIView *rSpace = [self makeToggleRowWithTitle:@"双击空格输入句号" on:QPSharedConfig.doubleSpacePeriodEnabled tag:103 scale:s];
    UIView *rHapt  = [self makeToggleRowWithTitle:@"按键触感震动" on:QPSharedConfig.hapticsEnabled tag:104 scale:s];
    for (UIView *r in @[rSmart, rCorr, rPred, rSpace, rHapt]) [_container addSubview:r];

    // 6. Privacy Section ('隐私')
    UILabel *privHdr = [self makeSectionLabel:@"隐私" scale:s];
    [_container addSubview:privHdr];

    UIView *rPause = [self makeToggleRowWithTitle:@"暂停本机词频学习" on:QPSharedConfig.learningPaused tag:200 scale:s];
    UIView *rClear = [self makeChevronRowWithTitle:@"清空个人学习词库" action:@selector(confirmClearLearnedWords:) scale:s];
    [_container addSubview:rPause];
    [_container addSubview:rClear];

    // 7. Footer: [ 🔒 本机离线处理 · 无需联网                           1.2.2 ]
    UIImageSymbolConfiguration *lockCfg = [UIImageSymbolConfiguration configurationWithPointSize:round(13.5 * s)
                                                                                          weight:UIFontWeightRegular];
    UIImageView *lockIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"lock"
                                                                       withConfiguration:lockCfg]];
    lockIcon.tintColor = [self secondaryTextColor];
    lockIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [_container addSubview:lockIcon];

    UIFont *footFont = [UIFont systemFontOfSize:round(13.8 * s * 2.0) * 0.5 weight:UIFontWeightRegular];
    UILabel *footLeft = [[UILabel alloc] initWithFrame:CGRectZero];
    footLeft.text = @"本机离线处理 · 无需联网";
    footLeft.font = footFont;
    footLeft.textColor = [self secondaryTextColor];
    footLeft.translatesAutoresizingMaskIntoConstraints = NO;
    [_container addSubview:footLeft];

    NSString *ver = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"1.4.0";
    UILabel *footVer = [[UILabel alloc] initWithFrame:CGRectZero];
    footVer.text = ver;
    footVer.font = [UIFont monospacedDigitSystemFontOfSize:round(13.8 * s * 2.0) * 0.5 weight:UIFontWeightRegular];
    footVer.textColor = [self secondaryTextColor];
    footVer.translatesAutoresizingMaskIntoConstraints = NO;
    [_container addSubview:footVer];

    [NSLayoutConstraint activateConstraints:@[
        // Header
        [logoBox.leadingAnchor constraintEqualToAnchor:_container.leadingAnchor constant:cardInset + 1.0],
        [logoBox.topAnchor constraintEqualToAnchor:_container.topAnchor constant:round(20.0 * s)],
        [logoBox.widthAnchor constraintEqualToConstant:logoSize],
        [logoBox.heightAnchor constraintEqualToConstant:logoSize],
        logoImgView ? [logoImgView.centerXAnchor constraintEqualToAnchor:logoBox.centerXAnchor]
                    : [logoGlyph.centerXAnchor constraintEqualToAnchor:logoBox.centerXAnchor],
        logoImgView ? [logoImgView.centerYAnchor constraintEqualToAnchor:logoBox.centerYAnchor]
                    : [logoGlyph.centerYAnchor constraintEqualToAnchor:logoBox.centerYAnchor],
        logoImgView ? [logoImgView.widthAnchor constraintEqualToConstant:logoSize]
                    : [logoBox.widthAnchor constraintEqualToConstant:logoSize],
        logoImgView ? [logoImgView.heightAnchor constraintEqualToConstant:logoSize]
                    : [logoBox.heightAnchor constraintEqualToConstant:logoSize],

        [titleLbl.leadingAnchor constraintEqualToAnchor:logoBox.trailingAnchor constant:round(14.5 * s)],
        [titleLbl.topAnchor constraintEqualToAnchor:logoBox.topAnchor constant:-1.0],
        [subLbl.leadingAnchor constraintEqualToAnchor:titleLbl.leadingAnchor],
        [subLbl.bottomAnchor constraintEqualToAnchor:logoBox.bottomAnchor constant:0.0],

        [statusLbl.trailingAnchor constraintEqualToAnchor:_container.trailingAnchor constant:-padX],
        [statusLbl.centerYAnchor constraintEqualToAnchor:logoBox.centerYAnchor],
        [statusDot.trailingAnchor constraintEqualToAnchor:statusLbl.leadingAnchor constant:-round(6.5 * s)],
        [statusDot.centerYAnchor constraintEqualToAnchor:statusLbl.centerYAnchor],
        [statusDot.widthAnchor constraintEqualToConstant:dotD],
        [statusDot.heightAnchor constraintEqualToConstant:dotD],

        // Trial Card
        [trialCard.topAnchor constraintEqualToAnchor:logoBox.bottomAnchor constant:round(24.0 * s)],
        [trialCard.leadingAnchor constraintEqualToAnchor:_container.leadingAnchor constant:cardInset],
        [trialCard.trailingAnchor constraintEqualToAnchor:_container.trailingAnchor constant:-cardInset],
        [trialCard.heightAnchor constraintEqualToConstant:cardH],

        [kbdIcon.leadingAnchor constraintEqualToAnchor:trialCard.leadingAnchor constant:round(15.5 * s)],
        [kbdIcon.centerYAnchor constraintEqualToAnchor:trialCard.centerYAnchor],
        [kbdIcon.widthAnchor constraintEqualToConstant:round(25.0 * s)],

        [vSep.leadingAnchor constraintEqualToAnchor:kbdIcon.trailingAnchor constant:round(12.5 * s)],
        [vSep.centerYAnchor constraintEqualToAnchor:trialCard.centerYAnchor],
        [vSep.widthAnchor constraintEqualToConstant:0.9],
        [vSep.heightAnchor constraintEqualToConstant:round(20.0 * s)],

        [_trialField.leadingAnchor constraintEqualToAnchor:vSep.trailingAnchor constant:round(12.5 * s)],
        [_trialField.trailingAnchor constraintEqualToAnchor:trialCard.trailingAnchor constant:-round(12.0 * s)],
        [_trialField.centerYAnchor constraintEqualToAnchor:trialCard.centerYAnchor],
        [_trialField.heightAnchor constraintEqualToConstant:round(38.0 * s)],

        // Keyboard Settings Row + Layout Row
        [kbdSetRow.topAnchor constraintEqualToAnchor:trialCard.bottomAnchor constant:round(18.0 * s)],
        [kbdSetRow.leadingAnchor constraintEqualToAnchor:_container.leadingAnchor],
        [kbdSetRow.trailingAnchor constraintEqualToAnchor:_container.trailingAnchor],

        [layoutRow.topAnchor constraintEqualToAnchor:kbdSetRow.bottomAnchor],
        [layoutRow.leadingAnchor constraintEqualToAnchor:_container.leadingAnchor],
        [layoutRow.trailingAnchor constraintEqualToAnchor:_container.trailingAnchor],

        // Theme Section
        [themeHdr.topAnchor constraintEqualToAnchor:layoutRow.bottomAnchor constant:round(22.0 * s)],
        [themeHdr.leadingAnchor constraintEqualToAnchor:_container.leadingAnchor constant:padX],
        [galleryBtn.trailingAnchor constraintEqualToAnchor:_container.trailingAnchor constant:-padX],
        [galleryBtn.centerYAnchor constraintEqualToAnchor:themeHdr.centerYAnchor],

        [themeStrip.topAnchor constraintEqualToAnchor:themeHdr.bottomAnchor constant:round(10.0 * s)],
        [themeStrip.leadingAnchor constraintEqualToAnchor:_container.leadingAnchor],
        [themeStrip.trailingAnchor constraintEqualToAnchor:_container.trailingAnchor],
        [themeStrip.heightAnchor constraintEqualToConstant:tCardH],

        // Input Section
        [inputHdr.topAnchor constraintEqualToAnchor:themeStrip.bottomAnchor constant:round(24.0 * s)],
        [inputHdr.leadingAnchor constraintEqualToAnchor:_container.leadingAnchor constant:padX],

        [rSmart.topAnchor constraintEqualToAnchor:inputHdr.bottomAnchor constant:round(5.0 * s)],
        [rSmart.leadingAnchor constraintEqualToAnchor:_container.leadingAnchor],
        [rSmart.trailingAnchor constraintEqualToAnchor:_container.trailingAnchor],

        [rCorr.topAnchor constraintEqualToAnchor:rSmart.bottomAnchor],
        [rCorr.leadingAnchor constraintEqualToAnchor:_container.leadingAnchor],
        [rCorr.trailingAnchor constraintEqualToAnchor:_container.trailingAnchor],

        [rPred.topAnchor constraintEqualToAnchor:rCorr.bottomAnchor],
        [rPred.leadingAnchor constraintEqualToAnchor:_container.leadingAnchor],
        [rPred.trailingAnchor constraintEqualToAnchor:_container.trailingAnchor],

        [rSpace.topAnchor constraintEqualToAnchor:rPred.bottomAnchor],
        [rSpace.leadingAnchor constraintEqualToAnchor:_container.leadingAnchor],
        [rSpace.trailingAnchor constraintEqualToAnchor:_container.trailingAnchor],

        [rHapt.topAnchor constraintEqualToAnchor:rSpace.bottomAnchor],
        [rHapt.leadingAnchor constraintEqualToAnchor:_container.leadingAnchor],
        [rHapt.trailingAnchor constraintEqualToAnchor:_container.trailingAnchor],

        // Privacy Section
        [privHdr.topAnchor constraintEqualToAnchor:rHapt.bottomAnchor constant:round(25.0 * s)],
        [privHdr.leadingAnchor constraintEqualToAnchor:_container.leadingAnchor constant:padX],

        [rPause.topAnchor constraintEqualToAnchor:privHdr.bottomAnchor constant:round(5.0 * s)],
        [rPause.leadingAnchor constraintEqualToAnchor:_container.leadingAnchor],
        [rPause.trailingAnchor constraintEqualToAnchor:_container.trailingAnchor],

        [rClear.topAnchor constraintEqualToAnchor:rPause.bottomAnchor],
        [rClear.leadingAnchor constraintEqualToAnchor:_container.leadingAnchor],
        [rClear.trailingAnchor constraintEqualToAnchor:_container.trailingAnchor],

        // Footer
        [lockIcon.leadingAnchor constraintEqualToAnchor:_container.leadingAnchor constant:padX],
        [lockIcon.topAnchor constraintEqualToAnchor:rClear.bottomAnchor constant:round(30.0 * s)],
        [footLeft.leadingAnchor constraintEqualToAnchor:lockIcon.trailingAnchor constant:round(6.5 * s)],
        [footLeft.centerYAnchor constraintEqualToAnchor:lockIcon.centerYAnchor],
        [footVer.trailingAnchor constraintEqualToAnchor:_container.trailingAnchor constant:-padX],
        [footVer.centerYAnchor constraintEqualToAnchor:lockIcon.centerYAnchor],
        [footLeft.bottomAnchor constraintEqualToAnchor:_container.bottomAnchor constant:-round(26.0 * s)]
    ]];

    if (wasFirstResponder) {
        [_trialField becomeFirstResponder];
    }
    _rebuildingLayout = NO;
}

#pragma mark - Actions

- (void)onLayoutModeTapped:(UIButton *)sender {
    QPKeyboardLayoutMode nextMode = (sender.tag == 1) ? QPKeyboardLayout9Key : QPKeyboardLayout26Key;
    if (QPSharedConfig.keyboardLayoutMode == nextMode) return;
    UISelectionFeedbackGenerator *gen = [UISelectionFeedbackGenerator new];
    [gen selectionChanged];
    QPSharedConfig.keyboardLayoutMode = nextMode;
    [self refreshThemeCardSelectionInPlace:NO];
}

- (void)onThemeCardTapped:(QPThemeCardControl *)sender {
    UISelectionFeedbackGenerator *gen = [UISelectionFeedbackGenerator new];
    [gen selectionChanged];
    [self selectThemeWithIdentifier:sender.themeIdentifier scrollIntoView:YES];
}

- (void)openThemeGallery {
    __weak HomeViewController *weakSelf = self;
    QPThemeGalleryViewController *gallery = [[QPThemeGalleryViewController alloc]
        initWithPreviewProvider:^UIImage *(NSString *identifier, BOOL dark) {
            HomeViewController *strong = weakSelf;
            return strong ? [strong previewImageForTheme:identifier dark:dark] : nil;
        }];
    gallery.onSelectTheme = ^(NSString *identifier) {
        HomeViewController *strong = weakSelf;
        if (strong) [strong selectThemeWithIdentifier:identifier scrollIntoView:YES];
    };
    UISheetPresentationController *sheet = gallery.sheetPresentationController;
    if (sheet) {
        sheet.detents = @[UISheetPresentationControllerDetent.largeDetent,
                          UISheetPresentationControllerDetent.mediumDetent];
        sheet.prefersGrabberVisible = YES;
        sheet.preferredCornerRadius = 18.0;
    }
    [self presentViewController:gallery animated:YES completion:nil];
}

- (void)openSystemSettings {
    NSURL *url = [NSURL URLWithString:UIApplicationOpenSettingsURLString];
    if (url) [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
}

- (void)confirmClearLearnedWords:(UIView *)sender {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"清空个人学习词库？"
        message:@"将清除本机记录的全部常用词频与置顶偏好，此操作不可撤销。"
        preferredStyle:UIAlertControllerStyleActionSheet];
    [alert addAction:[UIAlertAction actionWithTitle:@"确认清空" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
            (void)action;
            LearnedWords *store = [QPSharedConfig openLearnedStore];
            [store erase];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    alert.popoverPresentationController.sourceView = sender ?: self.view;
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)onSwitchChanged:(QPMonochromeSwitch *)sender {
    switch (sender.tag) {
        case 100: QPSharedConfig.smartRankingEnabled = sender.isOn; break;
        case 101: QPSharedConfig.correctionsEnabled = sender.isOn; break;
        case 102: QPSharedConfig.predictionsEnabled = sender.isOn; break;
        case 103: QPSharedConfig.doubleSpacePeriodEnabled = sender.isOn; break;
        case 104: QPSharedConfig.hapticsEnabled = sender.isOn; break;
        case 200: QPSharedConfig.learningPaused = sender.isOn; break;
        default: break;
    }
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

@end
