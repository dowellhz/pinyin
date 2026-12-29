#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>

static CGImageRef loadPNG(NSString *relativePath) {
    NSURL *url = [NSURL fileURLWithPath:relativePath];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return NULL;
    CGImageRef image = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    return image;
}

static void drawMacTile(CGContextRef c, CGFloat size, CGImageRef artwork) {
    CGContextScaleCTM(c, size / 1024.0, size / 1024.0);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGRect tileRect = CGRectMake(100.0, 100.0, 824.0, 824.0);
    CGPathRef base = CGPathCreateWithRoundedRect(tileRect, 185.4, 185.4, NULL);

    CGContextSaveGState(c);
    CGFloat shadowComp[] = {0.04, 0.04, 0.03, 0.22};
    CGColorRef shadow = CGColorCreate(space, shadowComp);
    CGContextSetShadowWithColor(c, CGSizeMake(0.0, -size * 0.012), size * 0.025, shadow);
    CGContextAddPath(c, base);
    CGContextSetRGBFillColor(c, 251.0 / 255.0, 244.0 / 255.0, 223.0 / 255.0, 1.0);
    CGContextFillPath(c);
    CGColorRelease(shadow);
    CGContextRestoreGState(c);

    CGContextSaveGState(c);
    CGContextAddPath(c, base);
    CGContextClip(c);
    CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
    CGContextDrawImage(c, tileRect, artwork);
    CGContextRestoreGState(c);

    CGPathRelease(base);
    CGColorSpaceRelease(space);
}

static BOOL writeIconPNG(NSString *path, NSUInteger size, CGImageRef artwork) {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(NULL, size, size, 8, 0, space,
                                           (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!c) return NO;
    drawMacTile(c, (CGFloat)size, artwork);
    CGImageRef image = CGBitmapContextCreateImage(c);
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:path], CFSTR("public.png"), 1, NULL);
    BOOL ok = NO;
    if (dest && image) {
        CGImageDestinationAddImage(dest, image, NULL);
        ok = CGImageDestinationFinalize(dest);
    }
    if (dest) CFRelease(dest);
    if (image) CGImageRelease(image);
    CGContextRelease(c);
    return ok;
}

static void drawMenuBoltTemplate(CGContextRef c, CGRect box) {
    CGFloat s = box.size.width / 200.0;
    CGFloat ox = box.origin.x;
    CGFloat oy = box.origin.y;
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathAddEllipseInRect(path, NULL, box);
    static const CGFloat pts[7][2] = {
        {34.0, 88.0}, {68.0, 52.0}, {165.0, 31.0}, {105.0, 108.0},
        {167.0, 94.0}, {36.0, 168.0}, {78.0, 80.0}
    };
    for (size_t i = 0; i < 7; ++i) {
        CGFloat x = ox + pts[i][0] * s;
        CGFloat y = oy + (200.0 - pts[i][1]) * s;
        if (i == 0) CGPathMoveToPoint(path, NULL, x, y);
        else CGPathAddLineToPoint(path, NULL, x, y);
    }
    CGPathCloseSubpath(path);
    CGContextSaveGState(c);
    CGContextSetRGBFillColor(c, 0.0, 0.0, 0.0, 1.0);
    CGContextAddPath(c, path);
    CGContextEOFillPath(c);
    CGContextRestoreGState(c);
    CGPathRelease(path);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 3) return 1;
        CGImageRef menuImg = loadPNG(@"iOS/App/Assets.xcassets/ZizaiMenu.imageset/Menu@3x.png");
        CGImageRef appImg = loadPNG(@"iOS/App/Assets.xcassets/AppIcon.appiconset/Icon.png");
        if (!menuImg || !appImg) {
            if (menuImg) CGImageRelease(menuImg);
            if (appImg) CGImageRelease(appImg);
            return 4;
        }
        CGImageRelease(menuImg);

        CGRect frame = CGRectMake(0.0, 0.0, 18.0, 18.0);
        NSURL *pdfURL = [NSURL fileURLWithPath:@(argv[1])];
        CGContextRef pdf = CGPDFContextCreateWithURL((__bridge CFURLRef)pdfURL, &frame, NULL);
        if (!pdf) {
            CGImageRelease(appImg);
            return 2;
        }
        CGPDFContextBeginPage(pdf, NULL);
        drawMenuBoltTemplate(pdf, CGRectMake(1.0, 1.0, 16.0, 16.0));
        CGPDFContextEndPage(pdf);
        CGPDFContextClose(pdf);
        CGContextRelease(pdf);

        for (NSNumber *base in @[@16, @32, @128, @256, @512]) {
            for (NSUInteger scale = 1; scale <= 2; ++scale) {
                NSString *name = [NSString stringWithFormat:@"icon_%@x%@%@.png",
                                  base, base, scale == 2 ? @"@2x" : @""];
                NSString *outPath = [@(argv[2]) stringByAppendingPathComponent:name];
                if (!writeIconPNG(outPath, base.unsignedIntegerValue * scale, appImg)) {
                    CGImageRelease(appImg);
                    return 3;
                }
            }
        }
        CGImageRelease(appImg);
    }
    return 0;
}
