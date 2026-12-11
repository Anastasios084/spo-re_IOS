# Spore Native for iPhone and iPad

The same translated game and runtime as the macOS build, compiled for arm64 iOS, with a UIKit host in place of
the AppKit one. No emulation: the game code is the recompiled C, run natively.

## What is iOS-specific

| Piece | File | Notes |
|---|---|---|
| Window, touch, keys, lifecycle | `platform/sp_ios_window.m` | the `sp_mac_*` host API of `runtime/platform/macos/include/sp_macos.h`, on UIKit |
| Audio | `platform/sp_ios_audio.m` | one RemoteIO unit; each DirectSound buffer is a voice with its own AudioConverter |
| Clipboard, links | `platform/sp_ios_clipboard.m`, `platform/sp_ios_open.m` | UIPasteboard, UIApplication openURL |
| Metal layer glue | `platform/mt_ios.m` | replaces `runtime/d3d9metal/src/mt_mac.m` |
| App shell | `app/main.m`, `app/stack_switch.s` | scene lifecycle; the runtime runs on the main thread over a 64 MiB stack (iOS gives the main thread 1 MiB) |
| Runtime changes | `TARGET_OS_IPHONE` guards | `image/src/main.c`, `image/src/dispatch_rt.c` (no `mach_vm.h` on iOS), `d3d9metal` present and resources (no `displaySyncEnabled`, no managed storage) |

Everything else (core, HLE, Win32, COM, D3D9→Metal, DirectSound, the message queue, the guest USER32 layer)
builds unchanged.

## Build

What you need:

