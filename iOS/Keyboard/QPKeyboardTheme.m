#import "QPKeyboardTheme.h"
#import "QPSharedConfig.h"
#import <ImageIO/ImageIO.h>
#import <malloc/malloc.h>
#import <objc/runtime.h>

@interface QPSlicedCaps : NSObject {
@public
    CGImageRef leftCG;
    CGImageRef midCG;
    CGImageRef rightCG;
    CGFloat capFrac;
}
@end

@implementation QPSlicedCaps
- (void)dealloc {
    if (leftCG) CGImageRelease(leftCG);
    if (midCG) CGImageRelease(midCG);
    if (rightCG) CGImageRelease(rightCG);
}
@end

static const void *kQPSlicedCapsKey = &kQPSlicedCapsKey;

static QPSlicedCaps *cachedSlicesForImage(UIImage *img) {
    if (!img) return nil;
    QPSlicedCaps *caps = objc_getAssociatedObject(img, kQPSlicedCapsKey);
    if (caps) return caps;
    CGImageRef cg = img.CGImage;
    if (!cg) return nil;
    CGFloat pxW = (CGFloat)CGImageGetWidth(cg);
    CGFloat pxH = (CGFloat)CGImageGetHeight(cg);
    if (pxW < 4.0 || pxH < 2.0) return nil;

    CGFloat capPx = (pxW > pxH * 1.65) ? round(MIN(pxW * 0.35, pxH * 0.56)) : round(pxW * 0.35);
    CGFloat leftPx = MAX(1.0, capPx);
    CGFloat rightPx = MAX(1.0, capPx);
    CGFloat midPx = MAX(1.0, pxW - leftPx - rightPx);

    caps = [QPSlicedCaps new];
    caps->capFrac = leftPx / pxW;
    caps->leftCG = CGImageCreateWithImageInRect(cg, CGRectMake(0, 0, leftPx, pxH));
    caps->midCG = CGImageCreateWithImageInRect(cg, CGRectMake(leftPx, 0, midPx, pxH));
    caps->rightCG = CGImageCreateWithImageInRect(cg, CGRectMake(pxW - rightPx, 0, rightPx, pxH));
    objc_setAssociatedObject(img, kQPSlicedCapsKey, caps, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return caps;
}

static UIColor *rgbHex(uint32_t hex, CGFloat alpha) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0
                           green:((hex >> 8) & 0xFF) / 255.0
                            blue:(hex & 0xFF) / 255.0
                           alpha:alpha];
}

static NSString *resolveThemesRootDirectory(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSBundle *clsBundle = [NSBundle bundleForClass:QPKeyboardTheme.class];
    NSBundle *mainBundle = NSBundle.mainBundle;

    NSMutableArray<NSString *> *candidates = [NSMutableArray arrayWithCapacity:6];
    if (clsBundle.bundlePath.length) {
        [candidates addObject:[clsBundle.bundlePath stringByAppendingPathComponent:@"QingPinData/Themes"]];
        [candidates addObject:[clsBundle.bundlePath stringByAppendingPathComponent:@"Themes"]];
    }
    if (mainBundle.bundlePath.length) {
        [candidates addObject:[mainBundle.bundlePath stringByAppendingPathComponent:@"QingPinData/Themes"]];
        [candidates addObject:[mainBundle.bundlePath stringByAppendingPathComponent:@"Themes"]];
    }
    if (mainBundle.builtInPlugInsPath.length) {
        [candidates addObject:[mainBundle.builtInPlugInsPath
            stringByAppendingPathComponent:@"QingPinKeyboard.appex/QingPinData/Themes"]];
        [candidates addObject:[mainBundle.builtInPlugInsPath
            stringByAppendingPathComponent:@"QingPinKeyboard.appex/Themes"]];
    }
    for (NSString *dir in candidates) {
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:dir isDirectory:&isDir] && isDir) return dir;
    }
    return nil;
}

