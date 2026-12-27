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
rm -rf "$res/Themes"
cp -R "$root/iOS/Themes" "$res/Themes"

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

clang -Os -fobjc-arc -framework Foundation -framework CoreGraphics -framework CoreText -framework ImageIO -x objective-c - -o "$root/build/ios-tools/ios_icon" <<'OBJC'
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2) return 1;
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = CGBitmapContextCreate(NULL, 1024, 1024, 8, 0, space,
                                               (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
        // Clean monochrome warm-paper keycap icon (#FEFEFE surface, #181818 '轻' glyph)
        CGContextSetRGBFillColor(c, 0xFC / 255.0, 0xFC / 255.0, 0xFA / 255.0, 1.0);
        CGContextFillRect(c, CGRectMake(0, 0, 1024, 1024));

        CTFontRef font = CTFontCreateWithName(CFSTR("PingFangSC-Semibold"), 572.0, NULL);
        if (!font) font = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, 572.0, CFSTR("zh-Hans"));
        CGFloat fgComp[] = {0x18 / 255.0, 0x18 / 255.0, 0x18 / 255.0, 1.0};
        CGColorRef fg = CGColorCreate(space, fgComp);
        NSDictionary *attrs = @{
            (__bridge NSString *)kCTFontAttributeName: (__bridge id)font,
            (__bridge NSString *)kCTForegroundColorAttributeName: (__bridge id)fg
        };
        NSAttributedString *attrStr = [[NSAttributedString alloc] initWithString:@"轻" attributes:attrs];
        CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)attrStr);
        CGRect bounds = CTLineGetBoundsWithOptions(line, kCTLineBoundsUseGlyphPathBounds);
        CGFloat x = (1024.0 - CGRectGetWidth(bounds)) * 0.5 - CGRectGetMinX(bounds);
        CGFloat y = (1024.0 - CGRectGetHeight(bounds)) * 0.5 - CGRectGetMinY(bounds);
        CGContextSetTextPosition(c, x, y);
        CTLineDraw(line, c);

        CFRelease(line);
        CGColorRelease(fg);
        if (font) CFRelease(font);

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
