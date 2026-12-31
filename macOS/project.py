"""Generate an isolated Mac App Store project and public resources in build/."""
import os
from pathlib import Path
import plistlib
import sys

ROOT = Path(__file__).resolve().parents[1]
os.chdir(ROOT)
sys.path.insert(0, str(ROOT))
from macOS.resources import prepare_resources
from macOS.identity import host_identifier

HOST = host_identifier()
IME = HOST + ".inputmethod.ZiZai"
OUT = Path(sys.argv[1]).resolve()
PROJECT = OUT / "ZiZai.xcodeproj"
RES = OUT / "Resources"
INFO = plistlib.loads(Path("Resources/Info.plist").read_bytes())


def prepare():
    if os.environ.get("BUILD_NUMBER", INFO["CFBundleVersion"]) != INFO["CFBundleVersion"]:
        raise SystemExit("Set the Mac build number in Resources/Info.plist for both channels")
    PROJECT.mkdir()
    prepare_resources(OUT, OUT)
    old = "local.inputmethod.QingPin"
    source = Path("Resources/Info.plist").read_text().replace(old, IME)
    ime = plistlib.loads(source.encode())
    ime.update(InputMethodConnectionName=IME + "_Connection", CFBundleName="字在拼音",
               CFBundleDisplayName="字在拼音")
    for lang, name in (("zh-Hans", "字在拼音"), ("en", "ZiZai Pinyin")):
        loc = RES / (lang + ".lproj")
        loc.mkdir()
        labels = ("CFBundleName", "CFBundleDisplayName", IME, IME + ".pinyin")
        (loc / "InfoPlist.strings").write_text("".join(f'"{key}" = "{name}";\n' for key in labels))
    host = dict(CFBundleDisplayName="字在输入法", CFBundleName="字在", NSPrincipalClass="NSApplication")
    for name, info in (("Host", host), ("InputMethod", ime)):
        info.update(CFBundleIdentifier="$(PRODUCT_BUNDLE_IDENTIFIER)", CFBundleExecutable="$(EXECUTABLE_NAME)",
                    CFBundleVersion="$(CURRENT_PROJECT_VERSION)", CFBundleShortVersionString="$(MARKETING_VERSION)",
                    CFBundleDevelopmentRegion="zh-Hans", CFBundlePackageType="APPL", CFBundleIconFile="QingPin.icns",
                    LSMinimumSystemVersion="$(MACOSX_DEPLOYMENT_TARGET)", LSApplicationCategoryType="public.app-category.utilities",
                    ITSAppUsesNonExemptEncryption=False, NSHighResolutionCapable=True)
        (OUT / f"{name}.plist").write_bytes(plistlib.dumps(info))


