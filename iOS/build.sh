#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"

# 1. Stage offline dictionary & 8M INT8 model resources for the iOS Keyboard Extension.
res="$root/build/ios-resources/QingPinData"
mkdir -p "$res/Smart" "$root/build/ios-tools"
python3 "$root/Tools/lexicon.py" "$res/words.next"
mv "$res/words.next" "$res/words.bin"
cp "$root/Resources/short.qps" "$root/Resources/pairs.qpl" "$root/Resources/name-scores.json" "$res/"
cp "$root/Resources/Smart/lm.qpc" "$root/Resources/Smart/model.json" \
   "$root/Resources/Smart/vocab.json" "$root/Resources/Smart/variants.qpv" \
   "$root/Resources/Smart/NOTICE" "$res/Smart/"

# 2. Render full-bleed 1024x1024 iOS AppIcon asset catalog using CoreGraphics.
iconset="$root/iOS/App/Assets.xcassets/AppIcon.appiconset"
mkdir -p "$iconset"
cat > "$root/iOS/App/Assets.xcassets/Contents.json" <<'JSON'
{"info":{"author":"xcode","version":1}}
JSON
cat > "$iconset/Contents.json" <<'JSON'
{
  "images": [
    {
      "filename": "icon-1024.png",
      "idiom": "universal",
      "platform": "ios",
      "size": "1024x1024"
    }
  ],
  "info": {
    "author": "xcode",
    "version": 1
  }
}
JSON

clang -Os -fobjc-arc -framework Foundation -framework CoreGraphics -framework ImageIO -x objective-c - -o "$root/build/ios-tools/ios_icon" <<'OBJC'
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>

static void drawMark(CGContextRef c) {
    CGContextSetLineWidth(c, 9.6);
    CGContextSetLineCap(c, kCGLineCapRound);
    CGContextSetLineJoin(c, kCGLineJoinRound);
    CGContextMoveToPoint(c, 7, 68);  CGContextAddLineToPoint(c, 31, 68);
    CGContextMoveToPoint(c, 22, 91); CGContextAddLineToPoint(c, 22, 17);
    CGContextAddCurveToPoint(c, 22, 9, 19, 8, 10, 10);
    CGContextMoveToPoint(c, 6, 38);  CGContextAddLineToPoint(c, 31, 49);
    CGContextMoveToPoint(c, 45, 66); CGContextAddLineToPoint(c, 91, 66);
    CGContextMoveToPoint(c, 40, 40); CGContextAddLineToPoint(c, 95, 40);
    CGContextMoveToPoint(c, 55, 65); CGContextAddLineToPoint(c, 55, 42);
    CGContextAddCurveToPoint(c, 55, 27, 53, 18, 41, 9);
    CGContextMoveToPoint(c, 80, 64); CGContextAddLineToPoint(c, 80, 8);
    CGContextStrokePath(c);
    CGContextMoveToPoint(c, 63, 76);
    CGContextAddCurveToPoint(c, 51, 75, 46, 83, 46, 92);
    CGContextAddCurveToPoint(c, 57, 92, 63, 86, 63, 76);
    CGContextMoveToPoint(c, 71, 76);
    CGContextAddCurveToPoint(c, 72, 89, 81, 96, 93, 96);
    CGContextAddCurveToPoint(c, 92, 83, 84, 76, 71, 76);
    CGContextFillPath(c);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2) return 1;
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = CGBitmapContextCreate(NULL, 1024, 1024, 8, 0, space,
                                               (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
        CGFloat colors[] = {0.99, 1.00, 0.98, 1.0,  0.94, 0.975, 0.95, 1.0,  0.84, 0.915, 0.865, 1.0};
        CGGradientRef grad = CGGradientCreateWithColorComponents(space, colors, NULL, 3);
        CGContextDrawLinearGradient(c, grad, CGPointMake(320, 1024), CGPointMake(704, 0), 3);
        CGGradientRelease(grad);
        CGContextTranslateCTM(c, 162, 160);
        CGContextScaleCTM(c, 7.0, 7.0);
        CGContextSaveGState(c);
        CGContextTranslateCTM(c, 0, -0.8);
        CGContextSetRGBFillColor(c, 1, 1, 1, 0.85);
        CGContextSetRGBStrokeColor(c, 1, 1, 1, 0.85);
        drawMark(c);
        CGContextRestoreGState(c);
        CGContextSetRGBStrokeColor(c, 0.085, 0.38, 0.265, 1.0);
        CGContextSetRGBFillColor(c, 0.225, 0.595, 0.385, 1.0);
        drawMark(c);
        CGImageRef img = CGBitmapContextCreateImage(c);
        NSURL *url = [NSURL fileURLWithPath:@(argv[1])];
        CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)url,
                                                                    CFSTR("public.png"), 1, NULL);
        CGImageDestinationAddImage(dst, img, NULL);
        BOOL ok = CGImageDestinationFinalize(dst);
        CFRelease(dst);
        CGImageRelease(img);
        CGContextRelease(c);
        CGColorSpaceRelease(space);
        return ok ? 0 : 2;
    }
}
OBJC
"$root/build/ios-tools/ios_icon" "$iconset/icon-1024.png"

# 3. Generate iOS/QingPinIOS.xcodeproj.
python3 "$root/iOS/gen_xcodeproj.py"

# 4. Build for iOS Simulator and (ad-hoc signed) iOS arm64 Device to verify both targets end-to-end.
derived="$root/build/ios-derived"
xcodebuild -project "$root/iOS/QingPinIOS.xcodeproj" \
           -scheme QingPin \
           -configuration Release \
           -destination 'generic/platform=iOS Simulator' \
           -derivedDataPath "$derived" \
           ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
           CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="-" AD_HOC_CODE_SIGNING_ALLOWED=YES \
           build | grep -E "error:|warning:|BUILD SUCCEEDED|BUILD FAILED"

xcodebuild -project "$root/iOS/QingPinIOS.xcodeproj" \
           -scheme QingPin \
           -configuration Release \
           -destination 'generic/platform=iOS' \
           -derivedDataPath "$derived" \
           ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
           CODE_SIGNING_ALLOWED=NO \
           build | grep -E "error:|warning:|BUILD SUCCEEDED|BUILD FAILED"

sim_app="$derived/Build/Products/Release-iphonesimulator/QingPin.app"
dev_app="$derived/Build/Products/Release-iphoneos/QingPin.app"
test -s "$sim_app/PlugIns/QingPinKeyboard.appex/QingPinData/words.bin"
test -s "$sim_app/PlugIns/QingPinKeyboard.appex/QingPinData/Smart/lm.qpc"
test -s "$dev_app/PlugIns/QingPinKeyboard.appex/QingPinData/words.bin"
test -s "$dev_app/PlugIns/QingPinKeyboard.appex/QingPinData/Smart/lm.qpc"
echo "iOS Simulator app: $sim_app ($(du -sh "$sim_app" | cut -f1))"
echo "iOS Device app:    $dev_app ($(du -sh "$dev_app" | cut -f1))"
