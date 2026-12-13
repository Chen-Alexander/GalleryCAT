"""生成 Xcode 工程（project.pbxproj），让用户能直接双击打开，不强制安装 XcodeGen。

用法：
    python tools/gen_xcodeproj.py           # 生成 ios/GalleryCAT.xcodeproj
    python tools/gen_xcodeproj.py --check   # 额外做结构自检（括号配对、引用完整性）
"""
from __future__ import annotations

import hashlib
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
IOS = ROOT / "ios"
APP = IOS / "GalleryCAT"
OUT = IOS / "GalleryCAT.xcodeproj"

BUNDLE_ID = "com.gallerycat.ios"
TARGET = "GalleryCAT"
DEPLOYMENT_TARGET = "16.0"
SWIFT_VERSION = "5.0"

SKIP_NAMES = {"Info.plist"}


def uid(*parts: str) -> str:
    return hashlib.md5("|".join(parts).encode("utf-8")).hexdigest().upper()[:24]


# ---------------------------------------------------------------- 文件树


class Node:
    def __init__(self, path: Path, is_dir: bool):
        self.path = path
        self.is_dir = is_dir
        self.children: list[Node] = []
        self.id = uid("group" if is_dir else "fileref", path.relative_to(IOS).as_posix())

    @property
    def name(self) -> str:
        return self.path.name

    @property
    def rel(self) -> str:
        return self.path.relative_to(IOS).as_posix()


def scan(path: Path) -> Node:
    node = Node(path, True)
    for entry in sorted(path.iterdir(), key=lambda p: (not p.is_dir(), p.name)):
        if entry.name in SKIP_NAMES or entry.name.startswith("."):
            continue
        if entry.is_dir():
            node.children.append(scan(entry))
        elif entry.suffix in {".swift", ".h", ".m"}:
            node.children.append(Node(entry, False))
    return node


def collect(node: Node, *, sources: list[Node], refs: list[Node], groups: list[Node]) -> None:
    if node.is_dir:
        groups.append(node)
        for c in node.children:
            collect(c, sources=sources, refs=refs, groups=groups)
    else:
        refs.append(node)
        if node.path.suffix == ".swift":
            sources.append(node)


# ---------------------------------------------------------------- 生成


def file_type(node: Node) -> str:
    if node.name.endswith(".xcassets"):
        return "folder.assetcatalog"
    return {
        ".swift": "sourcecode.swift",
        ".h": "sourcecode.c.h",
        ".m": "sourcecode.c.objc",
        ".plist": "text.plist.xml",
        ".png": "image.png",
    }.get(node.path.suffix, "text")


