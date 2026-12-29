#import "QPThemePickerView.h"

static UIColor *QPKbdSwatchHex(uint32_t hex) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0
                           green:((hex >> 8) & 0xFF) / 255.0
                            blue:(hex & 0xFF) / 255.0
                           alpha:1.0];
}

static void QPDrawMiniKeyboardKey(QPKeyboardTheme *theme,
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
        path.lineWidth = 0.8;
        [path stroke];
    }

    if (!label.length) return;
    if ([label isEqualToString:@"⌫"]) {
        UIImageSymbolConfiguration *scfg = [UIImageSymbolConfiguration configurationWithPointSize:19.0
                                                                                           weight:UIFontWeightMedium];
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
    CGFloat ptSize = (isConfirm || isSelect) ? 17.0 : (isFunction ? 15.5 : 22.0);
    UIFont *font = [theme fontOfSize:ptSize weight:UIFontWeightSemibold];
    NSDictionary *attrs = @{NSFontAttributeName: font, NSForegroundColorAttributeName: fg};
    CGSize sz = [label sizeWithAttributes:attrs];
    [label drawAtPoint:CGPointMake(CGRectGetMidX(f) - sz.width * 0.5,
                                   CGRectGetMidY(f) - sz.height * 0.5 + theme.keyLegendYOffset)
        withAttributes:attrs];
}

static void QPDrawMiniT9Key(QPKeyboardTheme *theme,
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
        path.lineWidth = 0.8;
        [path stroke];
    }
    UIFont *numFont = [theme fontOfSize:13.0 weight:UIFontWeightRegular];
    NSDictionary *numAttrs = @{
        NSFontAttributeName: numFont,
        NSForegroundColorAttributeName: [fg colorWithAlphaComponent:0.86]
    };
    CGSize numSz = [number sizeWithAttributes:numAttrs];
    BOOL cjk = (label.length > 0 && [label characterAtIndex:0] > 0x7F);
    UIFont *lblFont = [theme fontOfSize:(cjk ? 19.5 : 21.0) weight:UIFontWeightSemibold];
    NSDictionary *lblAttrs = @{NSFontAttributeName: lblFont, NSForegroundColorAttributeName: fg};
    CGSize lblSz = [label sizeWithAttributes:lblAttrs];
    CGFloat totalH = numSz.height + lblSz.height - 2.0;
    CGFloat topY = CGRectGetMidY(f) - totalH * 0.5 + theme.keyLegendYOffset;
    [number drawAtPoint:CGPointMake(CGRectGetMidX(f) - numSz.width * 0.5, topY) withAttributes:numAttrs];
    [label drawAtPoint:CGPointMake(CGRectGetMidX(f) - lblSz.width * 0.5, topY + numSz.height - 2.0)
        withAttributes:lblAttrs];
}

