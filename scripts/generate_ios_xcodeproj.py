#!/usr/bin/env python3
"""Generate SCITRecomp/ios/SCITRecomp.xcodeproj for native arm64 iOS builds."""
import hashlib
import os
import glob

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
IOS_DIR = os.path.join(ROOT, "ios")
PROJ_DIR = os.path.join(IOS_DIR, "SCITRecomp.xcodeproj")
os.makedirs(PROJ_DIR, exist_ok=True)

# Preserve user's existing DEVELOPMENT_TEAM if already configured in Xcode
existing_team = ""
existing_pbx = os.path.join(PROJ_DIR, "project.pbxproj")
if os.path.isfile(existing_pbx):
    import re
    with open(existing_pbx, "r", encoding="utf-8", errors="ignore") as f:
        m = re.search(r'DEVELOPMENT_TEAM\s*=\s*([A-Z0-9]+);', f.read())
        if m:
            existing_team = m.group(1)


def uid(tag: str) -> str:
    return hashlib.sha1(tag.encode("utf-8")).hexdigest()[:24].upper()


# Collect sources relative to ios/ (so paths begin with ../)
rt_cpp = [
    "../runtime/guest_mem.cpp",
    "../runtime/thunk_bridge.cpp",
    "../runtime/win32_kernel.cpp",
    "../runtime/win32_user.cpp",
    "../runtime/steam_stub.cpp",
    "../runtime/input_sdl.cpp",
    "../runtime/d3d9_shader_msl.cpp",
]
rt_mm = [
    "../runtime/d3d9_metal.mm",
    "../runtime/d3dx9.mm",
    "../runtime/fmod_coreaudio.mm",
    "../runtime/ios_platform.mm",
    "../runtime/main.mm",
]
gen_c = sorted(
    [os.path.relpath(p, IOS_DIR) for p in glob.glob(os.path.join(ROOT, "generated", "shard_*.c"))]
)
gen_c.append("../generated/recomp_registry.c")

frameworks = [
    "UIKit.framework",
    "Foundation.framework",
    "Metal.framework",
    "QuartzCore.framework",
    "AudioToolbox.framework",
    "AVFoundation.framework",
    "GameController.framework",
    "ImageIO.framework",
    "CoreGraphics.framework",
]

file_refs = []
build_files = []
sources_phase = []
frameworks_phase = []
resources_phase = []
rt_group_children = []
gen_group_children = []
ios_group_children = []
fw_group_children = []


def add_source(rel_path: str, group_list: list, extra_flags: str = ""):
    name = os.path.basename(rel_path)
    fid = uid("fileref:" + rel_path)
    bid = uid("buildfile:" + rel_path)
    if rel_path.endswith(".mm"):
        ft = "sourcecode.cpp.objcpp"
    elif rel_path.endswith(".cpp"):
        ft = "sourcecode.cpp.cpp"
    else:
        ft = "sourcecode.c.c"
    file_refs.append(
        f'\t\t{fid} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = {ft}; name = "{name}"; path = "{rel_path}"; sourceTree = "<group>"; }};'
    )
    settings = f' settings = {{COMPILER_FLAGS = "{extra_flags}"; }};' if extra_flags else ""
    build_files.append(
        f'\t\t{bid} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {fid} /* {name} */;{settings} }};'
    )
    sources_phase.append(f'\t\t\t\t{bid} /* {name} in Sources */,')
    group_list.append(f'\t\t\t\t{fid} /* {name} */,')


for p in rt_cpp:
    add_source(p, rt_group_children, "-O2 -std=c++17 -Wno-unused-parameter")

for p in rt_mm:
    add_source(p, rt_group_children, "-O2 -std=c++17 -fobjc-arc -Wno-unused-parameter")

for p in gen_c:
    # shard_031.c contains a 4.9MB shaderMagic parser that hits an LLVM compile-time blowup at -O1/-O2
    opt = "-O0" if os.path.basename(p) == "shard_031.c" else "-O2"
    add_source(p, gen_group_children, f"{opt} -g0 -std=c11 -fno-strict-aliasing -Wno-unused-label -Wno-unused-variable -Wno-everything")