def build_text() -> str:
    tree = scan(APP)

    # Info.plist 挂成文件引用（不进 Resources）
    plist = Node(APP / "Info.plist", False)
    plist.id = uid("fileref", "Info.plist")

    sources: list[Node] = []
    refs: list[Node] = []
    groups: list[Node] = []
    collect(tree, sources=sources, refs=refs, groups=groups)
    refs.append(plist)

    app_group = tree
    products_group_id = uid("group", "Products")
    main_group_id = uid("group", "MAIN")
    app_product_ref = uid("fileref", "PRODUCT")
    target_id = uid("target", TARGET)
    project_id = uid("project", TARGET)
    proj_cfg_list = uid("cfglist", "project")
    target_cfg_list = uid("cfglist", "target")
    proj_debug = uid("cfg", "project", "Debug")
    proj_release = uid("cfg", "project", "Release")
    target_debug = uid("cfg", "target", "Debug")
    target_release = uid("cfg", "target", "Release")
    sources_phase = uid("phase", "sources")
    frameworks_phase = uid("phase", "frameworks")
    resources_phase = uid("phase", "resources")

    build_files = []
    for s in sources:
        build_files.append(
            f"\t\t{uid('buildfile', s.rel)} /* {s.name} in Sources */ = "
            f"{{isa = PBXBuildFile; fileRef = {s.id} /* {s.name} */; }};"
        )

    assets_node = next(
        (c for c in tree.children if c.name.endswith(".xcassets")), None
    )
    assets_build_id = ""
    if assets_node is not None:
        assets_build_id = uid("buildfile", assets_node.rel)
        build_files.append(
            f"\t\t{assets_build_id} /* {assets_node.name} in Resources */ = "
            f"{{isa = PBXBuildFile; fileRef = {assets_node.id}; }};"
        )

    file_refs = []
    for r in refs:
        if r is app_group:
            continue
        file_refs.append(
            f"\t\t{r.id} /* {r.name} */ = {{isa = PBXFileReference; lastKnownFileType = {file_type(r)}; "
            f"path = {r.name}; sourceTree = \"<group>\"; }};"
        )

    group_blocks = []

    def emit_group(node: Node, is_root: bool = False) -> None:
        children = []
        for c in node.children:
            if c.is_dir:
                children.append(c.id)
            else:
                children.append(c.id)
        if is_root:
            children.append(plist.id)
        child_text = "".join(f"\t\t\t\t{c},\n" for c in children)
        group_blocks.append(
            f"\t\t{node.id} /* {node.name} */ = {{\n"
            f"\t\t\tisa = PBXGroup;\n"
            f"\t\t\tchildren = (\n{child_text}\t\t\t);\n"
            f"\t\t\tpath = {node.name};\n"
            f"\t\t\tsourceTree = \"<group>\";\n"
            f"\t\t}};"
        )
        for c in node.children:
            if c.is_dir:
                emit_group(c)

    emit_group(tree, is_root=True)

    src_text = "".join(f"\t\t\t\t{uid('buildfile', s.rel)} /* {s.name} in Sources */,\n" for s in sources)

    project_settings = f"""
\t\t\t\tALWAYS_SEARCH_USER_PATHS = NO;
\t\t\t\tCLANG_ENABLE_MODULES = YES;
\t\t\t\tCLANG_ENABLE_OBJC_ARC = YES;
\t\t\t\tCOPY_PHASE_STRIP = NO;
\t\t\t\tENABLE_BITCODE = NO;
\t\t\t\tGCC_C_LANGUAGE_STANDARD = gnu11;
\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = {DEPLOYMENT_TARGET};
\t\t\t\tSDKROOT = iphoneos;
\t\t\t\tSWIFT_STRICT_CONCURRENCY = minimal;
\t\t\t\tSWIFT_VERSION = {SWIFT_VERSION};
\t\t\t\tTARGETED_DEVICE_FAMILY = "1,2";
"""

    target_settings = f"""
\t\t\t\tASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;
\t\t\t\tASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME = AccentColor;
\t\t\t\tCODE_SIGN_STYLE = Automatic;
\t\t\t\tCURRENT_PROJECT_VERSION = 1;
\t\t\t\tGENERATE_INFOPLIST_FILE = NO;
\t\t\t\tINFOPLIST_FILE = GalleryCAT/Info.plist;
\t\t\t\tLD_RUNPATH_SEARCH_PATHS = (
\t\t\t\t\t"$(inherited)",
\t\t\t\t\t"@executable_path/Frameworks",
\t\t\t\t);
\t\t\t\tMARKETING_VERSION = 1.0;
\t\t\t\tOTHER_LDFLAGS = (
\t\t\t\t\t"$(inherited)",
\t\t\t\t\t"-lsqlite3",
\t\t\t\t);
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = {BUNDLE_ID};
\t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
\t\t\t\tSWIFT_EMIT_LOC_STRINGS = YES;
\t\t\t\tSWIFT_OBJC_BRIDGING_HEADER = "GalleryCAT/Support/GalleryCAT-Bridging-Header.h";
\t\t\t\tSWIFT_OPTIMIZATION_LEVEL = "-Onone";
\t\t\t\tTARGETED_DEVICE_FAMILY = 1;
"""

    return f"""// !$*UTF8*$!
{{
\tarchiveVersion = 1;
\tclasses = {{
\t}};
\tobjectVersion = 56;
\tobjects = {{

/* Begin PBXBuildFile section */
{chr(10).join(build_files)}
/* End PBXBuildFile section */

/* Begin PBXFileReference section */
{chr(10).join(file_refs)}
\t\t{app_product_ref} /* {TARGET}.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = {TARGET}.app; sourceTree = BUILT_PRODUCTS_DIR; }};
/* End PBXFileReference section */

/* Begin PBXFrameworksBuildPhase section */
\t\t{frameworks_phase} /* Frameworks */ = {{
\t\t\tisa = PBXFrameworksBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXGroup section */
\t\t{main_group_id} = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
\t\t\t\t{app_group.id} /* {app_group.name} */,
\t\t\t\t{products_group_id} /* Products */,
\t\t\t);
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{products_group_id} /* Products */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
\t\t\t\t{app_product_ref} /* {TARGET}.app */,
\t\t\t);
\t\t\tname = Products;
\t\t\tsourceTree = "<group>";
\t\t}};
{chr(10).join(group_blocks)}
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
\t\t{target_id} /* {TARGET} */ = {{
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = {target_cfg_list} /* Build configuration list for PBXNativeTarget "{TARGET}" */;
\t\t\tbuildPhases = (
\t\t\t\t{sources_phase} /* Sources */,
\t\t\t\t{frameworks_phase} /* Frameworks */,
\t\t\t\t{resources_phase} /* Resources */,
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t);
\t\t\tname = {TARGET};
\t\t\tproductName = {TARGET};
\t\t\tproductReference = {app_product_ref} /* {TARGET}.app */;
\t\t\tproductType = "com.apple.product-type.application";
\t\t}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
\t\t{project_id} /* Project object */ = {{
\t\t\tisa = PBXProject;
\t\t\tattributes = {{
\t\t\t\tBuildIndependentTargetsInParallel = 1;
\t\t\t\tLastSwiftUpdateCheck = 1500;
\t\t\t\tLastUpgradeCheck = 1500;
\t\t\t\tTargetAttributes = {{
\t\t\t\t\t{target_id} = {{
\t\t\t\t\t\tCreatedOnToolsVersion = 15.0;
\t\t\t\t\t}};
\t\t\t\t}};
\t\t\t}};
\t\t\tbuildConfigurationList = {proj_cfg_list} /* Build configuration list for PBXProject "{TARGET}" */;
\t\t\tcompatibilityVersion = "Xcode 14.0";
\t\t\tdevelopmentRegion = en;
\t\t\thasScannedForEncodings = 0;
\t\t\tknownRegions = (
\t\t\t\ten,
\t\t\t\tBase,
\t\t\t);
\t\t\tmainGroup = {main_group_id};
\t\t\tproductRefGroup = {products_group_id} /* Products */;
\t\t\tprojectDirPath = "";
\t\t\tprojectRoot = "";
\t\t\ttargets = (
\t\t\t\t{target_id} /* {TARGET} */,
\t\t\t);
\t\t}};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
\t\t{resources_phase} /* Resources */ = {{
\t\t\tisa = PBXResourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t\t{assets_build_id},
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXResourcesBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
\t\t{sources_phase} /* Sources */ = {{
\t\t\tisa = PBXSourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
{src_text}\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXSourcesBuildPhase section */

/* Begin XCBuildConfiguration section */
\t\t{proj_debug} /* Debug */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{{project_settings}\t\t\t}};
\t\t\tname = Debug;
\t\t}};
\t\t{proj_release} /* Release */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{{project_settings}\t\t\t}};
\t\t\tname = Release;
\t\t}};
\t\t{target_debug} /* Debug */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{{target_settings}\t\t\t}};
\t\t\tname = Debug;
\t\t}};
\t\t{target_release} /* Release */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{{target_settings}\t\t\t}};
\t\t\tname = Release;
\t\t}};
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
\t\t{proj_cfg_list} /* Build configuration list for PBXProject "{TARGET}" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{proj_debug} /* Debug */,
\t\t\t\t{proj_release} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
\t\t{target_cfg_list} /* Build configuration list for PBXNativeTarget "{TARGET}" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{target_debug} /* Debug */,
\t\t\t\t{target_release} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
/* End XCConfigurationList section */
\t}};
\trootObject = {project_id} /* Project object */;
}}
"""


