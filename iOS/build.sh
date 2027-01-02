#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"

# Required inputs must be present on a clean checkout, before staging resources.
plutil -lint iOS/App/PrivacyInfo.xcprivacy iOS/Keyboard/PrivacyInfo.xcprivacy iOS/Shared/ZiZai.entitlements
test -s Store.xcconfig

# 1. Stage offline dictionary, 8M INT8 model & license attributions for the iOS Keyboard Extension.
mkdir -p "$root/build/ios-tools"
bash "$root/iOS/stage_resources.sh"

# 2. Verify checked-in iOS AppIcon & template menu icon assets.
test -s "$root/iOS/App/Assets.xcassets/AppIcon.appiconset/Icon.png"
test -s "$root/iOS/App/Assets.xcassets/ZizaiMenu.imageset/Menu@3x.png"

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
test -s "$sim_app/PlugIns/QingPinKeyboard.appex/QingPinData/NOTICE.md"
test -s "$sim_app/PlugIns/QingPinKeyboard.appex/QingPinData/THUOCL-LICENSE"
test -s "$sim_app/PlugIns/QingPinKeyboard.appex/QingPinData/Smart/lm.qpc"
test -s "$sim_app/PlugIns/QingPinKeyboard.appex/QingPinData/Smart/LCCC-LICENSE"
test -s "$dev_app/PlugIns/QingPinKeyboard.appex/QingPinData/words.bin"
test -s "$dev_app/PlugIns/QingPinKeyboard.appex/QingPinData/NOTICE.md"
test -s "$dev_app/PlugIns/QingPinKeyboard.appex/QingPinData/THUOCL-LICENSE"
test -s "$dev_app/PlugIns/QingPinKeyboard.appex/QingPinData/Smart/lm.qpc"
test -s "$dev_app/PlugIns/QingPinKeyboard.appex/QingPinData/Smart/LCCC-LICENSE"
expected_ver=$(plutil -extract CFBundleShortVersionString raw "$root/Resources/Info.plist")
expected_build=$(plutil -extract CFBundleVersion raw "$root/Resources/Info.plist")
for host in "$sim_app" "$dev_app"; do
    keyboard="$host/PlugIns/QingPinKeyboard.appex"
    identifier=$(plutil -extract CFBundleIdentifier raw "$host/Info.plist")
    test -n "$identifier"
    test "$(plutil -extract CFBundleIdentifier raw "$keyboard/Info.plist")" = "$identifier.keyboard"
    for bundle in "$host" "$keyboard"; do
        test "$(plutil -extract QPHostIdentifier raw "$bundle/Info.plist")" = "$identifier"
        test "$(plutil -extract CFBundleShortVersionString raw "$bundle/Info.plist")" = "$expected_ver"
        test "$(plutil -extract CFBundleVersion raw "$bundle/Info.plist")" = "$expected_build"
        plutil -lint "$bundle/PrivacyInfo.xcprivacy"
    done
done
echo "iOS Simulator app: $sim_app ($(du -sh "$sim_app" | cut -f1))"
echo "iOS Device app:    $dev_app ($(du -sh "$dev_app" | cut -f1))"