# Frameworks
for fw in frameworks:
    fid = uid("fwref:" + fw)
    bid = uid("fwbuild:" + fw)
    file_refs.append(
        f'\t\t{fid} /* {fw} */ = {{isa = PBXFileReference; lastKnownFileType = wrapper.framework; name = "{fw}"; path = "System/Library/Frameworks/{fw}"; sourceTree = SDKROOT; }};'
    )
    build_files.append(
        f'\t\t{bid} /* {fw} in Frameworks */ = {{isa = PBXBuildFile; fileRef = {fid} /* {fw} */; }};'
    )
    frameworks_phase.append(f'\t\t\t\t{bid} /* {fw} in Frameworks */,')
    fw_group_children.append(f'\t\t\t\t{fid} /* {fw} */,')

# iOS Resources: LaunchScreen.storyboard, Assets.xcassets, Info.plist, Entitlements
def add_ios_file(name: str, ftype: str, in_resources: bool):
    fid = uid("iosfile:" + name)
    file_refs.append(
        f'\t\t{fid} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = {ftype}; path = "{name}"; sourceTree = "<group>"; }};'
    )
    ios_group_children.append(f'\t\t\t\t{fid} /* {name} */,')
    if in_resources:
        bid = uid("iosres:" + name)
        build_files.append(
            f'\t\t{bid} /* {name} in Resources */ = {{isa = PBXBuildFile; fileRef = {fid} /* {name} */; }};'
        )
        resources_phase.append(f'\t\t\t\t{bid} /* {name} in Resources */,')


add_ios_file("Info.plist", "text.plist.xml", False)
add_ios_file("SCITRecomp.entitlements", "text.plist.entitlements", False)
add_ios_file("Assets.xcassets", "folder.assetcatalog", True)

# Product .app reference
prod_id = uid("product:app")
file_refs.append(
    f'\t\t{prod_id} /* Santa Claus in Trouble HD.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = "Santa Claus in Trouble HD.app"; sourceTree = BUILT_PRODUCTS_DIR; }};'
)

root_group_id = uid("group:root")
rt_group_id = uid("group:runtime")
gen_group_id = uid("group:generated")
ios_group_id = uid("group:ios")
fw_group_id = uid("group:frameworks")
prod_group_id = uid("group:products")

src_phase_id = uid("phase:sources")
fw_phase_id = uid("phase:frameworks")
res_phase_id = uid("phase:resources")
copy_phase_id = uid("phase:copy_gamedata")

target_id = uid("target:app")
project_id = uid("project:root")
proj_cfg_list_id = uid("cfglist:project")
tgt_cfg_list_id = uid("cfglist:target")
proj_dbg_id = uid("cfg:proj:debug")
proj_rel_id = uid("cfg:proj:release")
tgt_dbg_id = uid("cfg:tgt:debug")
tgt_rel_id = uid("cfg:tgt:release")

copy_script_raw = """GAME_SRC="${PROJECT_DIR}/../../Santa Claus in Trouble"
GAME_DST="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/GameData"
if [ ! -f "${GAME_SRC}/SantaClausInTrouble.exe" ]; then
  echo "error: Missing original game folder at ${GAME_SRC}"
  exit 1
fi
if [ "${SCIT_SKIP_GAMEDATA:-0}" = "1" ]; then
  echo "[iOS] Skipping GameData copy (SCIT_SKIP_GAMEDATA=1)"
  exit 0
fi
mkdir -p "${GAME_DST}"
rsync -a --delete --exclude "log.txt" --exclude "useroptions.bin" --exclude "savegame*.bin" "${GAME_SRC}/" "${GAME_DST}/"
"""
copy_script = copy_script_raw.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")

