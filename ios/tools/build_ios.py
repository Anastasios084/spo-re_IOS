#!/usr/bin/env python3
"""Build the iOS objects of Spore Native: the translated program and the runtime, for arm64 iOS.

Same compile rules, sources and link support as tools/link/build.py (imported, not copied). What differs:
  - every compile gets the iOS target and SDK (-target arm64-apple-ios<min> -isysroot <iphoneos SDK>)
  - the AppKit host files of runtime/platform/macos are replaced by the UIKit host in ios/platform
    (window, events, audio output, clipboard, links), and runtime/d3d9metal/src/mt_mac.m by ios/platform/mt_ios.m
  - runtime/image/src/main.c is compiled with main renamed to sg_runtime_main: the app's main starts UIKit and
    calls it on the game thread (ios/app/main.m)
The result is a linker file list (<work>/build/sporenative-ios/objects.txt) that the Xcode project in ios/app
links with its own entry point and signs (ios/tools/make_app.py).

    SPORE_WORK_DIR=<converter work folder> SPORE_EXE=<SporeApp.exe> python3 -P ios/tools/build_ios.py --src <work>/build/harness/src
"""
import argparse
import importlib.util
import json
import os
import subprocess
import sys
import time

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
spec = importlib.util.spec_from_file_location("spore_link_build", os.path.join(ROOT, "tools", "link", "build.py"))
B = importlib.util.module_from_spec(spec)
spec.loader.exec_module(B)

IOS = os.path.join(ROOT, "ios")
OUT = os.path.join(B.WORK, "build", "sporenative-ios")
MIN_IOS = "17.0"


def sdk_path():
    return subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], capture_output=True, text=True,
                          check=True).stdout.strip()


def ios_sources(pk):
    """runtime_sources() with the AppKit host swapped for the UIKit one."""
    mac = os.path.join(ROOT, "runtime", "platform", "macos", "src")
    plat = os.path.join(IOS, "platform")
    drop = {os.path.join(mac, f) for f in ("sp_window.m", "sp_coreaudio.c", "sp_clipboard.m", "sp_open.m",
                                           "sp_dragdrop.m")}
    pk["platform"] = [f for f in pk["platform"] if f not in drop] + \
        [os.path.join(plat, f) for f in ("sp_ios_window.m", "sp_ios_audio.m", "sp_ios_clipboard.m", "sp_ios_open.m")]
    pk["d3d9metal"] = [f for f in pk["d3d9metal"] if os.path.basename(f) != "mt_mac.m"] + [os.path.join(plat, "mt_ios.m")]
    main_c = os.path.join(ROOT, "runtime", "image", "src", "main.c")
    pk["image"] = [f for f in pk["image"] if f != main_c]
    return pk, main_c


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--src", required=True, help="translated C (the converter's <work>/build/harness/src)")
    ap.add_argument("--jobs", type=int, default=os.cpu_count() or 8)
    ap.add_argument("--opt", default="-O2")
    ap.add_argument("--runtime-only", action="store_true", help="compile the runtime only (porting checks)")
    a = ap.parse_args()
    os.makedirs(OUT, exist_ok=True)
    t0 = time.time()
    # -mcpu: the oldest CPU iOS 17 runs on (A12, iPhone XS/XR) instead of the target's A7 default: ARMv8.3 with LSE
    # atomics (single CAS/LDADD instructions for the guest's LOCK-prefixed operations instead of LL/SC loops);
    # tuned for current cores. Floating point is unchanged (GEN_FLAGS keep -ffp-contract=off).
    tgt = ["-target", "arm64-apple-ios" + MIN_IOS, "-isysroot", sdk_path(), "-mcpu=apple-a12", "-mtune=apple-a19"]
    rep = {"date": time.strftime("%Y-%m-%d %H:%M"), "target": tgt[1], "opt": a.opt}

    tus = [] if a.runtime_only else sorted(os.path.join(a.src, f) for f in os.listdir(a.src) if f.endswith(".c"))
    inc = ["-I" + os.path.join(ROOT, "runtime", "include"), "-I" + os.path.join(ROOT, "recomp", "include")]
    tag = os.path.basename(a.src.rstrip("/")) + a.opt.replace("-", "")
    gen_objs, rep["compile_game"] = ([], {}) if a.runtime_only else B.compile_set(tus, os.path.join(OUT, "obj", tag), B.GEN_FLAGS + [a.opt] + inc + tgt,
                                                  a.jobs, "translated code (iOS)")

    pk, main_c = ios_sources(B.runtime_sources())
    for name in ("core", "win32", "platform"):
        pk[name] = [f for f in pk[name] if not B.has_main(f)]
    incs = ["-I" + d for d in B.include_dirs()] + ["-I" + os.path.join(IOS, "platform")]
    rt_flags = ["-std=c11"] + B.RT_FLAGS + incs + ['-DSG_REPO_ROOT="%s"' % ROOT, "-DSPORE_IOS=1"] + tgt
    rt_objs, failed = [], []
    rep["compile_runtime"] = {}
    for name, files in pk.items():
        if not files:
            continue
        try:
            objs, rep["compile_runtime"][name] = B.compile_set(files, os.path.join(OUT, "obj", "runtime"),
                                                           rt_flags + (B.METAL_FLAGS if name == "d3d9metal" else []),
                                                           a.jobs, "runtime/" + name + " (iOS)")
        except SystemExit as e:
            failed.append("%s: %s" % (name, e))
            continue
        rt_objs += objs
    if failed:
        raise SystemExit("runtime packages failed: " + "; ".join(failed))
    objs, _ = B.compile_set([main_c], os.path.join(OUT, "obj", "entry"), rt_flags + ["-Dmain=sg_runtime_main"], 1,
                            "runtime entry (iOS)")
    rt_objs += objs

    if a.runtime_only:
        B.log("runtime compiled for iOS (%d objects)" % len(rt_objs))
        return 0
    gdir = os.path.join(OUT, "gen")
    g = subprocess.run([sys.executable, "-P", os.path.join(ROOT, "tools", "link", "gen_link.py"), "--src", a.src,
                        "--out", gdir, "--no-image"], cwd=ROOT, capture_output=True, text=True)
    if g.returncode:
        sys.stderr.write(g.stderr)
        raise SystemExit("gen_link failed")
    link_objs, _ = B.compile_set([os.path.join(gdir, "dispatch.c"), os.path.join(gdir, "image_none.c")],
                                 os.path.join(OUT, "obj", "gen"),
                                 ["-std=c11", "-O1", "-I" + os.path.join(ROOT, "runtime", "include")] + tgt, a.jobs,
                                 "link support (iOS)")
    bucket_o = os.path.join(OUT, "obj", "gen", "buckets.s.o")
    subprocess.run(["clang"] + tgt + ["-c", os.path.join(gdir, "buckets.s"), "-o", bucket_o], check=True)

    allobjs = gen_objs + rt_objs + link_objs + [bucket_o]
    flist = os.path.join(OUT, "objects.txt")
    open(flist, "w").write("\n".join(allobjs) + "\n")
    rep["objects"] = len(allobjs)
    rep["total_s"] = round(time.time() - t0, 1)
    json.dump(rep, open(os.path.join(OUT, "build-report.json"), "w"), indent=1)
    B.log("iOS objects: %d, file list %s (%.0f s)" % (len(allobjs), flist, rep["total_s"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