static UIImage *loadUncachedPNG(NSString *themeDir, NSString *filename, CGFloat maxPixelHeight) {
    if (!themeDir.length) return nil;
    @autoreleasepool {
        NSString *path = [themeDir stringByAppendingPathComponent:filename];
        NSURL *url = [NSURL fileURLWithPath:path];
        NSDictionary *srcOpts = @{(__bridge NSString *)kCGImageSourceShouldCache: @NO};
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url,
                                                          (__bridge CFDictionaryRef)srcOpts);
        if (!src) return nil;

        size_t srcW = 0, srcH = 0;
        CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
        if (props) {
            NSNumber *wNum = ((__bridge NSDictionary *)props)[(__bridge NSString *)kCGImagePropertyPixelWidth];
            NSNumber *hNum = ((__bridge NSDictionary *)props)[(__bridge NSString *)kCGImagePropertyPixelHeight];
            srcW = (size_t)MAX(0, wNum.integerValue);
            srcH = (size_t)MAX(0, hNum.integerValue);
            CFRelease(props);
        }

        CGFloat scale = 1.0;
        if (srcH > 0 && maxPixelHeight > 0.0 && (CGFloat)srcH > maxPixelHeight) {
            scale = maxPixelHeight / (CGFloat)srcH;
        }

        CGImageRef decoded = NULL;
        if (srcW > 0 && srcH > 0 && scale < 1.0) {
            size_t targetMax = MAX((size_t)2, (size_t)llround((CGFloat)MAX(srcW, srcH) * scale));
            NSDictionary *thumbOpts = @{
                (__bridge NSString *)kCGImageSourceShouldCache: @NO,
                (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
                (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(targetMax),
            };
            decoded = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)thumbOpts);
        }
        if (!decoded) {
            decoded = CGImageSourceCreateImageAtIndex(src, 0, (__bridge CFDictionaryRef)srcOpts);
        }
        CFRelease(src);
        if (!decoded) return nil;

        if (srcW == 0 || srcH == 0) {
            srcW = CGImageGetWidth(decoded);
            srcH = CGImageGetHeight(decoded);
            if (srcW == 0 || srcH == 0) {
                CGImageRelease(decoded);
                return nil;
            }
            if (maxPixelHeight > 0.0 && (CGFloat)srcH > maxPixelHeight) {
                scale = maxPixelHeight / (CGFloat)srcH;
            }
        }
        size_t dstW = MAX((size_t)2, (size_t)llround((CGFloat)srcW * scale));
        size_t dstH = MAX((size_t)2, (size_t)llround((CGFloat)srcH * scale));

        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef bm = CGBitmapContextCreate(NULL, dstW, dstH, 8, dstW * 4, cs,
                                                (CGBitmapInfo)kCGImageAlphaPremultipliedFirst |
                                                kCGBitmapByteOrder32Little);
        CGColorSpaceRelease(cs);
        if (!bm) {
            CGImageRelease(decoded);
            return nil;
        }
        CGContextSetInterpolationQuality(bm, kCGInterpolationHigh);
        CGContextDrawImage(bm, CGRectMake(0, 0, (CGFloat)dstW, (CGFloat)dstH), decoded);
        CGImageRelease(decoded);

        CGImageRef compact = CGBitmapContextCreateImage(bm);
        CGContextRelease(bm);
        if (!compact) return nil;
        UIImage *result = [UIImage imageWithCGImage:compact scale:1.0 orientation:UIImageOrientationUp];
        CGImageRelease(compact);
        return result;
    }
}

static CGFloat alignToDevicePixelX(CGContextRef ctx, CGFloat x) {
    CGPoint dev = CGContextConvertPointToDeviceSpace(ctx, CGPointMake(x, 0.0));
    dev.x = round(dev.x);
    return CGContextConvertPointToUserSpace(ctx, dev).x;
}

static void drawCGImageInUIKitRect(CGContextRef ctx, CGImageRef cg, CGRect dst) {
    if (!cg || CGRectIsEmpty(dst)) return;
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, CGRectGetMinX(dst), CGRectGetMaxY(dst));
    CGContextScaleCTM(ctx, 1.0, -1.0);
    CGContextDrawImage(ctx, CGRectMake(0.0, 0.0, CGRectGetWidth(dst), CGRectGetHeight(dst)), cg);
    CGContextRestoreGState(ctx);
}

