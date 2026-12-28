#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>

static CGPathRef createZiGlyphPath(CGFloat targetBox, CGPoint center) {
    CTFontRef font = CTFontCreateWithName(CFSTR("PingFangSC-Semibold"), 100.0, NULL);
    if (!font) font = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, 100.0, CFSTR("zh-Hans"));
    if (!font) return NULL;
    UniChar ch = 0x5B57; // '字'
    CGGlyph glyph = 0;
    CGPathRef result = NULL;
    if (CTFontGetGlyphsForCharacters(font, &ch, &glyph, 1) && glyph) {
        CGPathRef raw = CTFontCreatePathForGlyph(font, glyph, NULL);
        if (raw) {
            CGRect bbox = CGPathGetPathBoundingBox(raw);
            CGFloat span = MAX(CGRectGetWidth(bbox), CGRectGetHeight(bbox));
            if (span > 0.0) {
                CGFloat s = targetBox / span;
                CGAffineTransform t = CGAffineTransformMake(
                    s, 0.0, 0.0, s,
                    center.x - CGRectGetMidX(bbox) * s,
                    center.y - CGRectGetMidY(bbox) * s
                );
                result = CGPathCreateCopyByTransformingPath(raw, &t);
            }
            CGPathRelease(raw);
        }
    }
    CFRelease(font);
    return result;
}

static void tile(CGContextRef c, CGFloat size) {
    CGContextScaleCTM(c, size / 1024.0, size / 1024.0);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGPathRef base = CGPathCreateWithRoundedRect(CGRectMake(100, 100, 824, 824), 186, 186, NULL);
    CGContextSaveGState(c);
    CGFloat shadowComp[] = {0.06, 0.06, 0.06, 0.22};
    CGColorRef shadow = CGColorCreate(space, shadowComp);
    CGContextSetShadowWithColor(c, CGSizeMake(0, -size * 0.012), size * 0.025, shadow);
    CGContextAddPath(c, base);
    CGContextSetRGBFillColor(c, 0.90, 0.895, 0.88, 1.0);
    CGContextFillPath(c);
    CGContextRestoreGState(c);

    CGContextSaveGState(c);
    CGContextAddPath(c, base);
    CGContextClip(c);
    CGFloat colors[] = {
        0.996, 0.996, 0.990, 1.0,
        0.985, 0.983, 0.974, 1.0,
        0.945, 0.942, 0.930, 1.0
    };
    CGGradientRef gradient = CGGradientCreateWithColorComponents(space, colors, NULL, 3);
    CGContextDrawLinearGradient(c, gradient, CGPointMake(512, 924), CGPointMake(512, 100), 0);
    CGGradientRelease(gradient);
    CGContextRestoreGState(c);

    CGContextAddPath(c, base);
    CGContextSetRGBStrokeColor(c, 1.0, 1.0, 1.0, 0.90);
    CGContextSetLineWidth(c, 10.0);
    CGContextStrokePath(c);

    CGPathRef glyphPath = createZiGlyphPath(476.0, CGPointMake(512.0, 514.0));
    if (glyphPath) {
        CGContextSaveGState(c);
        CGContextTranslateCTM(c, 0.0, -4.5);
        CGContextSetRGBFillColor(c, 1.0, 1.0, 1.0, 0.78);
        CGContextAddPath(c, glyphPath);
        CGContextFillPath(c);
        CGContextRestoreGState(c);

        CGContextSetRGBFillColor(c, 0x18 / 255.0, 0x18 / 255.0, 0x18 / 255.0, 1.0);
        CGContextAddPath(c, glyphPath);
        CGContextFillPath(c);
        CGPathRelease(glyphPath);
    }

    CGColorRelease(shadow);
    CGPathRelease(base);
    CGColorSpaceRelease(space);
}

static BOOL bitmap(NSString *name, NSUInteger size) {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(NULL, size, size, 8, 0, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!c) return NO;
    tile(c, size);
    CGImageRef image = CGBitmapContextCreateImage(c);
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:name], CFSTR("public.png"), 1, NULL);
    BOOL ok = NO;
    if (dest) {
        CGImageDestinationAddImage(dest, image, NULL);
        ok = CGImageDestinationFinalize(dest);
        CFRelease(dest);
    }
    CGImageRelease(image);
    CGContextRelease(c);
    return ok;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 3) return 1;
        CGRect frame = CGRectMake(0, 0, 18, 18);
        NSURL *file = [NSURL fileURLWithPath:@(argv[1])];
        CGContextRef c = CGPDFContextCreateWithURL((__bridge CFURLRef)file, &frame, NULL);
        if (!c) return 2;
        CGPDFContextBeginPage(c, NULL);
        CGPathRef menuGlyph = createZiGlyphPath(14.2, CGPointMake(9.0, 9.0));
        if (!menuGlyph) {
            CGPDFContextEndPage(c);
            CGPDFContextClose(c);
            CGContextRelease(c);
            return 4;
        }
        CGContextSetRGBFillColor(c, 0, 0, 0, 1);
        CGContextAddPath(c, menuGlyph);
        CGContextFillPath(c);
        CGPathRelease(menuGlyph);
        CGPDFContextEndPage(c);
        CGPDFContextClose(c);
        CGContextRelease(c);
        for (NSNumber *base in @[@16, @32, @128, @256, @512]) {
            for (NSUInteger scale = 1; scale <= 2; ++scale) {
                NSString *name = [NSString stringWithFormat:@"icon_%@x%@%@.png", base, base, scale == 2 ? @"@2x" : @""];
                if (!bitmap([@(argv[2]) stringByAppendingPathComponent:name], base.unsignedIntegerValue * scale)) return 3;
            }
        }
    }
}
