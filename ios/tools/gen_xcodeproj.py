#!/usr/bin/env python3
"""Write a minimal Xcode project for one iOS app target.

Xcode is used only to sign and provision (automatic signing with the user's team); the heavy
objects are built by tools/link/build.py and handed to the target as prebuilt object files
or a linker file list.

    python3 -P ios/tools/gen_xcodeproj.py --name SporeProbe --bundle-id org.example.SporeProbe \
        --team ABCDE12345 --out ios/probe --source main.m --framework UIKit \
        --entitlements SporeProbe.entitlements --info-plist Info.plist
"""
import argparse
import hashlib
import os


def oid(*parts):
    return hashlib.sha1("/".join(parts).encode()).hexdigest()[:24].upper()


def q(s):
    s = str(s)
    if s and all(c.isalnum() or c in "._/" for c in s) and not s[0].isdigit():
        return s
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", required=True)
    ap.add_argument("--bundle-id", required=True)
    ap.add_argument("--team", required=True)
    ap.add_argument("--out", required=True, help="folder that gets NAME.xcodeproj (sources are relative to it)")
    ap.add_argument("--source", action="append", default=[])
    ap.add_argument("--framework", action="append", default=[])
    ap.add_argument("--entitlements", default="")
    ap.add_argument("--info-plist", required=True)
    ap.add_argument("--deployment", default="17.0")
    ap.add_argument("--families", default="1,2", help="TARGETED_DEVICE_FAMILY (1 iPhone, 2 iPad)")
    ap.add_argument("--ldflag", action="append", default=[], help="extra OTHER_LDFLAGS entries")
    ap.add_argument("--cflag", action="append", default=[], help="extra OTHER_CFLAGS entries")
    ap.add_argument("--header-path", action="append", default=[])
    ap.add_argument("--no-arc", action="store_true")
    ap.add_argument("--resource", action="append", default=[], help="file or folder copied into the app")
    ap.add_argument("--setting", action="append", default=[], help="extra target build setting KEY=VALUE")
    a = ap.parse_args()

    n = a.name
    P = oid(n, "project")
    T = oid(n, "target")
    G = oid(n, "group.main")
    PG = oid(n, "group.products")
    FG = oid(n, "group.frameworks")
    APP = oid(n, "product")
    SRC = oid(n, "phase.sources")
    FW = oid(n, "phase.frameworks")
    RES = oid(n, "phase.resources")
    CL_P = oid(n, "cfglist.project")
    CL_T = oid(n, "cfglist.target")
    objs = []

    def add(i, body):
        objs.append("\t\t%s = {\n%s\t\t};" % (i, "".join("\t\t\t%s = %s;\n" % (k, v) for k, v in body)))

    file_refs, build_files, src_build, fw_build, res_build = [], [], [], [], []
    for s in a.source:
        fr, bf = oid(n, "fr", s), oid(n, "bf", s)
        ft = {"m": "sourcecode.c.objc", "c": "sourcecode.c.c", "mm": "sourcecode.cpp.objcpp",
              "swift": "sourcecode.swift", "metal": "sourcecode.metal", "s": "sourcecode.asm"}.get(s.rsplit(".", 1)[-1], "text")
        add(fr, [("isa", "PBXFileReference"), ("lastKnownFileType", ft), ("path", q(s)), ("sourceTree", q("<group>"))])
        add(bf, [("isa", "PBXBuildFile"), ("fileRef", fr)])
        file_refs.append(fr)
        src_build.append(bf)
    fw_refs = []
    for f in a.framework:
        fr, bf = oid(n, "fwr", f), oid(n, "fwb", f)
        add(fr, [("isa", "PBXFileReference"), ("lastKnownFileType", "wrapper.framework"), ("name", q(f + ".framework")),
                 ("path", q("System/Library/Frameworks/%s.framework" % f)), ("sourceTree", "SDKROOT")])
        add(bf, [("isa", "PBXBuildFile"), ("fileRef", fr)])
        fw_refs.append(fr)
        fw_build.append(bf)
    for r in a.resource:
        fr, bf = oid(n, "rr", r), oid(n, "rb", r)
        ft = {".xcassets": "folder.assetcatalog", ".bundle": "wrapper.plug-in", "": "folder"}.get(os.path.splitext(r)[1], "file")
        add(fr, [("isa", "PBXFileReference"), ("lastKnownFileType", ft), ("path", q(r)), ("sourceTree", q("<group>"))])
        add(bf, [("isa", "PBXBuildFile"), ("fileRef", fr)])
        file_refs.append(fr)
        res_build.append(bf)
    for extra in [a.info_plist] + ([a.entitlements] if a.entitlements else []):
        fr = oid(n, "fr", extra)
        add(fr, [("isa", "PBXFileReference"), ("lastKnownFileType", "text.plist.xml"), ("path", q(extra)),
                 ("sourceTree", q("<group>"))])
        file_refs.append(fr)
    add(APP, [("isa", "PBXFileReference"), ("explicitFileType", "wrapper.application"), ("includeInIndex", "0"),
              ("path", q(n + ".app")), ("sourceTree", "BUILT_PRODUCTS_DIR")])

    lst = lambda ids: "(\n" + "".join("\t\t\t\t%s,\n" % i for i in ids) + "\t\t\t)"
    add(PG, [("isa", "PBXGroup"), ("children", lst([APP])), ("name", "Products"), ("sourceTree", q("<group>"))])
    add(FG, [("isa", "PBXGroup"), ("children", lst(fw_refs)), ("name", "Frameworks"), ("sourceTree", q("<group>"))])
    add(G, [("isa", "PBXGroup"), ("children", lst(file_refs + [FG, PG])), ("sourceTree", q("<group>"))])
    add(SRC, [("isa", "PBXSourcesBuildPhase"), ("buildActionMask", "2147483647"), ("files", lst(src_build)),
              ("runOnlyForDeploymentPostprocessing", "0")])
    add(FW, [("isa", "PBXFrameworksBuildPhase"), ("buildActionMask", "2147483647"), ("files", lst(fw_build)),
             ("runOnlyForDeploymentPostprocessing", "0")])
    add(RES, [("isa", "PBXResourcesBuildPhase"), ("buildActionMask", "2147483647"), ("files", lst(res_build)),
              ("runOnlyForDeploymentPostprocessing", "0")])

    def settings(d):
        out = "{\n"
        for k, v in d.items():
            if isinstance(v, list):
                v = "(\n" + "".join("\t\t\t\t\t%s,\n" % q(x) for x in v) + "\t\t\t\t)"
            else:
                v = q(v)
            out += "\t\t\t\t%s = %s;\n" % (k, v)
        return out + "\t\t\t}"

    proj_common = {"ALWAYS_SEARCH_USER_PATHS": "NO", "CLANG_ENABLE_OBJC_ARC": "NO" if a.no_arc else "YES",
                   "IPHONEOS_DEPLOYMENT_TARGET": a.deployment, "SDKROOT": "iphoneos", "ENABLE_BITCODE": "NO"}
    tgt = {"PRODUCT_NAME": n, "PRODUCT_BUNDLE_IDENTIFIER": a.bundle_id, "DEVELOPMENT_TEAM": a.team,
           "CODE_SIGN_STYLE": "Automatic", "INFOPLIST_FILE": a.info_plist, "TARGETED_DEVICE_FAMILY": a.families,
           "ARCHS": "arm64", "ONLY_ACTIVE_ARCH": "YES", "GENERATE_INFOPLIST_FILE": "NO",
           "ENABLE_USER_SCRIPT_SANDBOXING": "NO", "DEAD_CODE_STRIPPING": "NO",
           # the runtime finds its optional packages and hooks with dlsym on the main executable: keep global symbols
           "STRIP_INSTALLED_PRODUCT": "NO", "COPY_PHASE_STRIP": "NO", "STRIP_STYLE": "non-global",
           "DEPLOYMENT_POSTPROCESSING": "NO", "DEBUG_INFORMATION_FORMAT": "dwarf",
           "OTHER_LDFLAGS": ["$(inherited)"] + a.ldflag, "OTHER_CFLAGS": ["$(inherited)"] + a.cflag,
           "HEADER_SEARCH_PATHS": ["$(inherited)"] + a.header_path}
    if a.entitlements:
        tgt["CODE_SIGN_ENTITLEMENTS"] = a.entitlements
    for kv in a.setting:
        k, _, v = kv.partition("=")
        tgt[k] = v
    cfgs = {}
    for scope, base in (("project", proj_common), ("target", tgt)):
        for c in ("Debug", "Release"):
            i = oid(n, "cfg", scope, c)
            s = dict(base)
            if scope == "project":
                s["GCC_OPTIMIZATION_LEVEL"] = "0" if c == "Debug" else "s"
                if c == "Debug":
                    s["DEBUG_INFORMATION_FORMAT"] = "dwarf"
            add(i, [("isa", "XCBuildConfiguration"), ("buildSettings", settings(s)), ("name", c)])
            cfgs.setdefault(scope, []).append(i)
    add(CL_P, [("isa", "XCConfigurationList"), ("buildConfigurations", lst(cfgs["project"])),
               ("defaultConfigurationIsVisible", "0"), ("defaultConfigurationName", "Release")])
    add(CL_T, [("isa", "XCConfigurationList"), ("buildConfigurations", lst(cfgs["target"])),
               ("defaultConfigurationIsVisible", "0"), ("defaultConfigurationName", "Release")])
    add(T, [("isa", "PBXNativeTarget"), ("buildConfigurationList", CL_T), ("buildPhases", lst([SRC, FW, RES])),
            ("buildRules", "(\n\t\t\t)"), ("dependencies", "(\n\t\t\t)"), ("name", q(n)), ("productName", q(n)),
            ("productReference", APP), ("productType", q("com.apple.product-type.application"))])
    add(P, [("isa", "PBXProject"), ("buildConfigurationList", CL_P), ("compatibilityVersion", q("Xcode 14.0")),
            ("developmentRegion", "en"), ("hasScannedForEncodings", "0"), ("knownRegions", "(\n\t\t\t\ten,\n\t\t\t\tBase,\n\t\t\t)"),
            ("mainGroup", G), ("productRefGroup", PG), ("projectDirPath", q("")), ("projectRoot", q("")),
            ("targets", lst([T])),
            ("attributes", "{\n\t\t\t\tTargetAttributes = {\n\t\t\t\t\t%s = {\n\t\t\t\t\t\tDevelopmentTeam = %s;\n"
                           "\t\t\t\t\t\tProvisioningStyle = Automatic;\n\t\t\t\t\t};\n\t\t\t\t};\n\t\t\t}" % (T, a.team))])
    body = "// !$*UTF8*$!\n{\n\tarchiveVersion = 1;\n\tclasses = {\n\t};\n\tobjectVersion = 56;\n\tobjects = {\n%s\n\t};\n" \
           "\trootObject = %s;\n}\n" % ("\n".join(objs), P)
    d = os.path.join(a.out, n + ".xcodeproj")
    os.makedirs(d, exist_ok=True)
    open(os.path.join(d, "project.pbxproj"), "w").write(body)
    print(d)


if __name__ == "__main__":
    main()