static void drawHorizontalThreeSlice(CGContextRef ctx, UIImage *img, CGRect dst, BOOL aspectFit) {
    CGImageRef cg = img.CGImage;
    if (!cg) return;
    CGFloat pxW = (CGFloat)CGImageGetWidth(cg);
    CGFloat pxH = (CGFloat)CGImageGetHeight(cg);
    if (pxW < 4.0 || pxH < 2.0 || CGRectIsEmpty(dst)) return;

    CGFloat naturalW = CGRectGetHeight(dst) * (pxW / pxH);
    if (aspectFit && CGRectGetWidth(dst) <= naturalW * 1.15) {
        CGFloat scale = MIN(CGRectGetWidth(dst) / pxW, CGRectGetHeight(dst) / pxH);
        CGFloat w = pxW * scale;
        CGFloat h = pxH * scale;
        CGRect fit = CGRectMake(CGRectGetMidX(dst) - w * 0.5,
                                CGRectGetMidY(dst) - h * 0.5,
                                w, h);
        drawCGImageInUIKitRect(ctx, cg, fit);
        return;
    }

    if (CGRectGetWidth(dst) >= naturalW * 0.90 && CGRectGetWidth(dst) <= naturalW * 1.10) {
        drawCGImageInUIKitRect(ctx, cg, dst);
        return;
    }

    // Reuse pre-sliced 3-cap sub-images attached to UIImage: zero per-frame CGImageCreateWithImageInRect
    // allocations while keeping left/right 35% end-caps (including Washi folded corner) unstretched.
    QPSlicedCaps *caps = cachedSlicesForImage(img);
    if (!caps) {
        drawCGImageInUIKitRect(ctx, cg, dst);
        return;
    }
    CGFloat capW = MIN(CGRectGetWidth(dst) * 0.45, naturalW * caps->capFrac);
    CGFloat x0 = CGRectGetMinX(dst);
    CGFloat x3 = CGRectGetMaxX(dst);
    CGFloat x1 = alignToDevicePixelX(ctx, x0 + capW);
    CGFloat x2 = alignToDevicePixelX(ctx, x3 - capW);
    CGFloat y = CGRectGetMinY(dst);
    CGFloat h = CGRectGetHeight(dst);

    if (caps->leftCG) {
        drawCGImageInUIKitRect(ctx, caps->leftCG, CGRectMake(x0, y, MAX(1.0, x1 - x0), h));
    }
    if (caps->midCG && x2 > x1) {
        drawCGImageInUIKitRect(ctx, caps->midCG, CGRectMake(x1, y, x2 - x1, h));
    }
    if (caps->rightCG) {
        drawCGImageInUIKitRect(ctx, caps->rightCG, CGRectMake(x2, y, MAX(1.0, x3 - x2), h));
    }
}

@implementation QPKeyboardTheme

+ (NSArray<NSString *> *)availableThemeIdentifiers {
    return @[@"default", @"Typewriter", @"Mechanical", @"Pebble", @"LiquidGlass", @"Washi", @"Timber"];
}

+ (NSString *)displayNameForIdentifier:(NSString *)identifier {
    if ([identifier isEqualToString:@"Typewriter"]) return @"复古打字机";
    if ([identifier isEqualToString:@"Mechanical"]) return @"机械键盘";
    if ([identifier isEqualToString:@"Pebble"]) return @"鹅卵石";
    if ([identifier isEqualToString:@"LiquidGlass"]) return @"液态玻璃";
    if ([identifier isEqualToString:@"Washi"]) return @"和纸";
    if ([identifier isEqualToString:@"Timber"]) return @"原木";
    return @"默认";
}

+ (instancetype)themeForDark:(BOOL)dark {
    static QPKeyboardTheme *lightTheme;
    static QPKeyboardTheme *darkTheme;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lightTheme = [self buildDefaultThemeForDark:NO];
        darkTheme = [self buildDefaultThemeForDark:YES];
    });
    return dark ? darkTheme : lightTheme;
}

+ (instancetype)currentThemeForDark:(BOOL)dark {
    return [self themeWithIdentifier:QPSharedConfig.themeIdentifier dark:dark];
}

static QPKeyboardTheme *sActiveCustom;

+ (void)purgeMemoryCache {
    @synchronized (self) {
        sActiveCustom = nil;
    }
    malloc_zone_pressure_relief(NULL, 0);
}