common_target_settings = """\
				ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;
				CLANG_CXX_LANGUAGE_STANDARD = "c++17";
				CLANG_ENABLE_OBJC_ARC = YES;
				CODE_SIGN_ENTITLEMENTS = SCITRecomp.entitlements;
				CODE_SIGN_STYLE = Automatic;
				CURRENT_PROJECT_VERSION = 1;""" + (f'\n\t\t\t\tDEVELOPMENT_TEAM = {existing_team};' if existing_team else '') + """
				ENABLE_BITCODE = NO;
				GCC_C_LANGUAGE_STANDARD = c11;
				HEADER_SEARCH_PATHS = (
					"$(inherited)",
					"$(PROJECT_DIR)/../runtime",
				);
				INFOPLIST_FILE = Info.plist;
				IPHONEOS_DEPLOYMENT_TARGET = 16.0;
				LD_RUNPATH_SEARCH_PATHS = "$(inherited) @executable_path/Frameworks";
				MARKETING_VERSION = 1.0;
				PRODUCT_BUNDLE_IDENTIFIER = com.scitrecomp.SantaClausInTroubleHD;
				PRODUCT_NAME = "Santa Claus in Trouble HD";
				SDKROOT = iphoneos;
				SUPPORTED_PLATFORMS = "iphoneos iphonesimulator";
				SUPPORTS_MACCATALYST = NO;
				TARGETED_DEVICE_FAMILY = "1,2";"""

pbxproj = f"""// !$*UTF8*$!
{{
	archiveVersion = 1;
	classes = {{
	}};
	objectVersion = 56;
	objects = {{

/* Begin PBXBuildFile section */
{chr(10).join(build_files)}
/* End PBXBuildFile section */

/* Begin PBXFileReference section */
{chr(10).join(file_refs)}
/* End PBXFileReference section */

/* Begin PBXFrameworksBuildPhase section */
		{fw_phase_id} /* Frameworks */ = {{
			isa = PBXFrameworksBuildPhase;
			buildActionMask = 2147483647;
			files = (
{chr(10).join(frameworks_phase)}
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXGroup section */
		{root_group_id} = {{
			isa = PBXGroup;
			children = (
				{ios_group_id} /* iOS */,
				{rt_group_id} /* Runtime */,
				{gen_group_id} /* Generated */,
				{fw_group_id} /* Frameworks */,
				{prod_group_id} /* Products */,
			);
			sourceTree = "<group>";
		}};
		{ios_group_id} /* iOS */ = {{
			isa = PBXGroup;
			children = (
{chr(10).join(ios_group_children)}
			);
			name = iOS;
			sourceTree = "<group>";
		}};
		{rt_group_id} /* Runtime */ = {{
			isa = PBXGroup;
			children = (
{chr(10).join(rt_group_children)}
			);
			name = Runtime;
			sourceTree = "<group>";
		}};
		{gen_group_id} /* Generated */ = {{
			isa = PBXGroup;
			children = (
{chr(10).join(gen_group_children)}
			);
			name = Generated;
			sourceTree = "<group>";
		}};
		{fw_group_id} /* Frameworks */ = {{
			isa = PBXGroup;
			children = (
{chr(10).join(fw_group_children)}
			);
			name = Frameworks;
			sourceTree = "<group>";
		}};
		{prod_group_id} /* Products */ = {{
			isa = PBXGroup;
			children = (
				{prod_id} /* Santa Claus in Trouble HD.app */,
			);
			name = Products;
			sourceTree = "<group>";
		}};
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
		{target_id} /* SCITRecomp */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {tgt_cfg_list_id} /* Build configuration list for PBXNativeTarget "SCITRecomp" */;
			buildPhases = (
				{src_phase_id} /* Sources */,
				{fw_phase_id} /* Frameworks */,
				{res_phase_id} /* Resources */,
				{copy_phase_id} /* Copy GameData */,
			);
			buildRules = (
			);
			dependencies = (
			);
			name = SCITRecomp;
			productName = "Santa Claus in Trouble HD";
			productReference = {prod_id} /* Santa Claus in Trouble HD.app */;
			productType = "com.apple.product-type.application";
		}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
		{project_id} /* Project object */ = {{
			isa = PBXProject;
			attributes = {{
				BuildIndependentTargetsInParallel = 1;
				LastUpgradeCheck = 1600;
			}};
			buildConfigurationList = {proj_cfg_list_id} /* Build configuration list for PBXProject "SCITRecomp" */;
			compatibilityVersion = "Xcode 14.0";
			developmentRegion = en;
			hasScannedForEncodings = 0;
			knownRegions = (
				en,
				Base,
			);
			mainGroup = {root_group_id};
			productRefGroup = {prod_group_id} /* Products */;
			projectDirPath = "";
			projectRoot = "";
			targets = (
				{target_id} /* SCITRecomp */,
			);
		}};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
		{res_phase_id} /* Resources */ = {{
			isa = PBXResourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
{chr(10).join(resources_phase)}
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXResourcesBuildPhase section */

/* Begin PBXShellScriptBuildPhase section */
		{copy_phase_id} /* Copy GameData */ = {{
			isa = PBXShellScriptBuildPhase;
			alwaysOutOfDate = 1;
			buildActionMask = 2147483647;
			files = (
			);
			inputPaths = (
			);
			name = "Copy GameData";
			outputPaths = (
			);
			runOnlyForDeploymentPostprocessing = 0;
			shellPath = /bin/sh;
			shellScript = "{copy_script}";
		}};
/* End PBXShellScriptBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
		{src_phase_id} /* Sources */ = {{
			isa = PBXSourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
{chr(10).join(sources_phase)}
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXSourcesBuildPhase section */

/* Begin XCBuildConfiguration section */
		{proj_dbg_id} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ALWAYS_SEARCH_USER_PATHS = NO;
				CLANG_CXX_LANGUAGE_STANDARD = "c++17";
				CLANG_ENABLE_OBJC_ARC = YES;
				GCC_OPTIMIZATION_LEVEL = 2;
				IPHONEOS_DEPLOYMENT_TARGET = 16.0;
				ONLY_ACTIVE_ARCH = YES;
				SDKROOT = iphoneos;
			}};
			name = Debug;
		}};
		{proj_rel_id} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ALWAYS_SEARCH_USER_PATHS = NO;
				CLANG_CXX_LANGUAGE_STANDARD = "c++17";
				CLANG_ENABLE_OBJC_ARC = YES;
				GCC_OPTIMIZATION_LEVEL = 2;
				IPHONEOS_DEPLOYMENT_TARGET = 16.0;
				SDKROOT = iphoneos;
			}};
			name = Release;
		}};
		{tgt_dbg_id} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
{common_target_settings}
				GCC_OPTIMIZATION_LEVEL = 2;
			}};
			name = Debug;
		}};
		{tgt_rel_id} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
{common_target_settings}
				GCC_OPTIMIZATION_LEVEL = 2;
			}};
			name = Release;
		}};
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
		{proj_cfg_list_id} /* Build configuration list for PBXProject "SCITRecomp" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{proj_dbg_id} /* Debug */,
				{proj_rel_id} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
		{tgt_cfg_list_id} /* Build configuration list for PBXNativeTarget "SCITRecomp" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{tgt_dbg_id} /* Debug */,
				{tgt_rel_id} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
/* End XCConfigurationList section */
	}};
	rootObject = {project_id} /* Project object */;
}}
"""