static void QPDrawMiniKeyboardChrome(QPKeyboardTheme *theme, CGContextRef ctx, CGFloat refW, CGFloat refH, CGFloat barInsetX) {
    [theme.keyboardBackground setFill];
    CGContextFillRect(ctx, CGRectMake(0, 0, refW, refH));
    if (theme.backgroundImage) {
        CGSize imgSz = theme.backgroundImage.size;
        CGFloat sc = MAX(refW / MAX(1.0, imgSz.width), refH / MAX(1.0, imgSz.height));
        CGFloat dw = imgSz.width * sc;
        CGFloat dh = imgSz.height * sc;
        [theme.backgroundImage drawInRect:CGRectMake((refW - dw) * 0.5, (refH - dh) * 0.5, dw, dh)];
    }

    CGRect barFrame = CGRectMake(barInsetX, 9.0, refW - barInsetX * 2.0, 40.0);
    if (theme.candidateImage) {
        [QPKeyboardTheme drawSliceImage:theme.candidateImage
                                 inRect:CGRectInset(barFrame, -1.0, -1.5)
                              aspectFit:NO
                            highlighted:NO
                              lightTint:NO];
    } else {
        UIBezierPath *bp = [UIBezierPath bezierPathWithRoundedRect:barFrame cornerRadius:7.5];
        [theme.candidateCardColor setFill];
        [bp fill];
        [theme.candidateCardBorderColor setStroke];
        bp.lineWidth = 0.9;
        [bp stroke];
    }
    NSString *sample = @"字在输入法";
    NSDictionary *candAttrs = @{
        NSFontAttributeName: [theme fontOfSize:20.5 weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: theme.candidatePrimaryTextColor
    };
    CGSize candSz = [sample sizeWithAttributes:candAttrs];
    [sample drawAtPoint:CGPointMake(CGRectGetMinX(barFrame) + 14.0,
                                    CGRectGetMidY(barFrame) - candSz.height * 0.5)
         withAttributes:candAttrs];
}

static UIImage *QPRenderMiniT9KeyboardPreview(NSString *identifier, BOOL dark) {
    @autoreleasepool {
        const CGFloat refW = 393.0, refH = 306.0, outW = 92.0, outH = 71.5;
        QPKeyboardTheme *theme = [QPKeyboardTheme themeWithIdentifier:identifier dark:dark];
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = 3.0;
        fmt.opaque = YES;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(outW, outH)
                                                                                   format:fmt];
        return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
            CGContextRef ctx = rctx.CGContext;
            CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
            CGContextScaleCTM(ctx, outW / refW, outH / refH);
            QPDrawMiniKeyboardChrome(theme, ctx, refW, refH, 6.0);

            CGFloat sidePad = 6.0, hGap = 4.0, vGap = 10.0, keyH = 51.0, sideW = 50.0;
            CGFloat t9W = (refW - 2.0 * sidePad - 2.0 * sideW - 4.0 * hGap) / 3.0;
            CGFloat y0 = 60.0;
            NSArray<NSArray<NSString *> *> *t9Labels = @[
                @[@"1", @"符号", @"2", @"ABC", @"3", @"DEF"],
                @[@"4", @"GHI", @"5", @"JKL", @"6", @"MNO"],
                @[@"7", @"PQRS", @"8", @"TUV", @"9", @"WXYZ"]
            ];
            NSArray<NSString *> *leftFn = @[@"分词", @"，", @"。"];
            NSArray<NSString *> *rightFn = @[@"⌫", @"？", @"！"];
            for (NSUInteger r = 0; r < 3; ++r) {
                CGFloat yr = y0 + r * (keyH + vGap);
                QPDrawMiniKeyboardKey(theme, CGRectMake(sidePad, yr, sideW, keyH), leftFn[r], YES, NO, NO);
                for (NSUInteger c = 0; c < 3; ++c) {
                    CGFloat xc = sidePad + sideW + hGap + c * (t9W + hGap);
                    QPDrawMiniT9Key(theme, CGRectMake(xc, yr, t9W, keyH),
                                    t9Labels[r][c * 2], t9Labels[r][c * 2 + 1]);
                }
                QPDrawMiniKeyboardKey(theme, CGRectMake(refW - sidePad - sideW, yr, sideW, keyH), rightFn[r], YES, NO, NO);
            }

            CGFloat y3 = y0 + 3.0 * (keyH + vGap);
            CGFloat modeW = 57.0, langW = 57.0, retW = 86.0;
            CGFloat curX = sidePad;
            QPDrawMiniKeyboardKey(theme, CGRectMake(curX, y3, modeW, keyH), @"123", YES, NO, NO);
            curX += modeW + hGap;
            CGFloat spaceW = refW - curX - (langW + hGap + retW + sidePad) - hGap;
            QPDrawMiniKeyboardKey(theme, CGRectMake(curX, y3, spaceW, keyH), @"选词", NO, YES, NO);
            curX += spaceW + hGap;
            QPDrawMiniKeyboardKey(theme, CGRectMake(curX, y3, langW, keyH), @"中/英", YES, NO, NO);
            curX += langW + hGap;
            QPDrawMiniKeyboardKey(theme, CGRectMake(curX, y3, refW - sidePad - curX, keyH), @"确认", NO, NO, YES);
        }];
    }
}