+ (instancetype)themeWithIdentifier:(NSString *)identifier dark:(BOOL)dark {
    if (!identifier.length || [identifier isEqualToString:@"default"]) {
        BOOL hadCustom = NO;
        @synchronized (self) {
            hadCustom = (sActiveCustom != nil);
            sActiveCustom = nil;
        }
        if (hadCustom) malloc_zone_pressure_relief(NULL, 0);
        return [self themeForDark:dark];
    }
    @synchronized (self) {
        if (sActiveCustom && [sActiveCustom.identifier isEqualToString:identifier]) {
            return sActiveCustom;
        }
        // Evict previous textured theme BEFORE decoding the next theme so two textured themes
        // never overlap in the iOS Keyboard Extension's tight Jetsam budget.
        BOOL replacedExisting = (sActiveCustom != nil);
        sActiveCustom = nil;
        if (replacedExisting) malloc_zone_pressure_relief(NULL, 0);
        QPKeyboardTheme *built = [self buildCustomThemeWithIdentifier:identifier];
        malloc_zone_pressure_relief(NULL, 0);
        if (!built) return [self themeForDark:dark];
        sActiveCustom = built;
        return built;
    }
}

+ (instancetype)buildDefaultThemeForDark:(BOOL)dark {
    QPKeyboardTheme *t = [QPKeyboardTheme new];
    t->_identifier = @"default";
    t->_displayName = @"默认";
    t->_dark = dark;
    t->_isTextured = NO;
    t->_letterUsesAspectFit = NO;
    t->_usesSerifFont = NO;
    t->_keyLegendYOffset = 0.0;
    if (dark) {
        // Exact dark mode design tokens:
        // 背景 #121212, 输入区域 #1E1E1E, 字母键 #2C2C2C, 功能键 #242424, 文字 #E8E8E8, 确认键 #E4E4E4.
        t->_keyboardBackground = rgbHex(0x121212, 1.0);
        t->_candidateCardColor = rgbHex(0x1E1E1E, 1.0);
        t->_candidateCardBorderColor = [UIColor colorWithWhite:1.0 alpha:0.02];
        t->_candidatePrimaryTextColor = rgbHex(0xE8E8E8, 1.0);
        t->_candidateSecondaryTextColor = rgbHex(0x8A8A8A, 1.0);
        t->_letterKeyColor = rgbHex(0x2C2C2C, 1.0);
        t->_letterKeyHighlightedColor = rgbHex(0x3D3D3D, 1.0);
        t->_systemKeyColor = rgbHex(0x242424, 1.0);
        t->_systemKeyHighlightedColor = rgbHex(0x353535, 1.0);
        t->_keyBorderColor = [UIColor colorWithWhite:1.0 alpha:0.02];
        t->_shiftLatchedKeyColor = rgbHex(0xE4E4E4, 1.0);
        t->_shiftLatchedTextColor = rgbHex(0x121212, 1.0);
        t->_confirmKeyColor = rgbHex(0xE4E4E4, 1.0);
        t->_confirmKeyHighlightedColor = rgbHex(0xCCCCCC, 1.0);
        t->_confirmKeyTextColor = rgbHex(0x121212, 1.0);
        t->_keyTextColor = rgbHex(0xE8E8E8, 1.0);
        t->_systemKeyTextColor = rgbHex(0xE8E8E8, 1.0);
        t->_spaceKeyTextColor = rgbHex(0xE8E8E8, 1.0);
        t->_secondaryTextColor = rgbHex(0x9A9A9A, 1.0);
        t->_dividerColor = [UIColor colorWithWhite:1.0 alpha:0.13];
        t->_calloutFillColor = rgbHex(0x363636, 1.0);
        t->_calloutBorderColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    } else {
        // Exact RGB values sampled from uploaded light reference:
        // Background #EEEDE9, Candidate Card #FEFEFE, Alpha/Space #FEFEFE, Modifiers #DEDDDB, Confirm #262626.
        t->_keyboardBackground = rgbHex(0xEEEDE9, 1.0);
        t->_candidateCardColor = rgbHex(0xFEFEFE, 1.0);
        t->_candidateCardBorderColor = [UIColor colorWithWhite:0.0 alpha:0.03];
        t->_candidatePrimaryTextColor = rgbHex(0x181818, 1.0);
        t->_candidateSecondaryTextColor = rgbHex(0x7C7B77, 1.0);
        t->_letterKeyColor = rgbHex(0xFEFEFE, 1.0);
        t->_letterKeyHighlightedColor = rgbHex(0xE5E4E0, 1.0);
        t->_systemKeyColor = rgbHex(0xDEDDDB, 1.0);
        t->_systemKeyHighlightedColor = rgbHex(0xCECDCA, 1.0);
        t->_keyBorderColor = [UIColor colorWithWhite:0.0 alpha:0.025];
        t->_shiftLatchedKeyColor = rgbHex(0x262626, 1.0);
        t->_shiftLatchedTextColor = rgbHex(0xFFFFFF, 1.0);
        t->_confirmKeyColor = rgbHex(0x262626, 1.0);
        t->_confirmKeyHighlightedColor = rgbHex(0x3D3D3D, 1.0);
        t->_confirmKeyTextColor = rgbHex(0xFFFFFF, 1.0);
        t->_keyTextColor = rgbHex(0x181818, 1.0);
        t->_systemKeyTextColor = rgbHex(0x181818, 1.0);
        t->_spaceKeyTextColor = rgbHex(0x181818, 1.0);
        t->_secondaryTextColor = rgbHex(0x6E6D6A, 1.0);
        t->_dividerColor = [UIColor colorWithWhite:0.0 alpha:0.12];
        t->_calloutFillColor = rgbHex(0xFFFFFF, 1.0);
        t->_calloutBorderColor = [UIColor colorWithWhite:0.0 alpha:0.12];
    }
    return t;
}

