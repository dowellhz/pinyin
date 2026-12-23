#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>

// Work in a 100 x 100 square with y pointing up. The two upper strokes
// of 并 are a pair of leaves. Keep the counterspaces open at menu size.
static void mark(CGContextRef c, BOOL mini) {
    CGContextSetLineWidth(c, mini ? 9 : 9.6);
    CGContextSetLineCap(c, kCGLineCapRound);
    CGContextSetLineJoin(c, kCGLineJoinRound);
    CGContextMoveToPoint(c, 7, 68);
    CGContextAddLineToPoint(c, 31, 68);
    CGContextMoveToPoint(c, 22, 91);
    CGContextAddLineToPoint(c, 22, 17);
    CGContextAddCurveToPoint(c, 22, 9, 19, 8, 10, 10);
    CGContextMoveToPoint(c, 6, 38);
    CGContextAddLineToPoint(c, 31, 49);
    CGContextMoveToPoint(c, 45, 66);
    CGContextAddLineToPoint(c, 91, 66);
    CGContextMoveToPoint(c, 40, 40);
    CGContextAddLineToPoint(c, 95, 40);
    CGContextMoveToPoint(c, 55, 65);
    CGContextAddLineToPoint(c, 55, 42);
    CGContextAddCurveToPoint(c, 55, 27, 53, 18, 41, 9);
    CGContextMoveToPoint(c, 80, 64);
    CGContextAddLineToPoint(c, 80, 8);
    CGContextStrokePath(c);
    if (mini) {
        CGContextMoveToPoint(c, 49, 91);
        CGContextAddLineToPoint(c, 57, 81);
        CGContextMoveToPoint(c, 85, 92);
        CGContextAddLineToPoint(c, 77, 81);
        CGContextStrokePath(c);
    } else {
        CGContextMoveToPoint(c, 63, 76);
        CGContextAddCurveToPoint(c, 51, 75, 46, 83, 46, 92);
        CGContextAddCurveToPoint(c, 57, 92, 63, 86, 63, 76);
        CGContextMoveToPoint(c, 71, 76);
        CGContextAddCurveToPoint(c, 72, 89, 81, 96, 93, 96);
        CGContextAddCurveToPoint(c, 92, 83, 84, 76, 71, 76);
        CGContextFillPath(c);
    }
}

static void tile(CGContextRef c, CGFloat size) {
    CGContextScaleCTM(c, size/1024, size/1024);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGPathRef base = CGPathCreateWithRoundedRect(CGRectMake(100,100,824,824),186,186,NULL);
    CGContextSaveGState(c);
    CGColorRef shadow = CGColorCreateGenericRGB(.09,.16,.11,.25);
    CGContextSetShadowWithColor(c, CGSizeMake(0,-size*.012), size*.025, shadow);
    CGContextAddPath(c, base);
    CGContextSetRGBFillColor(c,.79,.84,.79,1);
    CGContextFillPath(c);
    CGContextRestoreGState(c);
    CGContextAddPath(c,base);
    CGContextClip(c);
    CGFloat colors[] = {1,1,.98,1, .97,.983,.95,1, .856,.912,.866,1};
    CGGradientRef gradient = CGGradientCreateWithColorComponents(space,colors,NULL,3);
    CGContextDrawLinearGradient(c,gradient,CGPointMake(410,913),CGPointMake(592,101),3);
    CGGradientRelease(gradient);
    CGContextAddPath(c,base);
    CGContextSetRGBStrokeColor(c,1,1,1,.88);
    CGContextSetLineWidth(c,10);
    CGContextStrokePath(c);
    CGContextTranslateCTM(c,218,215);
    CGContextScaleCTM(c,5.8,5.8);
    // A small lighter lip below the jade inlay.
    CGContextSaveGState(c);
    CGContextTranslateCTM(c,0,-.8);
    CGContextSetRGBFillColor(c,1,1,1,.85);
    CGContextSetRGBStrokeColor(c,1,1,1,.85);
    mark(c,NO);
    CGContextRestoreGState(c);
    CGContextSetRGBStrokeColor(c,.085,.38,.265,1);
    CGContextSetRGBFillColor(c,.225,.595,.385,1);
    mark(c,NO);
    CGColorRelease(shadow);
    CGPathRelease(base);
    CGColorSpaceRelease(space);
}

static BOOL bitmap(NSString *name, NSUInteger size) {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(NULL,size,size,8,0,space,(CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!c) return NO;
    tile(c,size);
    CGImageRef image = CGBitmapContextCreateImage(c);
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:name], CFSTR("public.png"),1,NULL);
    BOOL ok = NO;
    if (dest) {
        CGImageDestinationAddImage(dest,image,NULL);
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
        CGRect frame = CGRectMake(0,0,18,18);
        NSURL *file = [NSURL fileURLWithPath:@(argv[1])];
        CGContextRef c = CGPDFContextCreateWithURL((__bridge CFURLRef)file,&frame,NULL);
        if (!c) return 2;
        CGPDFContextBeginPage(c,NULL);
        CGContextTranslateCTM(c,1,1);
        CGContextScaleCTM(c,.16,.16);
        mark(c,YES);
        CGPDFContextEndPage(c);
        CGPDFContextClose(c);
        CGContextRelease(c);
        for (NSNumber *base in @[@16,@32,@128,@256,@512]) {
            for (NSUInteger scale = 1; scale <= 2; ++scale) {
                NSString *name = [NSString stringWithFormat:@"icon_%@x%@%@.png",base,base,scale==2?@"@2x":@""];
                if (!bitmap([@(argv[2]) stringByAppendingPathComponent:name], base.unsignedIntegerValue*scale)) return 3;
            }
        }
    }
}