// Generates a crisp @3x scaled-down full-keyboard miniature preview (393x306 -> 92x71.5pt = 276x215px).
static UIImage *QPRenderMiniFullKeyboardPreview(NSString *identifier, BOOL dark) {
    @autoreleasepool {
        const CGFloat refW = 393.0, refH = 306.0, outW = 92.0, outH = 71.5;
        QPKeyboardTheme *theme = [QPKeyboardTheme themeWithIdentifier:identifier dark:dark];
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = 3.0;
        fmt.opaque = YES;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(outW, outH)
                                                                                   format:fmt];
        return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
            CGContextRef ctx = rctx.CGContext;
            CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
            CGContextScaleCTM(ctx, outW / refW, outH / refH);
            QPDrawMiniKeyboardChrome(theme, ctx, refW, refH, 8.0);

            CGFloat sidePad = 8.0, hGap = 4.8, vGap = 12.0, keyH = 49.0;
            CGFloat unitW = (refW - 2.0 * sidePad - 9.0 * hGap) / 10.0;
            CGFloat y0 = 61.0;

            NSArray<NSString *> *r1 = @[@"Q",@"W",@"E",@"R",@"T",@"Y",@"U",@"I",@"O",@"P"];
            for (NSUInteger i = 0; i < r1.count; ++i) {
                CGRect kf = CGRectMake(sidePad + i * (unitW + hGap), y0, unitW, keyH);
                QPDrawMiniKeyboardKey(theme, kf, r1[i], NO, NO, NO);
            }

            NSArray<NSString *> *r2 = @[@"A",@"S",@"D",@"F",@"G",@"H",@"J",@"K",@"L"];
            CGFloat y1 = y0 + keyH + vGap;
            CGFloat r2Gap = hGap + 0.25;
            CGFloat r2W = r2.count * unitW + (r2.count - 1) * r2Gap;
            CGFloat r2X = (refW - r2W) * 0.5;
            for (NSUInteger i = 0; i < r2.count; ++i) {
                CGRect kf = CGRectMake(r2X + i * (unitW + r2Gap), y1, unitW, keyH);
                QPDrawMiniKeyboardKey(theme, kf, r2[i], NO, NO, NO);
            }

            NSArray<NSString *> *r3 = @[@"Z",@"X",@"C",@"V",@"B",@"N",@"M"];
            CGFloat y2 = y1 + keyH + vGap;
            CGFloat modW = round(refW * 0.1231);
            QPDrawMiniKeyboardKey(theme, CGRectMake(sidePad, y2, modW, keyH), @"分词", YES, NO, NO);
            CGFloat r3Gap = hGap + 0.5;
            CGFloat r3KeyW = unitW + 0.3;
            CGFloat r3W = r3.count * r3KeyW + (r3.count - 1) * r3Gap;
            CGFloat r3X = (refW - r3W) * 0.5;
            for (NSUInteger i = 0; i < r3.count; ++i) {
                CGRect kf = CGRectMake(r3X + i * (r3KeyW + r3Gap), y2, r3KeyW, keyH);
                QPDrawMiniKeyboardKey(theme, kf, r3[i], NO, NO, NO);
            }
            QPDrawMiniKeyboardKey(theme, CGRectMake(refW - sidePad - modW, y2, modW, keyH), @"⌫", YES, NO, NO);

            CGFloat y3 = y2 + keyH + vGap;
            CGFloat r4Gap = 5.5;
            CGFloat langW = round(refW * 0.1340);
            CGFloat retW = round(refW * 0.2270);
            CGFloat curX = sidePad;
            QPDrawMiniKeyboardKey(theme, CGRectMake(curX, y3, modW, keyH), @"123", YES, NO, NO);
            curX += modW + r4Gap;
            CGFloat spaceW = refW - curX - (langW + r4Gap + retW + sidePad) - r4Gap;
            QPDrawMiniKeyboardKey(theme, CGRectMake(curX, y3, spaceW, keyH), @"选词", NO, YES, NO);
            curX += spaceW + r4Gap;
            QPDrawMiniKeyboardKey(theme, CGRectMake(curX, y3, langW, keyH), @"中/英", YES, NO, NO);
            curX += langW + r4Gap;
            QPDrawMiniKeyboardKey(theme, CGRectMake(curX, y3, refW - sidePad - curX, keyH), @"确认", NO, NO, YES);
        }];
    }
}

enum { QPThemeCellImageTag = 10, QPThemeCellLabelTag = 14 };

@implementation QPThemePickerView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.opaque = NO;
        self.accessibilityIdentifier = @"kbd_theme_picker";
    }
    return self;
}