def project():
    objects = {}
    files = []
    products = []

    def add(isa, **fields):
        key = f"{len(objects)+1:024X}"
        objects[key] = dict(isa=isa, **fields)
        return key

    def configs(**settings):
        config = add("XCBuildConfiguration", name="Release", buildSettings=settings)
        return add("XCConfigurationList", buildConfigurations=[config], defaultConfigurationName="Release",
                   defaultConfigurationIsVisible="0")

    def phase(kind, paths):
        entries = []
        for p in paths:
            typ = {".m": "sourcecode.c.objc", ".mm": "sourcecode.cpp.objcpp"}.get(p.suffix, "file")
            ref = add("PBXFileReference", path=os.path.relpath(p, OUT), sourceTree="SOURCE_ROOT",
                      lastKnownFileType="folder" if p.is_dir() else typ)
            files.append(ref)
            entries.append(add("PBXBuildFile", fileRef=ref))
        return add(kind, files=entries, buildActionMask="2147483647", runOnlyForDeploymentPostprocessing="0")

    root = add("PBXProject")
    targets = []
    for role, name, bid in (("InputMethod", "ZiZaiIME", IME), ("Host", "ZiZai", HOST)):
        helper = role == "InputMethod"
        sources = [Path("macOS/Host.m")]
        resources = [RES / "QingPin.icns", Path("macOS/Host/PrivacyInfo.xcprivacy")]
        flags = "-framework Cocoa -framework Carbon"
        if helper:
            sources = [p for p in sorted(Path("Sources").glob("*.m"))
                       if p.name not in ("Install.m", "Registration.m")]
            sources.append(Path("Sources/SmartRanker.mm"))
            resources = sorted(RES.iterdir())
            resources.append(Path("macOS/PrivacyInfo.xcprivacy"))
            flags += " -framework InputMethodKit -framework Security -framework Accelerate -lsqlite3 -lc++"
        phases = [phase("PBXSourcesBuildPhase", sources), phase("PBXResourcesBuildPhase", resources)]
        deps = []
        if not helper:
            proxy = add("PBXContainerItemProxy", containerPortal=root, proxyType="1",
                        remoteGlobalIDString=targets[0], remoteInfo="ZiZaiIME")
            deps.append(add("PBXTargetDependency", target=targets[0], targetProxy=proxy))
            embed = add("PBXBuildFile", fileRef=products[0], settings=dict(ATTRIBUTES=["CodeSignOnCopy"]))
            phases.append(add("PBXCopyFilesBuildPhase", name="Embed Input Method", dstSubfolderSpec="1",
                              dstPath="Contents/Helpers", files=[embed], buildActionMask="2147483647",
                              runOnlyForDeploymentPostprocessing="0"))
        product = add("PBXFileReference", explicitFileType="wrapper.application", path=name + ".app",
                      sourceTree="BUILT_PRODUCTS_DIR")
        products.append(product)
        config = configs(PRODUCT_NAME=name, PRODUCT_BUNDLE_IDENTIFIER=bid, INFOPLIST_FILE=role + ".plist",
                         CODE_SIGN_ENTITLEMENTS=os.path.relpath(f"macOS/{role}.entitlements", OUT),
                         SKIP_INSTALL="YES" if helper else "NO", OTHER_LDFLAGS=flags)
        targets.append(add("PBXNativeTarget", name=name, productName=name, productReference=product,
                           productType="com.apple.product-type.application", buildConfigurationList=config,
                           buildPhases=phases, buildRules=[], dependencies=deps))
    group = add("PBXGroup", children=products, name="Products", sourceTree="<group>")
    main = add("PBXGroup", children=files + [group], sourceTree="<group>")
    config = configs(COPY_PHASE_STRIP="NO", ALWAYS_SEARCH_USER_PATHS="NO", GCC_WARN_64_TO_32_BIT_CONVERSION="NO",
                     SDKROOT="macosx", MACOSX_DEPLOYMENT_TARGET=INFO["LSMinimumSystemVersion"],
                     MARKETING_VERSION=INFO["CFBundleShortVersionString"], ARCHS="arm64 x86_64",
                     CURRENT_PROJECT_VERSION=INFO["CFBundleVersion"], CODE_SIGN_STYLE="Automatic", ENABLE_APP_SANDBOX="YES",
                     ENABLE_HARDENED_RUNTIME="YES", CLANG_ENABLE_OBJC_ARC="YES", GCC_OPTIMIZATION_LEVEL="3",
                     GCC_C_LANGUAGE_STANDARD="c11", CLANG_CXX_LANGUAGE_STANDARD="c++17",
                     OTHER_CFLAGS="-Wall -Wextra -Werror -fno-math-errno -DQP_NATIVE_ONLY -DQP_MAC_STORE=1",
                     DEBUG_INFORMATION_FORMAT="dwarf-with-dsym", ONLY_ACTIVE_ARCH="NO")
    objects[root].update(buildConfigurationList=config, compatibilityVersion="Xcode 14.0",
                         developmentRegion="zh-Hans", knownRegions=["zh-Hans", "en"], mainGroup=main,
                         productRefGroup=group, projectDirPath="", projectRoot="", targets=targets[::-1])
    (PROJECT / "project.pbxproj").write_bytes(plistlib.dumps(dict(archiveVersion="1", objectVersion="56",
                                                                 classes={}, objects=objects, rootObject=root)))


if __name__ == "__main__":
    prepare()
    project()