+ (nullable instancetype)buildCustomThemeWithIdentifier:(NSString *)identifier {
    QPKeyboardTheme *t = [QPKeyboardTheme new];
    t->_identifier = [identifier copy];
    t->_displayName = [self displayNameForIdentifier:identifier];

    if ([identifier isEqualToString:@"Typewriter"]) {
        t->_dark = YES;
        t->_usesSerifFont = YES;
        t->_letterUsesAspectFit = YES;
        t->_t9UsesSelectSurface = YES;
        t->_keyLegendYOffset = 0.0;
        t->_keyboardBackground = rgbHex(0x17130E, 1.0);
        t->_candidateCardColor = rgbHex(0xEDE2CD, 1.0);
        t->_candidateCardBorderColor = rgbHex(0x8B7252, 0.55);
        t->_candidatePrimaryTextColor = rgbHex(0x251A12, 1.0);
        t->_candidateSecondaryTextColor = rgbHex(0x6E5947, 1.0);
        t->_letterKeyColor = rgbHex(0xEADCC4, 1.0);
        t->_letterKeyHighlightedColor = rgbHex(0xD8C7AB, 1.0);
        t->_systemKeyColor = rgbHex(0x1D1712, 1.0);
        t->_systemKeyHighlightedColor = rgbHex(0x2F261E, 1.0);
        t->_keyBorderColor = rgbHex(0x9A7E5B, 0.45);
        t->_shiftLatchedKeyColor = rgbHex(0xEADCC4, 1.0);
        t->_shiftLatchedTextColor = rgbHex(0x251A12, 1.0);
        t->_confirmKeyColor = rgbHex(0x1A1510, 1.0);
        t->_confirmKeyHighlightedColor = rgbHex(0x2E251C, 1.0);
        t->_confirmKeyTextColor = rgbHex(0xF6EAD0, 1.0);
        t->_keyTextColor = rgbHex(0x251A12, 1.0);
        t->_systemKeyTextColor = rgbHex(0xF6EAD0, 1.0);
        t->_spaceKeyTextColor = rgbHex(0x251A12, 1.0);
        t->_secondaryTextColor = rgbHex(0x78624E, 1.0);
        t->_dividerColor = rgbHex(0x251A12, 0.18);
        t->_calloutFillColor = rgbHex(0xF2E6D0, 1.0);
        t->_calloutBorderColor = rgbHex(0x8C7150, 0.70);
    } else if ([identifier isEqualToString:@"Mechanical"]) {
        t->_dark = YES;
        t->_usesSerifFont = NO;
        t->_letterUsesAspectFit = NO;
        t->_keyLegendYOffset = -2.0;
        t->_keyboardBackground = rgbHex(0x2F2F2D, 1.0);
        t->_candidateCardColor = rgbHex(0xEAE5DA, 1.0);
        t->_candidateCardBorderColor = rgbHex(0x1C1C1A, 0.45);
        t->_candidatePrimaryTextColor = rgbHex(0x201D19, 1.0);
        t->_candidateSecondaryTextColor = rgbHex(0x69635B, 1.0);
        t->_letterKeyColor = rgbHex(0xE8E1D3, 1.0);
        t->_letterKeyHighlightedColor = rgbHex(0xD5CEBF, 1.0);
        t->_systemKeyColor = rgbHex(0x262624, 1.0);
        t->_systemKeyHighlightedColor = rgbHex(0x383835, 1.0);
        t->_keyBorderColor = [UIColor colorWithWhite:0.0 alpha:0.25];
        t->_shiftLatchedKeyColor = rgbHex(0xD9651E, 1.0);
        t->_shiftLatchedTextColor = rgbHex(0xFFFFFF, 1.0);
        t->_confirmKeyColor = rgbHex(0xD9651E, 1.0);
        t->_confirmKeyHighlightedColor = rgbHex(0xBF5515, 1.0);
        t->_confirmKeyTextColor = rgbHex(0xFFFFFF, 1.0);
        t->_keyTextColor = rgbHex(0x201D19, 1.0);
        t->_systemKeyTextColor = rgbHex(0xF9F4EB, 1.0);
        t->_spaceKeyTextColor = rgbHex(0x201D19, 1.0);
        t->_secondaryTextColor = rgbHex(0x706A61, 1.0);
        t->_dividerColor = rgbHex(0x201D19, 0.16);
        t->_calloutFillColor = rgbHex(0xEFEAE0, 1.0);
        t->_calloutBorderColor = rgbHex(0x8C857A, 0.55);
    } else if ([identifier isEqualToString:@"Pebble"]) {
        t->_dark = NO;
        t->_usesSerifFont = NO;
        t->_letterUsesAspectFit = YES;
        t->_t9UsesSelectSurface = YES;
        t->_keyLegendYOffset = -0.5;
        t->_keyboardBackground = rgbHex(0x85776E, 1.0);
        t->_candidateCardColor = rgbHex(0xE6DDD2, 1.0);
        t->_candidateCardBorderColor = [UIColor colorWithWhite:0.0 alpha:0.10];
        t->_candidatePrimaryTextColor = rgbHex(0x25201B, 1.0);
        t->_candidateSecondaryTextColor = rgbHex(0x6B6157, 1.0);
        t->_letterKeyColor = rgbHex(0xE6DDD2, 1.0);
        t->_letterKeyHighlightedColor = rgbHex(0xD5CABC, 1.0);
        t->_systemKeyColor = rgbHex(0xBDAA96, 1.0);
        t->_systemKeyHighlightedColor = rgbHex(0xAC9884, 1.0);
        t->_keyBorderColor = [UIColor colorWithWhite:0.0 alpha:0.08];
        t->_shiftLatchedKeyColor = rgbHex(0x47413B, 1.0);
        t->_shiftLatchedTextColor = rgbHex(0xFFFFFF, 1.0);
        t->_confirmKeyColor = rgbHex(0x47413B, 1.0);
        t->_confirmKeyHighlightedColor = rgbHex(0x36312C, 1.0);
        t->_confirmKeyTextColor = rgbHex(0xFFFFFF, 1.0);
        t->_keyTextColor = rgbHex(0x25201B, 1.0);
        t->_systemKeyTextColor = rgbHex(0x25201B, 1.0);
        t->_spaceKeyTextColor = rgbHex(0x25201B, 1.0);
        t->_secondaryTextColor = rgbHex(0x5E554D, 1.0);
        t->_dividerColor = rgbHex(0x25201B, 0.16);
        t->_calloutFillColor = rgbHex(0xECE4DA, 1.0);
        t->_calloutBorderColor = rgbHex(0x9E9185, 0.55);
    } else if ([identifier isEqualToString:@"LiquidGlass"]) {
        t->_dark = NO;
        t->_usesSerifFont = NO;
        t->_letterUsesAspectFit = NO;
        t->_t9UsesSelectSurface = YES;
        t->_keyLegendYOffset = 0.0;
        t->_keyboardBackground = rgbHex(0xE2E6F4, 1.0);
        t->_candidateCardColor = rgbHex(0xEEF2FC, 0.90);
        t->_candidateCardBorderColor = [UIColor colorWithWhite:1.0 alpha:0.75];
        t->_candidatePrimaryTextColor = rgbHex(0x111B32, 1.0);
        t->_candidateSecondaryTextColor = rgbHex(0x536180, 1.0);
        t->_letterKeyColor = rgbHex(0xEFF3FC, 0.85);
        t->_letterKeyHighlightedColor = rgbHex(0xDCE4F7, 0.92);
        t->_systemKeyColor = rgbHex(0xE5ECFA, 0.85);
        t->_systemKeyHighlightedColor = rgbHex(0xD2DDF5, 0.92);
        t->_keyBorderColor = [UIColor colorWithWhite:1.0 alpha:0.65];
        t->_shiftLatchedKeyColor = rgbHex(0x5A5CE6, 1.0);
        t->_shiftLatchedTextColor = rgbHex(0xFFFFFF, 1.0);
        t->_confirmKeyColor = rgbHex(0x5A5CE6, 1.0);
        t->_confirmKeyHighlightedColor = rgbHex(0x494BD1, 1.0);
        t->_confirmKeyTextColor = rgbHex(0xFFFFFF, 1.0);
        t->_keyTextColor = rgbHex(0x111B32, 1.0);
        t->_systemKeyTextColor = rgbHex(0x111B32, 1.0);
        t->_spaceKeyTextColor = rgbHex(0x111B32, 1.0);
        t->_secondaryTextColor = rgbHex(0x536180, 1.0);
        t->_dividerColor = rgbHex(0x111B32, 0.14);
        t->_calloutFillColor = rgbHex(0xF5F8FF, 0.96);
        t->_calloutBorderColor = rgbHex(0xB6C5EB, 0.80);
    } else if ([identifier isEqualToString:@"Washi"]) {
        t->_dark = NO;
        t->_usesSerifFont = YES;
        t->_letterUsesAspectFit = NO;
        t->_keyLegendYOffset = 0.0;
        t->_keyboardBackground = rgbHex(0xE4C9A9, 1.0);
        t->_candidateCardColor = rgbHex(0xEFE0C9, 1.0);
        t->_candidateCardBorderColor = rgbHex(0xB89A78, 0.45);
        t->_candidatePrimaryTextColor = rgbHex(0x241A12, 1.0);
        t->_candidateSecondaryTextColor = rgbHex(0x735C48, 1.0);
        t->_letterKeyColor = rgbHex(0xEFE0C9, 1.0);
        t->_letterKeyHighlightedColor = rgbHex(0xE0CEB3, 1.0);
        t->_systemKeyColor = rgbHex(0xE8D5BA, 1.0);
        t->_systemKeyHighlightedColor = rgbHex(0xD8C2A4, 1.0);
        t->_keyBorderColor = rgbHex(0xB89A78, 0.35);
        t->_shiftLatchedKeyColor = rgbHex(0x9E4322, 1.0);
        t->_shiftLatchedTextColor = rgbHex(0xFFFFFF, 1.0);
        t->_confirmKeyColor = rgbHex(0x9E4322, 1.0);
        t->_confirmKeyHighlightedColor = rgbHex(0x87371A, 1.0);
        t->_confirmKeyTextColor = rgbHex(0xFFFFFF, 1.0);
        t->_keyTextColor = rgbHex(0x241A12, 1.0);
        t->_systemKeyTextColor = rgbHex(0x241A12, 1.0);
        t->_spaceKeyTextColor = rgbHex(0x241A12, 1.0);
        t->_secondaryTextColor = rgbHex(0x735C48, 1.0);
        t->_dividerColor = rgbHex(0x241A12, 0.16);
        t->_calloutFillColor = rgbHex(0xF5E8D5, 1.0);
        t->_calloutBorderColor = rgbHex(0xC2A583, 0.65);
    } else if ([identifier isEqualToString:@"Timber"]) {
        t->_dark = YES;
        t->_usesSerifFont = NO;
        t->_letterUsesAspectFit = NO;
        t->_keyLegendYOffset = -0.5;
        t->_keyboardBackground = rgbHex(0x7D4328, 1.0);
        t->_candidateCardColor = rgbHex(0xEFE3D1, 1.0);
        t->_candidateCardBorderColor = rgbHex(0x6E4228, 0.45);
        t->_candidatePrimaryTextColor = rgbHex(0x3D2114, 1.0);
        t->_candidateSecondaryTextColor = rgbHex(0x7D5B46, 1.0);
        t->_letterKeyColor = rgbHex(0xDFAA78, 1.0);
        t->_letterKeyHighlightedColor = rgbHex(0xCE9865, 1.0);
        t->_systemKeyColor = rgbHex(0x5C3019, 1.0);
        t->_systemKeyHighlightedColor = rgbHex(0x4A2512, 1.0);
        t->_keyBorderColor = [UIColor colorWithWhite:0.0 alpha:0.20];
        t->_shiftLatchedKeyColor = rgbHex(0x1E1D1B, 1.0);
        t->_shiftLatchedTextColor = rgbHex(0xFFE7BF, 1.0);
        t->_confirmKeyColor = rgbHex(0x1E1D1B, 1.0);
        t->_confirmKeyHighlightedColor = rgbHex(0x302E2B, 1.0);
        t->_confirmKeyTextColor = rgbHex(0xFFE7BF, 1.0);
        t->_keyTextColor = rgbHex(0x3D2114, 1.0);
        t->_systemKeyTextColor = rgbHex(0xFFE7BF, 1.0);
        t->_spaceKeyTextColor = rgbHex(0xFFE7BF, 1.0);
        t->_secondaryTextColor = rgbHex(0xD9B996, 1.0);
        t->_dividerColor = rgbHex(0x3D2114, 0.18);
        t->_calloutFillColor = rgbHex(0xF2E5D3, 1.0);
        t->_calloutBorderColor = rgbHex(0x8C5738, 0.65);
    } else {
        return nil;
    }

    NSString *themesRoot = resolveThemesRootDirectory();
    if (themesRoot.length) {
        NSString *dir = [themesRoot stringByAppendingPathComponent:identifier];
        t->_backgroundImage = loadUncachedPNG(dir, @"background.png", 320.0);
        t->_candidateImage = loadUncachedPNG(dir, @"candidate.png", 116.0);
        t->_letterKeyImage = loadUncachedPNG(dir, @"letter.png", 146.0);
        t->_functionKeyImage = loadUncachedPNG(dir, @"function.png", 146.0);
        t->_selectKeyImage = loadUncachedPNG(dir, @"select.png", 136.0);
        t->_confirmKeyImage = loadUncachedPNG(dir, @"confirm.png", 146.0);
        t->_isTextured = (t->_letterKeyImage != nil && t->_functionKeyImage != nil);
    }
    return t;
}