- (void)reloadWithTheme:(QPKeyboardTheme *)theme
       activeIdentifier:(NSString *)activeID
                 t9Mode:(BOOL)isT9Mode
             systemDark:(BOOL)sysDark {
    for (UIView *sub in self.subviews) [sub removeFromSuperview];

    NSArray<NSString *> *ids = [QPKeyboardTheme availableThemeIdentifiers];
    // Pre-render 7 compact @3x miniature thumbnails (~0.21 MiB each), then restore active theme cache.
    NSMutableArray<UIImage *> *thumbs = [NSMutableArray arrayWithCapacity:ids.count];
    for (NSString *tid in ids) {
        UIImage *img = isT9Mode ? QPRenderMiniT9KeyboardPreview(tid, sysDark)
                                : QPRenderMiniFullKeyboardPreview(tid, sysDark);
        [thumbs addObject:img ?: [UIImage new]];
    }
    [QPKeyboardTheme purgeMemoryCache];
    (void)[QPKeyboardTheme themeWithIdentifier:activeID dark:sysDark];

    UIColor *cardBg = theme.dark ? QPKbdSwatchHex(0x1E1E1E) : QPKbdSwatchHex(0xFFFFFF);
    UIColor *primaryCol = theme.dark ? QPKbdSwatchHex(0xF0F0F0) : QPKbdSwatchHex(0x181818);
    UIColor *secondaryCol = theme.dark ? QPKbdSwatchHex(0xA4A4A4) : QPKbdSwatchHex(0x5E5D5A);
    UIColor *activeBorder = theme.dark ? QPKbdSwatchHex(0xF2F2F2) : QPKbdSwatchHex(0x181818);
    UIColor *idleBorder = theme.dark ? [UIColor colorWithWhite:1.0 alpha:0.15]
                                     : [UIColor colorWithWhite:0.0 alpha:0.11];

    NSUInteger totalCells = ids.count + 1; // 7 themes + 1 "返回键盘" cell = compact 4x2 grid
    for (NSUInteger i = 0; i < totalCells; ++i) {
        UIControl *cell = [[UIControl alloc] initWithFrame:CGRectZero];
        cell.layer.cornerRadius = 9.0;
        cell.layer.cornerCurve = kCACornerCurveContinuous;
        cell.clipsToBounds = YES;

        if (i < ids.count) {
            NSString *tid = ids[i];
            BOOL isSelected = [tid isEqualToString:activeID];

            cell.backgroundColor = cardBg;
            cell.layer.borderWidth = isSelected ? 1.9 : 0.7;
            cell.layer.borderColor = (isSelected ? activeBorder : idleBorder).CGColor;
            cell.tag = (NSInteger)i;
            cell.isAccessibilityElement = YES;
            cell.accessibilityLabel = [QPKeyboardTheme displayNameForIdentifier:tid];
            cell.accessibilityIdentifier = [NSString stringWithFormat:@"in_kbd_theme_%@", tid];
            [cell addTarget:self action:@selector(handleThemeCellTap:) forControlEvents:UIControlEventTouchUpInside];

            UIImageView *iv = [[UIImageView alloc] initWithImage:thumbs[i]];
            iv.tag = QPThemeCellImageTag;
            iv.contentMode = UIViewContentModeScaleAspectFill;
            iv.layer.cornerRadius = 5.5;
            iv.layer.cornerCurve = kCACornerCurveContinuous;
            iv.layer.borderWidth = 0.4;
            iv.layer.borderColor = (theme.dark ? [UIColor colorWithWhite:1.0 alpha:0.10]
                                               : [UIColor colorWithWhite:0.0 alpha:0.08]).CGColor;
            iv.clipsToBounds = YES;
            iv.userInteractionEnabled = NO;
            [cell addSubview:iv];

            UILabel *titleLbl = [[UILabel alloc] initWithFrame:CGRectZero];
            titleLbl.tag = QPThemeCellLabelTag;
            titleLbl.text = [QPKeyboardTheme displayNameForIdentifier:tid];
            titleLbl.font = [UIFont systemFontOfSize:11.8 weight:isSelected ? UIFontWeightSemibold : UIFontWeightMedium];
            titleLbl.textColor = isSelected ? primaryCol : secondaryCol;
            titleLbl.textAlignment = NSTextAlignmentCenter;
            titleLbl.adjustsFontSizeToFitWidth = YES;
            titleLbl.minimumScaleFactor = 0.82;
            titleLbl.userInteractionEnabled = NO;
            [cell addSubview:titleLbl];
        } else {
            cell.backgroundColor = theme.isTextured
                                 ? [theme.systemKeyColor colorWithAlphaComponent:0.90]
                                 : theme.systemKeyColor;
            cell.layer.borderWidth = 0.7;
            cell.layer.borderColor = idleBorder.CGColor;
            cell.tag = -1;
            cell.isAccessibilityElement = YES;
            cell.accessibilityLabel = @"返回键盘";
            cell.accessibilityIdentifier = @"in_kbd_theme_close";
            [cell addTarget:self action:@selector(handleCloseTap) forControlEvents:UIControlEventTouchUpInside];

            UILabel *backLbl = [[UILabel alloc] initWithFrame:CGRectZero];
            backLbl.tag = QPThemeCellLabelTag;
            backLbl.text = @"返回键盘";
            backLbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
            backLbl.textColor = theme.systemKeyTextColor;
            backLbl.textAlignment = NSTextAlignmentCenter;
            backLbl.userInteractionEnabled = NO;
            [cell addSubview:backLbl];
        }
        [self addSubview:cell];
    }
    [self setNeedsLayout];
    [self layoutIfNeeded];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (!self.subviews.count) return;
    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    if (W < 40.0 || H < 40.0) return;

    CGFloat padX = 8.0, padTop = 4.0, padBottom = 8.0, gapX = 7.0, gapY = 7.0;
    CGFloat centerFoldExtra = 0.0;
#if defined(__IPHONE_27_1) && __IPHONE_OS_VERSION_MAX_ALLOWED >= 270100
    if (@available(iOS 27.1, *)) {
        NSArray<UIViewReservedRegion *> *divs =
            [self reservedRegionsOfKind:[UIViewReservedRegionKind divisionRegionKind]];
        for (UIViewReservedRegion *r in divs) {
            if (r.isActive && r.frame.size.height >= H * 0.4 &&
                CGRectGetMidX(r.frame) > W * 0.30 && CGRectGetMidX(r.frame) < W * 0.70) {
                centerFoldExtra = MAX(centerFoldExtra, CGRectGetWidth(r.frame) + 12.0);
            }
        }
    }
#endif
    BOOL isDuoUnfoldedWide = (centerFoldExtra > 0.0) ||
                             (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone &&
                              W >= 800.0 && H >= 195.0 && H < 250.0);
    if (isDuoUnfoldedWide && centerFoldExtra < 44.0) {
        centerFoldExtra = 44.0;
    }
    CGFloat baseGridW = (W > H * 2.45) ? round(H * 2.38) : W;
    CGFloat gridW = MIN(W, baseGridW + centerFoldExtra);
    CGFloat startX = round((W - gridW) * 0.5) + padX;
    CGFloat cellW = floor((gridW - centerFoldExtra - padX * 2.0 - gapX * 3.0) / 4.0);
    CGFloat cellH = floor((H - padTop - padBottom - gapY) / 2.0);

    NSArray<UIView *> *cells = self.subviews;
    for (NSUInteger i = 0; i < cells.count; ++i) {
        UIView *cell = cells[i];
        NSUInteger row = i / 4;
        NSUInteger col = i % 4;
        CGFloat x = startX + col * (cellW + gapX) + (col >= 2 ? centerFoldExtra : 0.0);
        CGFloat y = padTop + row * (cellH + gapY);
        cell.frame = CGRectMake(x, y, cellW, cellH);

        UIView *iv = [cell viewWithTag:QPThemeCellImageTag];
        UILabel *titleLbl = (UILabel *)[cell viewWithTag:QPThemeCellLabelTag];
        if (iv) {
            CGFloat inset = 4.5;
            CGFloat footerH = 24.0;
            CGFloat imgH = MAX(32.0, cellH - inset - footerH);
            iv.frame = CGRectMake(inset, inset, MAX(20.0, cellW - inset * 2.0), imgH);
            titleLbl.frame = CGRectMake(3.0, cellH - footerH, MAX(10.0, cellW - 6.0), footerH - 1.0);
        } else if (titleLbl) {
            titleLbl.frame = cell.bounds;
        }
    }
}

- (void)handleThemeCellTap:(UIControl *)sender {
    NSArray<NSString *> *ids = [QPKeyboardTheme availableThemeIdentifiers];
    if (sender.tag < 0 || (NSUInteger)sender.tag >= ids.count) return;
    if (self.onSelectTheme) self.onSelectTheme(ids[(NSUInteger)sender.tag]);
}

- (void)handleCloseTap {
    if (self.onClose) self.onClose();
}

@end