out_path = os.path.join(PROJ_DIR, "project.pbxproj")
with open(out_path, "w", encoding="utf-8") as f:
    f.write(pbxproj)

# Also write a shared Xcode scheme so both Xcode UI and `xcodebuild -scheme SCITRecomp` work immediately
scheme_dir = os.path.join(PROJ_DIR, "xcshareddata", "xcschemes")
os.makedirs(scheme_dir, exist_ok=True)
xcscheme = f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion = "1600" version = "1.7">
   <BuildAction parallelizeBuildables = "YES" buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "YES" buildForProfiling = "YES" buildForArchiving = "YES" buildForAnalyzing = "YES">
            <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "{target_id}" BuildableName = "Santa Claus in Trouble HD.app" BlueprintName = "SCITRecomp" ReferencedContainer = "container:SCITRecomp.xcodeproj">
            </BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <LaunchAction buildConfiguration = "Release" selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle = "0" useCustomWorkingDirectory = "NO" ignoresPersistentStateOnLaunch = "NO" debugDocumentVersioning = "YES" debugServiceExtension = "internal" allowLocationSimulation = "YES">
      <BuildableProductRunnable runnableDebuggingMode = "0">
         <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "{target_id}" BuildableName = "Santa Claus in Trouble HD.app" BlueprintName = "SCITRecomp" ReferencedContainer = "container:SCITRecomp.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </LaunchAction>
</Scheme>
"""
with open(os.path.join(scheme_dir, "SCITRecomp.xcscheme"), "w", encoding="utf-8") as f:
    f.write(xcscheme)

print(f"[ios] Generated {out_path} ({len(rt_cpp)+len(rt_mm)} runtime + {len(gen_c)} generated sources)")