- (UIImage *)t9KeyImage {
    if (!_isTextured) return nil;
    if (_t9UsesSelectSurface) return _selectKeyImage ?: _letterKeyImage;
    return _letterKeyImage;
}

- (UIFont *)fontOfSize:(CGFloat)size weight:(UIFontWeight)weight {
    UIFont *base = [UIFont systemFontOfSize:size weight:weight];
    if (!_usesSerifFont) return base;
    UIFontDescriptor *desc = [base.fontDescriptor fontDescriptorWithDesign:UIFontDescriptorSystemDesignSerif];
    if (desc) {
        UIFont *serif = [UIFont fontWithDescriptor:desc size:size];
        if (serif) return serif;
    }
    return base;
}

+ (void)drawSliceImage:(UIImage *)image
                inRect:(CGRect)rect
             aspectFit:(BOOL)aspectFit
           highlighted:(BOOL)highlighted
             lightTint:(BOOL)lightTint {
    if (!image || CGRectIsEmpty(rect)) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    CGRect drawRect = highlighted ? CGRectOffset(rect, 0.0, 0.8) : rect;
    if (!highlighted) {
        drawHorizontalThreeSlice(ctx, image, drawRect, aspectFit);
        return;
    }

    CGContextSaveGState(ctx);
    CGContextBeginTransparencyLayerWithRect(ctx, CGRectInset(drawRect, -2.0, -2.0), NULL);
    drawHorizontalThreeSlice(ctx, image, drawRect, aspectFit);
    CGContextSetBlendMode(ctx, kCGBlendModeSourceAtop);
    UIColor *overlay = lightTint ? [UIColor colorWithWhite:1.0 alpha:0.15]
                                 : [UIColor colorWithWhite:0.0 alpha:0.13];
    [overlay setFill];
    CGContextFillRect(ctx, drawRect);
    CGContextEndTransparencyLayer(ctx);
    CGContextRestoreGState(ctx);
}

@end