def validate(text: str) -> list[str]:
    errors = []
    if text.count("{") != text.count("}"):
        errors.append(f"花括号不匹配：{text.count('{')} vs {text.count('}')}")
    if text.count("(") != text.count(")"):
        errors.append(f"圆括号不匹配：{text.count('(')} vs {text.count(')')}")

    defined = set()
    for line in text.splitlines():
        stripped = line.strip()
        if " = {" in stripped:
            head = stripped.split(" ", 1)[0].strip()
            if len(head) == 24 and all(c in "0123456789ABCDEF" for c in head):
                defined.add(head)
    referenced = set()
    for line in text.splitlines():
        for token in line.replace("(", " ").replace(")", " ").replace(",", " ").replace(";", " ").split():
            if len(token) == 24 and all(c in "0123456789ABCDEF" for c in token):
                referenced.add(token)
    missing = referenced - defined
    if missing:
        errors.append("引用未定义对象：" + ", ".join(sorted(missing)))
    return errors


def main() -> int:
    text = build_text()
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / "project.pbxproj").write_text(text, encoding="utf-8")
    print(f"written: {OUT / 'project.pbxproj'} ({len(text)} bytes)")
    if "--check" in sys.argv:
        errors = validate(text)
        for e in errors:
            print("ERROR:", e)
        if errors:
            return 1
        print("structure check: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
