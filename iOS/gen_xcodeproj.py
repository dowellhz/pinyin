#!/usr/bin/env python3
"""Generate iOS/QingPinIOS.xcodeproj using only the Python 3 standard library."""

import hashlib
import plistlib
from pathlib import Path


def oid(label: str) -> str:
    return hashlib.sha1(label.encode("utf-8")).hexdigest()[:24].upper()


def generate(ios_dir: Path) -> None:
    mac_plist = plistlib.loads((ios_dir.parent / "Resources" / "Info.plist").read_bytes())
    marketing_ver = str(mac_plist["CFBundleShortVersionString"])
    build_ver = str(mac_plist["CFBundleVersion"])
    proj_dir = ios_dir / "QingPinIOS.xcodeproj"
    scheme_dir = proj_dir / "xcshareddata" / "xcschemes"
    scheme_dir.mkdir(parents=True, exist_ok=True)

    app_sources = [
        ("App/main.m", "sourcecode.c.objc"),
        ("App/AppDelegate.m", "sourcecode.c.objc"),
        ("App/HomeViewController.m", "sourcecode.c.objc"),
        ("Keyboard/QPKeyboardTheme.m", "sourcecode.c.objc"),
        ("Shared/QPSharedConfig.m", "sourcecode.c.objc"),
        ("../Sources/Learning.m", "sourcecode.c.objc"),
        ("../Sources/Candidate.m", "sourcecode.c.objc"),
    ]

    kbd_sources = [
        ("../Sources/Candidate.m", "sourcecode.c.objc"),
        ("../Sources/Engine.m", "sourcecode.c.objc"),
        ("../Sources/English.m", "sourcecode.c.objc"),
        ("../Sources/Learning.m", "sourcecode.c.objc"),
        ("../Sources/QuickText.m", "sourcecode.c.objc"),
        ("../Sources/Session.m", "sourcecode.c.objc"),
        ("../Sources/SmartRanker.mm", "sourcecode.cpp.objcpp"),
        ("Shared/QPSharedConfig.m", "sourcecode.c.objc"),
        ("Keyboard/QPKeyboardTheme.m", "sourcecode.c.objc"),
        ("Keyboard/QPKeyGridView.m", "sourcecode.c.objc"),
        ("Keyboard/QPCandidateBarView.m", "sourcecode.c.objc"),
        ("Keyboard/QPExpandedCandidatesView.m", "sourcecode.c.objc"),
        ("Keyboard/QPThemePickerView.m", "sourcecode.c.objc"),
        ("Keyboard/KeyboardViewController.m", "sourcecode.c.objc"),
    ]

    ui_sources = [
        ("Tests/QingPinUITests.m", "sourcecode.c.objc"),
    ]

    all_files = {}
    for rel, ftype in app_sources + kbd_sources + ui_sources:
        all_files[rel] = ftype

    file_ref_ids = {rel: oid(f"fileref:{rel}") for rel in all_files}
    assets_ref = oid("fileref:App/Assets.xcassets")
    res_folder_ref = oid("fileref:../build/ios-resources/QingPinData")

    app_product_ref = oid("product:QingPin.app")
    kbd_product_ref = oid("product:QingPinKeyboard.appex")
    ui_product_ref = oid("product:QingPinUITests.xctest")

    fw_uikit = oid("fw:UIKit.framework")
    fw_foundation = oid("fw:Foundation.framework")
    fw_imageio = oid("fw:ImageIO.framework")
    fw_accelerate = oid("fw:Accelerate.framework")
    fw_sqlite = oid("fw:libsqlite3.tbd")
    fw_xctest = oid("fw:XCTest.framework")

    app_build_files = [(oid(f"bf:app:{rel}"), file_ref_ids[rel]) for rel, _ in app_sources]
    kbd_build_files = [(oid(f"bf:kbd:{rel}"), file_ref_ids[rel]) for rel, _ in kbd_sources]
    ui_build_files = [(oid(f"bf:ui:{rel}"), file_ref_ids[rel]) for rel, _ in ui_sources]

    bf_assets = oid("bf:app:Assets")
    bf_res_folder = oid("bf:kbd:Resources")
    manifests = {t: (oid(f"bf:{t}:privacy"), oid(f"ref:{t}:privacy")) for t in ("App", "Keyboard")}
    bf_embed_kbd = oid("bf:app:EmbedKbd")

    bf_app_uikit = oid("bf:app:uikit")
    bf_app_found = oid("bf:app:foundation")
    bf_app_imgio = oid("bf:app:imageio")
    bf_app_sql = oid("bf:app:sqlite")

    bf_kbd_uikit = oid("bf:kbd:uikit")
    bf_kbd_found = oid("bf:kbd:foundation")
    bf_kbd_imgio = oid("bf:kbd:imageio")
    bf_kbd_accel = oid("bf:kbd:accelerate")
    bf_kbd_sql = oid("bf:kbd:sqlite")

    bf_ui_xctest = oid("bf:ui:xctest")
    bf_ui_found = oid("bf:ui:foundation")

    store_config = oid("store:config")
    main_group = oid("group:main")
    products_group = oid("group:products")

    app_target = oid("target:QingPin")
    kbd_target = oid("target:QingPinKeyboard")
    ui_target = oid("target:QingPinUITests")
    project_obj = oid("project:QingPinIOS")

    prep_script_phase = oid("phase:kbd:prep")
    app_sources_phase = oid("phase:app:sources")
    app_fw_phase = oid("phase:app:fw")
    app_res_phase = oid("phase:app:res")
    app_embed_phase = oid("phase:app:embed")

    kbd_sources_phase = oid("phase:kbd:sources")
    kbd_fw_phase = oid("phase:kbd:fw")
    kbd_res_phase = oid("phase:kbd:res")

    ui_sources_phase = oid("phase:ui:sources")
    ui_fw_phase = oid("phase:ui:fw")

    dep_proxy = oid("proxy:kbd")
    target_dep = oid("dep:kbd")
    ui_dep_proxy = oid("proxy:app:for:ui")
    ui_target_dep = oid("dep:app:for:ui")

    proj_cfg_list = oid("cfglist:proj")
    proj_debug = oid("cfg:proj:Debug")
    proj_release = oid("cfg:proj:Release")

    app_cfg_list = oid("cfglist:app")
    app_debug = oid("cfg:app:Debug")
    app_release = oid("cfg:app:Release")

    kbd_cfg_list = oid("cfglist:kbd")
    kbd_debug = oid("cfg:kbd:Debug")
    kbd_release = oid("cfg:kbd:Release")

    ui_cfg_list = oid("cfglist:ui")
    ui_debug = oid("cfg:ui:Debug")
    ui_release = oid("cfg:ui:Release")

    lines = [
        "// !$*UTF8*$!",
        "{",
        "\tarchiveVersion = 1;",
        "\tclasses = {};",
        "\tobjectVersion = 56;",
        "\tobjects = {",
        "",
        "/* Begin PBXBuildFile section */",
    ]

    for bfid, frid in app_build_files + kbd_build_files + ui_build_files:
        lines.append(f"\t\t{bfid} = {{isa = PBXBuildFile; fileRef = {frid}; }};")
    lines.append(f"\t\t{bf_assets} = {{isa = PBXBuildFile; fileRef = {assets_ref}; }};")
    lines.append(f"\t\t{bf_res_folder} = {{isa = PBXBuildFile; fileRef = {res_folder_ref}; }};")
    lines.append(
        f"\t\t{bf_embed_kbd} = {{isa = PBXBuildFile; fileRef = {kbd_product_ref}; "
        f"settings = {{ATTRIBUTES = (RemoveHeadersOnCopy, CodeSignOnCopy, ); }}; }};"
    )
    for bfid, frid in [
        (bf_app_uikit, fw_uikit),
        (bf_app_found, fw_foundation),
        (bf_app_imgio, fw_imageio),
        (bf_app_sql, fw_sqlite),
        (bf_kbd_uikit, fw_uikit),
        (bf_kbd_found, fw_foundation),
        (bf_kbd_imgio, fw_imageio),
        (bf_kbd_accel, fw_accelerate),
        (bf_kbd_sql, fw_sqlite),
        (bf_ui_xctest, fw_xctest),
        (bf_ui_found, fw_foundation),
    ]:
        lines.append(f"\t\t{bfid} = {{isa = PBXBuildFile; fileRef = {frid}; }};")
    for build, ref in manifests.values():
        lines.append(f"\t\t{build} = {{isa = PBXBuildFile; fileRef = {ref}; }};")
    lines.append("/* End PBXBuildFile section */\n")

    lines += [
        "/* Begin PBXContainerItemProxy section */",
        f"\t\t{dep_proxy} = {{",
        "\t\t\tisa = PBXContainerItemProxy;",
        f"\t\t\tcontainerPortal = {project_obj};",
        "\t\t\tproxyType = 1;",
        f"\t\t\tremoteGlobalIDString = {kbd_target};",
        "\t\t\tremoteInfo = QingPinKeyboard;",
        "\t\t};",
        f"\t\t{ui_dep_proxy} = {{",
        "\t\t\tisa = PBXContainerItemProxy;",
        f"\t\t\tcontainerPortal = {project_obj};",
        "\t\t\tproxyType = 1;",
        f"\t\t\tremoteGlobalIDString = {app_target};",
        "\t\t\tremoteInfo = QingPin;",
        "\t\t};",
        "/* End PBXContainerItemProxy section */\n",
    ]

    lines += [
        "/* Begin PBXCopyFilesBuildPhase section */",
        f"\t\t{app_embed_phase} = {{",
        "\t\t\tisa = PBXCopyFilesBuildPhase;",
        "\t\t\tbuildActionMask = 2147483647;",
        '\t\t\tdstPath = "";',
        "\t\t\tdstSubfolderSpec = 13;",
        f"\t\t\tfiles = ({bf_embed_kbd}, );",
        '\t\t\tname = "Embed App Extensions";',
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;",
        "\t\t};",
        "/* End PBXCopyFilesBuildPhase section */\n",
    ]

    lines.append("/* Begin PBXFileReference section */")
    lines.append(f'\t\t{store_config} = {{isa = PBXFileReference; lastKnownFileType = text.xcconfig; path = "../Store.xcconfig"; sourceTree = SOURCE_ROOT; }};')
    for rel, ftype in sorted(all_files.items()):
        name = Path(rel).name
        lines.append(
            f'\t\t{file_ref_ids[rel]} = {{isa = PBXFileReference; lastKnownFileType = {ftype}; '
            f'name = "{name}"; path = "{rel}"; sourceTree = "<group>"; }};'
        )
    lines.append(
        f'\t\t{assets_ref} = {{isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; '
        f'name = Assets.xcassets; path = App/Assets.xcassets; sourceTree = "<group>"; }};'
    )
    lines.append(
        f'\t\t{res_folder_ref} = {{isa = PBXFileReference; lastKnownFileType = folder; '
        f'name = QingPinData; path = "../build/ios-resources/QingPinData"; sourceTree = "<group>"; }};'
    )
    lines.append(
        f'\t\t{app_product_ref} = {{isa = PBXFileReference; explicitFileType = wrapper.application; '
        f'includeInIndex = 0; path = QingPin.app; sourceTree = BUILT_PRODUCTS_DIR; }};'
    )
    lines.append(
        f'\t\t{kbd_product_ref} = {{isa = PBXFileReference; explicitFileType = "wrapper.app-extension"; '
        f'includeInIndex = 0; path = QingPinKeyboard.appex; sourceTree = BUILT_PRODUCTS_DIR; }};'
    )
    lines.append(
        f'\t\t{ui_product_ref} = {{isa = PBXFileReference; explicitFileType = wrapper.cfbundle; '
        f'includeInIndex = 0; path = QingPinUITests.xctest; sourceTree = BUILT_PRODUCTS_DIR; }};'
    )
    lines.append(
        f'\t\t{fw_uikit} = {{isa = PBXFileReference; lastKnownFileType = wrapper.framework; '
        f'name = UIKit.framework; path = System/Library/Frameworks/UIKit.framework; sourceTree = SDKROOT; }};'
    )
    lines.append(
        f'\t\t{fw_foundation} = {{isa = PBXFileReference; lastKnownFileType = wrapper.framework; '
        f'name = Foundation.framework; path = System/Library/Frameworks/Foundation.framework; sourceTree = SDKROOT; }};'
    )
    lines.append(
        f'\t\t{fw_imageio} = {{isa = PBXFileReference; lastKnownFileType = wrapper.framework; '
        f'name = ImageIO.framework; path = System/Library/Frameworks/ImageIO.framework; sourceTree = SDKROOT; }};'
    )
    lines.append(
        f'\t\t{fw_accelerate} = {{isa = PBXFileReference; lastKnownFileType = wrapper.framework; '
        f'name = Accelerate.framework; path = System/Library/Frameworks/Accelerate.framework; sourceTree = SDKROOT; }};'
    )
    lines.append(
        f'\t\t{fw_sqlite} = {{isa = PBXFileReference; lastKnownFileType = "sourcecode.text-based-dylib-definition"; '
        f'name = libsqlite3.tbd; path = usr/lib/libsqlite3.tbd; sourceTree = SDKROOT; }};'
    )
    lines.append(
        f'\t\t{fw_xctest} = {{isa = PBXFileReference; lastKnownFileType = wrapper.framework; '
        f'name = XCTest.framework; path = Library/Frameworks/XCTest.framework; sourceTree = DEVELOPER_DIR; }};'
    )
    for target, (_, ref) in manifests.items():
        lines.append(f'\t\t{ref} = {{isa = PBXFileReference; lastKnownFileType = text.xml; path = {target}/PrivacyInfo.xcprivacy; sourceTree = SOURCE_ROOT; }};')
    lines.append("/* End PBXFileReference section */\n")

    lines += [
        "/* Begin PBXFrameworksBuildPhase section */",
        f"\t\t{app_fw_phase} = {{",
        "\t\t\tisa = PBXFrameworksBuildPhase;",
        "\t\t\tbuildActionMask = 2147483647;",
        f"\t\t\tfiles = ({bf_app_uikit}, {bf_app_found}, {bf_app_imgio}, {bf_app_sql}, );",
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;",
        "\t\t};",
        f"\t\t{kbd_fw_phase} = {{",
        "\t\t\tisa = PBXFrameworksBuildPhase;",
        "\t\t\tbuildActionMask = 2147483647;",
        f"\t\t\tfiles = ({bf_kbd_uikit}, {bf_kbd_found}, {bf_kbd_imgio}, {bf_kbd_accel}, {bf_kbd_sql}, );",
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;",
        "\t\t};",
        f"\t\t{ui_fw_phase} = {{",
        "\t\t\tisa = PBXFrameworksBuildPhase;",
        "\t\t\tbuildActionMask = 2147483647;",
        f"\t\t\tfiles = ({bf_ui_xctest}, {bf_ui_found}, );",
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;",
        "\t\t};",
        "/* End PBXFrameworksBuildPhase section */\n",
    ]

    main_children = ", ".join(
        [file_ref_ids[r] for r in sorted(all_files)]
        + [store_config, assets_ref, res_folder_ref, fw_uikit, fw_foundation, fw_imageio, fw_accelerate, fw_sqlite, fw_xctest, products_group]
    )
    lines += [
        "/* Begin PBXGroup section */",
        f"\t\t{main_group} = {{",
        "\t\t\tisa = PBXGroup;",
        f"\t\t\tchildren = ({main_children}, );",
        '\t\t\tsourceTree = "<group>";',
        "\t\t};",
        f"\t\t{products_group} = {{",
        "\t\t\tisa = PBXGroup;",
        f"\t\t\tchildren = ({app_product_ref}, {kbd_product_ref}, {ui_product_ref}, );",
        "\t\t\tname = Products;",
        '\t\t\tsourceTree = "<group>";',
        "\t\t};",
        "/* End PBXGroup section */\n",
    ]

    lines += [
        "/* Begin PBXNativeTarget section */",
        f"\t\t{app_target} = {{",
        "\t\t\tisa = PBXNativeTarget;",
        f"\t\t\tbuildConfigurationList = {app_cfg_list};",
        f"\t\t\tbuildPhases = ({app_sources_phase}, {app_fw_phase}, {app_res_phase}, {app_embed_phase}, );",
        "\t\t\tbuildRules = ();",
        f"\t\t\tdependencies = ({target_dep}, );",
        "\t\t\tname = QingPin;",
        "\t\t\tproductName = QingPin;",
        f"\t\t\tproductReference = {app_product_ref};",
        '\t\t\tproductType = "com.apple.product-type.application";',
        "\t\t};",
        f"\t\t{kbd_target} = {{",
        "\t\t\tisa = PBXNativeTarget;",
        f"\t\t\tbuildConfigurationList = {kbd_cfg_list};",
        f"\t\t\tbuildPhases = ({prep_script_phase}, {kbd_sources_phase}, {kbd_fw_phase}, {kbd_res_phase}, );",
        "\t\t\tbuildRules = ();",
        "\t\t\tdependencies = ();",
        "\t\t\tname = QingPinKeyboard;",
        "\t\t\tproductName = QingPinKeyboard;",
        f"\t\t\tproductReference = {kbd_product_ref};",
        '\t\t\tproductType = "com.apple.product-type.app-extension";',
        "\t\t};",
        f"\t\t{ui_target} = {{",
        "\t\t\tisa = PBXNativeTarget;",
        f"\t\t\tbuildConfigurationList = {ui_cfg_list};",
        f"\t\t\tbuildPhases = ({ui_sources_phase}, {ui_fw_phase}, );",
        "\t\t\tbuildRules = ();",
        f"\t\t\tdependencies = ({ui_target_dep}, );",
        "\t\t\tname = QingPinUITests;",
        "\t\t\tproductName = QingPinUITests;",
        f"\t\t\tproductReference = {ui_product_ref};",
        '\t\t\tproductType = "com.apple.product-type.bundle.ui-testing";',
        "\t\t};",
        "/* End PBXNativeTarget section */\n",
    ]

    lines += [
        "/* Begin PBXProject section */",
        f"\t\t{project_obj} = {{",
        "\t\t\tisa = PBXProject;",
        "\t\t\tattributes = {",
        "\t\t\t\tBuildIndependentTargetsInParallel = 1;",
        "\t\t\t\tLastUpgradeCheck = 1600;",
        "\t\t\t\tTargetAttributes = {",
        f"\t\t\t\t\t{ui_target} = {{TestTargetID = {app_target}; }};",
        "\t\t\t\t};",
        "\t\t\t};",
        f"\t\t\tbuildConfigurationList = {proj_cfg_list};",
        '\t\t\tcompatibilityVersion = "Xcode 14.0";',
        "\t\t\tdevelopmentRegion = zh_CN;",
        "\t\t\thasScannedForEncodings = 0;",
        "\t\t\tknownRegions = (zh_CN, en, Base, );",
        f"\t\t\tmainGroup = {main_group};",
        f"\t\t\tproductRefGroup = {products_group};",
        '\t\t\tprojectDirPath = "";',
        '\t\t\tprojectRoot = "";',
        f"\t\t\ttargets = ({app_target}, {kbd_target}, {ui_target}, );",
        "\t\t};",
        "/* End PBXProject section */\n",
    ]

    lines += [
        "/* Begin PBXResourcesBuildPhase section */",
        f"\t\t{app_res_phase} = {{",
        "\t\t\tisa = PBXResourcesBuildPhase;",
        "\t\t\tbuildActionMask = 2147483647;",
        f"\t\t\tfiles = ({bf_assets}, {manifests['App'][0]}, );",
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;",
        "\t\t};",
        f"\t\t{kbd_res_phase} = {{",
        "\t\t\tisa = PBXResourcesBuildPhase;",
        "\t\t\tbuildActionMask = 2147483647;",
        f"\t\t\tfiles = ({bf_res_folder}, {manifests['Keyboard'][0]}, );",
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;",
        "\t\t};",
        "/* End PBXResourcesBuildPhase section */\n",
    ]

    script_cmd = 'bash \\"$SRCROOT/stage_resources.sh\\"\\n'
    lines += [
        "/* Begin PBXShellScriptBuildPhase section */",
        f"\t\t{prep_script_phase} = {{",
        "\t\t\tisa = PBXShellScriptBuildPhase;",
        "\t\t\talwaysOutOfDate = 1;",
        "\t\t\tbuildActionMask = 2147483647;",
        "\t\t\tfiles = ();",
        "\t\t\tinputFileListPaths = ();",
        "\t\t\tinputPaths = ("
        '"$(SRCROOT)/stage_resources.sh", '
        '"$(SRCROOT)/../Tools/lexicon.py", '
        '"$(SRCROOT)/../Tools/smart.py", '
        '"$(SRCROOT)/../Data/NOTICE.md", '
        '"$(SRCROOT)/../Data/base.tsv", '
        '"$(SRCROOT)/../Data/common.tsv", '
        '"$(SRCROOT)/../Data/domains.tsv", '
        '"$(SRCROOT)/../Data/phrases.tsv", '
        '"$(SRCROOT)/../Resources/short.qps", '
        '"$(SRCROOT)/../Resources/pairs.qpl", '
        '"$(SRCROOT)/../Resources/name-scores.json", '
        '"$(SRCROOT)/../Resources/Smart/lm.qpc", '
        '"$(SRCROOT)/../Resources/Smart/model.json", '
        '"$(SRCROOT)/../Resources/Smart/vocab.json", '
        '"$(SRCROOT)/../Resources/Smart/variants.qpv", '
        '"$(SRCROOT)/../Resources/Smart/NOTICE", '
        '"$(SRCROOT)/../Resources/Smart/LCCC-LICENSE", '
        ");",
        '\t\t\tname = "Stage Offline Lexicon & 8M Model";',
        "\t\t\toutputFileListPaths = ();",
        '\t\t\toutputPaths = ('
        '"$(SRCROOT)/../build/ios-resources/QingPinData/words.bin", '
        '"$(SRCROOT)/../build/ios-resources/QingPinData/short.qps", '
        '"$(SRCROOT)/../build/ios-resources/QingPinData/NOTICE.md", '
        '"$(SRCROOT)/../build/ios-resources/QingPinData/Smart/lm.qpc", '
        '"$(SRCROOT)/../build/ios-resources/QingPinData/Smart/LCCC-LICENSE", '
        ');',
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;",
        "\t\t\tshellPath = /bin/bash;",
        f'\t\t\tshellScript = "{script_cmd}";',
        "\t\t};",
        "/* End PBXShellScriptBuildPhase section */\n",
    ]

    app_src_list = ", ".join(b for b, _ in app_build_files)
    kbd_src_list = ", ".join(b for b, _ in kbd_build_files)
    ui_src_list = ", ".join(b for b, _ in ui_build_files)
    lines += [
        "/* Begin PBXSourcesBuildPhase section */",
        f"\t\t{app_sources_phase} = {{",
        "\t\t\tisa = PBXSourcesBuildPhase;",
        "\t\t\tbuildActionMask = 2147483647;",
        f"\t\t\tfiles = ({app_src_list}, );",
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;",
        "\t\t};",
        f"\t\t{kbd_sources_phase} = {{",
        "\t\t\tisa = PBXSourcesBuildPhase;",
        "\t\t\tbuildActionMask = 2147483647;",
        f"\t\t\tfiles = ({kbd_src_list}, );",
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;",
        "\t\t};",
        f"\t\t{ui_sources_phase} = {{",
        "\t\t\tisa = PBXSourcesBuildPhase;",
        "\t\t\tbuildActionMask = 2147483647;",
        f"\t\t\tfiles = ({ui_src_list}, );",
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;",
        "\t\t};",
        "/* End PBXSourcesBuildPhase section */\n",
    ]

    lines += [
        "/* Begin PBXTargetDependency section */",
        f"\t\t{target_dep} = {{",
        "\t\t\tisa = PBXTargetDependency;",
        f"\t\t\ttarget = {kbd_target};",
        f"\t\t\ttargetProxy = {dep_proxy};",
        "\t\t};",
        f"\t\t{ui_target_dep} = {{",
        "\t\t\tisa = PBXTargetDependency;",
        f"\t\t\ttarget = {app_target};",
        f"\t\t\ttargetProxy = {ui_dep_proxy};",
        "\t\t};",
        "/* End PBXTargetDependency section */\n",
    ]

    def proj_settings(opt: str, debug_flag: str) -> str:
        return (
            "\t\t\t\tALWAYS_SEARCH_USER_PATHS = NO;\n"
            "\t\t\t\tCLANG_CXX_LANGUAGE_STANDARD = \"c++17\";\n"
            "\t\t\t\tCLANG_ENABLE_MODULES = YES;\n"
            "\t\t\t\tCLANG_ENABLE_OBJC_ARC = YES;\n"
            "\t\t\t\tCODE_SIGN_STYLE = Automatic;\n"
            "\t\t\t\tCOPY_PHASE_STRIP = NO;\n"
            "\t\t\t\tGCC_C_LANGUAGE_STANDARD = c11;\n"
            "\t\t\t\tGCC_WARN_64_TO_32_BIT_CONVERSION = NO;\n"
            f"\t\t\t\tGCC_OPTIMIZATION_LEVEL = {opt};\n"
            f"\t\t\t\tGCC_PREPROCESSOR_DEFINITIONS = (\"QP_NATIVE_ONLY=1\", {debug_flag}\"$(inherited)\");\n"
            "\t\t\t\tHEADER_SEARCH_PATHS = (\"$(SRCROOT)/../Sources\", \"$(SRCROOT)/Shared\", \"$(SRCROOT)/Keyboard\", \"$(SRCROOT)/App\");\n"
            "\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = 16.4;\n"
            "\t\t\t\tOTHER_CFLAGS = (\"-Wall\", \"-Wextra\", \"-Werror\");\n"
            "\t\t\t\tOTHER_CPLUSPLUSFLAGS = (\"-Wall\", \"-Wextra\", \"-Werror\", \"-fno-math-errno\");\n"
            "\t\t\t\tSDKROOT = iphoneos;\n"
            "\t\t\t\tTARGETED_DEVICE_FAMILY = \"1,2\";\n"
        )

    app_extra = (
        "\t\t\t\tASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;\n"
        "\t\t\t\tCODE_SIGN_ENTITLEMENTS = Shared/ZiZai.entitlements;\n"
        "\t\t\t\tINFOPLIST_FILE = App/Info.plist;\n"
        "\t\t\t\tLD_RUNPATH_SEARCH_PATHS = (\"$(inherited)\", \"@executable_path/Frameworks\");\n"
        f"\t\t\t\tMARKETING_VERSION = {marketing_ver};\n"
        f"\t\t\t\tCURRENT_PROJECT_VERSION = {build_ver};\n"
        "\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = \"$(ZIZAI_BUNDLE_ID)\";\n"
        "\t\t\t\tPRODUCT_NAME = \"$(TARGET_NAME)\";\n"
    )

    kbd_extra = (
        "\t\t\t\tAPPLICATION_EXTENSION_API_ONLY = YES;\n"
        "\t\t\t\tCODE_SIGN_ENTITLEMENTS = Shared/ZiZai.entitlements;\n"
        "\t\t\t\tINFOPLIST_FILE = Keyboard/Info.plist;\n"
        "\t\t\t\tLD_RUNPATH_SEARCH_PATHS = (\"$(inherited)\", \"@executable_path/Frameworks\", \"@executable_path/../../Frameworks\");\n"
        f"\t\t\t\tMARKETING_VERSION = {marketing_ver};\n"
        f"\t\t\t\tCURRENT_PROJECT_VERSION = {build_ver};\n"
        "\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = \"$(ZIZAI_BUNDLE_ID).keyboard\";\n"
        "\t\t\t\tPRODUCT_NAME = \"$(TARGET_NAME)\";\n"
        "\t\t\t\tSKIP_INSTALL = YES;\n"
    )

    ui_extra = (
        "\t\t\t\tINFOPLIST_FILE = Tests/UITests-Info.plist;\n"
        "\t\t\t\tLD_RUNPATH_SEARCH_PATHS = (\"$(inherited)\", \"@executable_path/Frameworks\", \"@loader_path/Frameworks\");\n"
        f"\t\t\t\tMARKETING_VERSION = {marketing_ver};\n"
        f"\t\t\t\tCURRENT_PROJECT_VERSION = {build_ver};\n"
        "\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = \"$(ZIZAI_BUNDLE_ID).uitests\";\n"
        "\t\t\t\tPRODUCT_NAME = \"$(TARGET_NAME)\";\n"
        "\t\t\t\tTEST_TARGET_NAME = QingPin;\n"
    )

    lines += [
        "/* Begin XCBuildConfiguration section */",
        f"\t\t{proj_debug} = {{",
        "\t\t\tisa = XCBuildConfiguration;",
        f"\t\t\tbaseConfigurationReference = {store_config};",
        "\t\t\tbuildSettings = {",
        proj_settings("0", '"DEBUG=1", ').rstrip("\n"),
        "\t\t\t};",
        "\t\t\tname = Debug;",
        "\t\t};",
        f"\t\t{proj_release} = {{",
        "\t\t\tisa = XCBuildConfiguration;",
        f"\t\t\tbaseConfigurationReference = {store_config};",
        "\t\t\tbuildSettings = {",
        proj_settings("3", "").rstrip("\n"),
        "\t\t\t};",
        "\t\t\tname = Release;",
        "\t\t};",
        f"\t\t{app_debug} = {{",
        "\t\t\tisa = XCBuildConfiguration;",
        "\t\t\tbuildSettings = {",
        app_extra.rstrip("\n"),
        "\t\t\t};",
        "\t\t\tname = Debug;",
        "\t\t};",
        f"\t\t{app_release} = {{",
        "\t\t\tisa = XCBuildConfiguration;",
        "\t\t\tbuildSettings = {",
        app_extra.rstrip("\n"),
        "\t\t\t};",
        "\t\t\tname = Release;",
        "\t\t};",
        f"\t\t{kbd_debug} = {{",
        "\t\t\tisa = XCBuildConfiguration;",
        "\t\t\tbuildSettings = {",
        kbd_extra.rstrip("\n"),
        "\t\t\t};",
        "\t\t\tname = Debug;",
        "\t\t};",
        f"\t\t{kbd_release} = {{",
        "\t\t\tisa = XCBuildConfiguration;",
        "\t\t\tbuildSettings = {",
        kbd_extra.rstrip("\n"),
        "\t\t\t};",
        "\t\t\tname = Release;",
        "\t\t};",
        f"\t\t{ui_debug} = {{",
        "\t\t\tisa = XCBuildConfiguration;",
        "\t\t\tbuildSettings = {",
        ui_extra.rstrip("\n"),
        "\t\t\t};",
        "\t\t\tname = Debug;",
        "\t\t};",
        f"\t\t{ui_release} = {{",
        "\t\t\tisa = XCBuildConfiguration;",
        "\t\t\tbuildSettings = {",
        ui_extra.rstrip("\n"),
        "\t\t\t};",
        "\t\t\tname = Release;",
        "\t\t};",
        "/* End XCBuildConfiguration section */\n",
        "/* Begin XCConfigurationList section */",
        f"\t\t{proj_cfg_list} = {{",
        "\t\t\tisa = XCConfigurationList;",
        f"\t\t\tbuildConfigurations = ({proj_debug}, {proj_release}, );",
        "\t\t\tdefaultConfigurationIsVisible = 0;",
        "\t\t\tdefaultConfigurationName = Release;",
        "\t\t};",
        f"\t\t{app_cfg_list} = {{",
        "\t\t\tisa = XCConfigurationList;",
        f"\t\t\tbuildConfigurations = ({app_debug}, {app_release}, );",
        "\t\t\tdefaultConfigurationIsVisible = 0;",
        "\t\t\tdefaultConfigurationName = Release;",
        "\t\t};",
        f"\t\t{kbd_cfg_list} = {{",
        "\t\t\tisa = XCConfigurationList;",
        f"\t\t\tbuildConfigurations = ({kbd_debug}, {kbd_release}, );",
        "\t\t\tdefaultConfigurationIsVisible = 0;",
        "\t\t\tdefaultConfigurationName = Release;",
        "\t\t};",
        f"\t\t{ui_cfg_list} = {{",
        "\t\t\tisa = XCConfigurationList;",
        f"\t\t\tbuildConfigurations = ({ui_debug}, {ui_release}, );",
        "\t\t\tdefaultConfigurationIsVisible = 0;",
        "\t\t\tdefaultConfigurationName = Release;",
        "\t\t};",
        "/* End XCConfigurationList section */",
        "\t};",
        f"\trootObject = {project_obj};",
        "}",
    ]

    (proj_dir / "project.pbxproj").write_text("\n".join(lines) + "\n", encoding="utf-8")

    scheme_xml = f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1600" version="1.7">
   <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{app_target}" BuildableName="QingPin.app" BlueprintName="QingPin" ReferencedContainer="container:QingPinIOS.xcodeproj"/>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration="Release" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES">
      <Testables>
         <TestableReference skipped="NO">
            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{ui_target}" BuildableName="QingPinUITests.xctest" BlueprintName="QingPinUITests" ReferencedContainer="container:QingPinIOS.xcodeproj"/>
         </TestableReference>
      </Testables>
   </TestAction>
   <LaunchAction buildConfiguration="Release" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES">
      <BuildableProductRunnable runnableDebuggingMode="0">
         <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{app_target}" BuildableName="QingPin.app" BlueprintName="QingPin" ReferencedContainer="container:QingPinIOS.xcodeproj"/>
      </BuildableProductRunnable>
   </LaunchAction>
</Scheme>
"""
    (scheme_dir / "QingPin.xcscheme").write_text(scheme_xml, encoding="utf-8")


if __name__ == "__main__":
    generate(Path(__file__).resolve().parent)