- The macOS requirements of the [main README](../README.md#what-you-need) (Apple Silicon Mac, Command Line Tools,
  Homebrew packages) and your own copy of Spore with Galactic Adventures, GOG or Steam
  ([which copy](../README.md#which-copy-of-spore)).
- **Xcode** (not only the Command Line Tools) with the iOS platform installed: Xcode > Settings > Components.
- An **Apple ID signed in to Xcode** (Xcode > Settings > Accounts). A free personal team works; its apps expire
  after 7 days (build and install again to renew; your saves stay). Your team ID is shown there, or in
  `security find-identity -v -p codesigning` as the "(XXXXXXXXXX)" part of "Apple Development: ...".
- An iPhone or iPad on **iOS 17 or later**, landscape, with a Metal GPU (every iOS 17 device), connected by USB or
  on the same network, with **Developer Mode** on (Settings > Privacy & Security > Developer Mode; the setting
  appears after the device has been connected to Xcode once).

Tested with Xcode 27 on macOS 26, building for an iPhone 17 with a free personal team.

Steps, from the top folder of this repository (`git clone -b steam-2017 https://github.com/Anastasios084/spo-re_IOS.git`,
then `cd spo-re_IOS`):

1. Convert the game once on the Mac, as the [main README](../README.md#converting) says. This recompiles your
   `SporeApp.exe` into C; the iOS build reuses that output from the converter's work folder,
   `~/Library/Caches/com.spore-native.converter/<id>`, where `<id>` is the first 12 digits of your exe's SHA-256:
   `dc04aee5a3de` for GOG, `99e5de9e5891` for Steam. To list it:

   ```bash
   ls -d ~/Library/Caches/com.spore-native.converter/*/build/harness/src
   ```

2. Compile the game and the runtime for iOS (about 2 minutes the first time, incremental after that):

   ```bash
   W=~/Library/Caches/com.spore-native.converter/<id>
   SPORE_WORK_DIR=$W python3 -P ios/tools/build_ios.py --src $W/build/harness/src
   ```

   For example, for the Steam version: `W=~/Library/Caches/com.spore-native.converter/99e5de9e5891`. Run step 3 in
   the same terminal window, so `W` is still set.

3. Link, sign, install and start it. Pick your own bundle id prefix (any reverse-DNS name; it must not be taken by
   another team), and give `SPORE_EXE` so the app gets the game's icon:

   ```bash
   SPORE_WORK_DIR=$W SPORE_EXE="/path/to/Spore/SporebinEP1/SporeApp.exe" \
     python3 -P ios/tools/make_app.py --team <TEAMID> --bundle-id <your.prefix>.SporeNative --install --launch
   ```

   With more than one device connected, add `--device <id>` (`xcrun devicectl list devices`).

4. The first time, the device refuses to open an app from an untrusted developer: Settings > General > VPN & Device
   Management > your Apple ID > Trust. Then copy the game files (next section) and open Spore Native.

`build_ios.py` compiles the translated units and the runtime for `arm64-apple-ios17.0` (incremental) and writes a
linker file list; `make_app.py` generates `app/SporeNative.xcodeproj`, links and signs with xcodebuild, backs up the
saves already on the device (see Saves), and installs with `xcrun devicectl`. `SPORE_EXE` is only read for the app
icon (the game's own, re-encoded; it stays in `app/build`, which is ignored). Nothing from the game is committed:
the project, the build and the icon are generated into ignored folders.

## Game files

Copy the same Spore folder you converted (with `SporebinEP1`, `DataEP1`, `Data`; about 6 GB) into the app's
Documents, as a folder of its own (for example `Spore`). The app uses the first folder there that holds
`SporebinEP1/SporeApp.exe`, and checks the exe's SHA-256 as the Mac app does (GOG or Steam). Until the folder is
there, the app shows where to put it. Ways to copy it: Finder > the device > Files > Spore Native (drag the folder
onto it), the Files app (On My iPhone > Spore Native), or

```bash
xcrun devicectl device copy to --device <id> --domain-type appDataContainer \
  --domain-identifier <bundle id> --source <game folder> --destination Documents/Spore
```

Logs are written to `Documents/Logs`; `Documents/spore-env.txt` (`KEY=VALUE` lines) sets runtime options.
"My Spore Creations" is kept in Documents.

## Controls

| Input | Game |
|---|---|
| one finger | hover where it lands, then the left button: tap = click, drag = drag (the press starts after 8 pt or 0.3 s) |
| two fingers | pan = right-button drag (turns the camera, as a mouse's right drag does), pinch = wheel at the first finger (camera zoom; over an editor part, its size), tap = right click; a second finger up to 0.5 s after the first still counts |
| camera button (the side away from the island) | camera mode: one-finger drags hold the right button (turn the camera); taps still click |
| + / - buttons | one wheel notch per tap, repeating while held, at the cursor (where the last finger lifted): tap a spine vertebra, then + / - to make it fatter or thinner; over empty space they zoom |
| three-finger tap, Esc button | Esc |
| tap on a text field | the software keyboard opens (the game shows its I-beam cursor there); a tap elsewhere or Return closes it; the keyboard button toggles it by hand |
| hardware keyboard | all keys, auto-repeat |
| mouse or trackpad (iPad) | pointer, buttons, scroll |
| game controller | XInput, as on macOS |

Touch output keeps at least one presented frame between a hover and the press after it, and between a press and its
release: the game reads the cursor once a frame, so a press in the same frame as the move would act on what was
under the previous point (editor parts show their handles only under the cursor).

## Screen

- The game fills the safe area left and right (clear of the Dynamic Island and of the rounded corners), full height.
  Esc and the keyboard button sit in the island's strip, below the island; the camera and wheel buttons in the
  other strip.
- On first start (and whenever the screen size changes) the app sets the game's display options in
  `Preferences.prop` to fullscreen at the screen's own resolution and turns edge scrolling off (a finger leaves the
  cursor where it lifted). Later changes in the game's options are kept.
- The game runs at the panel's rate (`CADisableMinimumFrameDurationOnPhone`: up to 120 Hz on ProMotion), and the
  display mode reports it. Game Mode is declared (`GCSupportsGameMode`, games category).
- The translated code is compiled for the A12 and later (every device iOS 17 runs on), tuned for current cores: LSE
  atomics for the guest's locked operations.

## Interface size and sharpness

Spore draws its menus, text and buttons at a fixed pixel size, so their size on the screen follows the game's
resolution. The Settings app's page for the app (Settings > Apps > Spore Native; on iOS 17, Spore Native near the bottom of Settings) has two choices, read at start
(close the game from the app switcher and open it again after changing them):

- **Interface Size** sets the resolution the game starts at: Large (600 pixels tall, the smallest Spore takes:
  about 1.34x the interface of Small), Medium, Small (two pixels per point) or Native. Every one of these, and the
  standard sizes up to the screen, is also in the game's own options, where it can be changed at any time.
- **Sharpness** (default Auto) is the renderer's render scale (`SPORE_RENDER_SCALE`, docs/DEVIATIONS.md 3.48):
  every render target is drawn at a whole multiple of the game's resolution, so a large interface is still drawn at
  the screen's own pixel density. Auto picks the multiple nearest to the screen at each resolution change (2x at
  Large, 1x at Native); Off, 2x and 3x fix it.

## Options

In `Documents/spore-env.txt`, one `NAME=value` per line:

- `SPORE_IOS_SCALE` (default: the panel's native scale): guest pixels per point; the game lists every resolution up to the screen at this scale, plus the screen's aspect at each Interface Size (Settings app: the size the game starts at).
- `SPORE_IOS_SAFE_AREA`: 2 (default) the safe area on both sides, 1 the island's side only (the far corners cut
  into the game), 0 the whole screen.
- `SPORE_IOS_BUTTONS=0`: hide the on-screen buttons.
- `SPORE_IOS_AUTO_KEYBOARD=0`: the keyboard opens only from its button; `SPORE_IOS_KEYBOARD_TRACE=1` logs the cursor
  shapes and keyboard decisions.
- `SPORE_D3D9_FPS`: the frame floor (default: the panel's maximum rate).
- `SPORE_RENDER_SCALE`: `auto`, or 1-4 (default: the Settings app's Sharpness).
- The runtime's own `SPORE_*` options work as on macOS (`SPORE_INPUT_SCRIPT` included).

## Saves

The game's saves, editor saves and settings are in the app's `Library/Application Support/Spore Native`, the
creations in `Documents/My Spore Creations`. Installing a new build keeps them (same team and bundle id); deleting
the app deletes them. `make_app.py --install` first copies both to
`~/Library/Application Support/spore-native-ios-backups/<date>` on the Mac (the last 20 are kept).

## Limits

- A free team's profile expires after 7 days: rebuild with `make_app.py --install` to renew.
- Extended Virtual Addressing cannot be granted to a free team; the 4 GiB guest window is reserved without it
  (measured on an iPhone 17: about 6 GiB available with `increased-memory-limit`).
- No drag and drop of creation PNGs onto the game (Files is the way in).
