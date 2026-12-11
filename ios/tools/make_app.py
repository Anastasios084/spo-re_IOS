#!/usr/bin/env python3
"""Link, sign and (optionally) install and launch Spore Native for iOS.

  1. ios/tools/build_ios.py has compiled the translated game and the runtime for arm64 iOS into
     <work>/build/sporenative-ios/objects.txt (a linker file list);
  2. this script writes ios/app/SporeNative.xcodeproj (ios/tools/gen_xcodeproj.py: one app target, the app shell
     ios/app/main.m + stack_switch.s, linked with that file list) and builds it with xcodebuild, which signs it with
     the team's development certificate (automatic signing; a free team's profile lasts 7 days);
  3. --install / --launch put it on a connected device (xcrun devicectl).

    SPORE_WORK_DIR=<converter work folder> python3 -P ios/tools/make_app.py --team TEAMID --bundle-id ID [--install --launch]
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import time

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
APP_DIR = os.path.join(ROOT, "ios", "app")
WORK = os.environ.get("SPORE_WORK_DIR") or ROOT
FLIST = os.path.join(WORK, "build", "sporenative-ios", "objects.txt")
FRAMEWORKS = ["UIKit", "Foundation", "CoreGraphics", "QuartzCore", "Metal", "AudioToolbox", "AVFoundation", "GameController",
              "CoreHaptics", "UniformTypeIdentifiers"]


def run(argv, **kw):
    print("+ " + " ".join(argv), flush=True)
    return subprocess.run(argv, **kw)


def devices():
    out = os.path.join(os.environ.get("TMPDIR", "/tmp"), "spore-devices.json")
    subprocess.run(["xcrun", "devicectl", "list", "devices", "--json-output", out], capture_output=True)
    try:
        return json.load(open(out))["result"]["devices"]
    except (OSError, KeyError, ValueError):
        return []


BACKUP_ROOT = os.path.expanduser("~/Library/Application Support/spore-native-ios-backups")
BACKUP_KEEP = 20
# The player's data in the app's container: saves, editor saves and settings (Library/Application Support), and
# the creations (Documents/My Spore Creations). The game files in Documents are not copied.
BACKUP_PATHS = ["Library/Application Support/Spore Native", "Documents/My Spore Creations"]


def backup_saves(dev, bundle_id):
    """Copies the player's data off the device before an install replaces the app. An install keeps the container
    (same team and bundle id), so this guards against the cases where it does not: a deleted app, a changed bundle
    id. Returns the backup folder, or None when the app is not installed yet."""
    dest = os.path.join(BACKUP_ROOT, time.strftime("%Y-%m-%d_%H-%M-%S"))
    got = 0
    for src in BACKUP_PATHS:
        r = subprocess.run(["xcrun", "devicectl", "device", "copy", "from", "--device", dev, "--domain-type",
                            "appDataContainer", "--domain-identifier", bundle_id, "--source", src, "--destination",
                            os.path.join(dest, os.path.basename(src))], capture_output=True, text=True)
        got += r.returncode == 0
    if not got:
        shutil.rmtree(dest, ignore_errors=True)
        return None
    old = sorted(d for d in os.listdir(BACKUP_ROOT) if os.path.isdir(os.path.join(BACKUP_ROOT, d)))
    for d in old[:-BACKUP_KEEP]:
        shutil.rmtree(os.path.join(BACKUP_ROOT, d), ignore_errors=True)
    return dest


def make_icon(exe, out_dir):
    """Assets.xcassets with the game's own icon from the player's SporeApp.exe (tools/bundle/exe_icon.py reads it;
    sips re-encodes it at 1024 px). Like the macOS bundle's icon it stays in the ignored build folder."""
    sys.path.insert(0, os.path.join(ROOT, "tools", "bundle"))
    import exe_icon
    _, png = exe_icon.pe_icon_png(exe)
    cat = os.path.join(out_dir, "Assets.xcassets")
    ic = os.path.join(cat, "AppIcon.appiconset")
    os.makedirs(ic, exist_ok=True)
    src = os.path.join(ic, "src.png")
    open(src, "wb").write(png)
    if subprocess.run(["sips", "-s", "format", "png", "-z", "1024", "1024", src, "--out", os.path.join(ic, "icon-1024.png")],
                      capture_output=True).returncode:
        return None
    os.remove(src)
    json.dump({"info": {"author": "xcode", "version": 1}}, open(os.path.join(cat, "Contents.json"), "w"))
    json.dump({"images": [{"filename": "icon-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}],
               "info": {"author": "xcode", "version": 1}}, open(os.path.join(ic, "Contents.json"), "w"))
    return cat


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--team", required=True, help="Apple development team ID")
    ap.add_argument("--bundle-id", required=True)
    ap.add_argument("--device", default="", help="devicectl device id (default: the one connected iPhone/iPad)")
    ap.add_argument("--install", action="store_true")
    ap.add_argument("--launch", action="store_true")
    ap.add_argument("--configuration", default="Release")
    a = ap.parse_args()
    if not os.path.exists(FLIST):
        raise SystemExit("no %s: run ios/tools/build_ios.py first" % FLIST)
    gen = [sys.executable, "-P", os.path.join(ROOT, "ios", "tools", "gen_xcodeproj.py"), "--name", "SporeNative",
           "--bundle-id", a.bundle_id, "--team", a.team, "--out", APP_DIR, "--source", "main.m", "--source",
           "stack_switch.s", "--info-plist", "Info.plist", "--entitlements", "SporeNative.entitlements",
           "--ldflag=-filelist", "--ldflag=" + FLIST, "--ldflag=-lc++"]
    for f in FRAMEWORKS:
        gen += ["--framework", f]
    exe = os.environ.get("SPORE_EXE") or ""
    if exe and os.path.exists(exe):
        try:
            cat = make_icon(exe, os.path.join(APP_DIR, "build"))
        except SystemExit as e:
            cat = None
            print("no icon: %s" % e)
        if cat:
            gen += ["--resource", os.path.relpath(cat, APP_DIR), "--setting", "ASSETCATALOG_COMPILER_APPICON_NAME=AppIcon"]
    gen += ["--resource", "Settings.bundle"]   # the Settings app's page (Interface Size)
    if run(gen).returncode:
        raise SystemExit("gen_xcodeproj failed")
    sym = os.path.join(APP_DIR, "build")
    b = run(["xcodebuild", "-project", os.path.join(APP_DIR, "SporeNative.xcodeproj"), "-target", "SporeNative",
             "-configuration", a.configuration, "-sdk", "iphoneos", "-allowProvisioningUpdates",
             "-allowProvisioningDeviceRegistration", "SYMROOT=" + sym, "build"], capture_output=True, text=True)
    log = os.path.join(sym, "xcodebuild.log")
    os.makedirs(sym, exist_ok=True)
    open(log, "w").write(b.stdout + b.stderr)
    if b.returncode:
        lines = [l for l in (b.stdout + b.stderr).splitlines() if "error" in l.lower() or "undefined" in l.lower()]
        sys.stderr.write("\n".join(lines[:60]) + "\n")
        raise SystemExit("xcodebuild failed (full log %s)" % log)
    app = os.path.join(sym, a.configuration + "-iphoneos", "SporeNative.app")
    print("built %s" % app)
    if not (a.install or a.launch):
        return 0
    dev = a.device
    if not dev:
        ds = [d for d in devices() if d.get("connectionProperties", {}).get("tunnelState") != "unavailable"
              and d.get("hardwareProperties", {}).get("platform") == "iOS"]
        if not ds:
            raise SystemExit("no connected iOS device")
        dev = ds[0]["identifier"]
    if a.install:
        b = backup_saves(dev, a.bundle_id)
        print("saves backed up to %s" % b if b else "no saves on the device yet (first install)")
    if a.install and run(["xcrun", "devicectl", "device", "install", "app", "--device", dev, app]).returncode:
        raise SystemExit("install failed")
    if a.launch and run(["xcrun", "devicectl", "device", "process", "launch", "--device", dev,
                         "--terminate-existing", a.bundle_id]).returncode:
        raise SystemExit("launch failed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
