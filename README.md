> **Status: early port.** The PES 2018 executable is recompiled and the app builds; first device tests are under way. See [docs/PORT_2018.md](docs/PORT_2018.md).

# PES 2018 for iPhone

**iOS port by JPCPhone ([jamesmith97](https://github.com/jamesmith97)).** Official builds and patches come only
from this repository and its releases. If you share or fork this work, keep this credit and the LICENSE
notices (GPL-3.0 requires both) and publish your source.

**PES 2018 for Xbox 360, recompiled to run natively on iPhone.** It is built on the **PES 2017 Android recompilation**
([dzakyraf/pes2017-recomp](https://github.com/dzakyraf/pes2017-recomp)) converted to run on iPhone. All the
hard work — recompiling the Xbox 360 game to native code, the console runtime, the Vulkan renderer, audio,
saves and the installer — is that project's and its contributors'. This repository only adds what iOS
needs: an iOS app shell around their runtime, MoltenVK (Vulkan on Metal) support, the GitHub Actions build,
touch and controller input, a Settings page and a few quality-of-life extras. Please credit and support the
original project.

The source of this iOS conversion is public (the [`ios` branch](../../tree/ios)), so anyone can build it,
tweak it for their own iPhone, or finish the touch controls. Pull requests are welcome.

> **Disclaimer**
> - **No game files are provided.** You need your own copy of PES 2018 for Xbox 360. Nothing from
>   the disc (data archives, videos, the disc image) is in this repository or in the IPA.
> - **Only tested on an iPhone 14 Pro (A16, 6 GB, iOS 26).** Other iPhones and iPads may work, but
>   performance and stability on them are unknown.
> - This is a fan project, not affiliated with Konami. Use it with a copy you own.

**Status:** plays full matches at 60 fps on an iPhone 14 Pro, with sound, saves and a controller. Expect
rough edges.

## Features

- **Installs straight from the disc image.** Put your Xbox 360 `.iso` in the app's folder and open the app:
  on first launch it reads the ISO directly, checks it is the right version, and extracts the game files it
  needs automatically. No PC tools, no manual extraction, no copying thousands of files by hand.
- **60 fps** on an iPhone 14 Pro, **widescreen** to fill the whole screen, and a choice of Native or Sharp
  (FSR-upscaled) resolution with anti-aliasing and 16× texture filtering.
- **Compressed textures** cached on the phone: less memory, faster loading after the first session.
- **Bluetooth controllers** (Xbox, PlayStation, MFi), remappable through iOS's own Game Controller settings.
- **Touch controls** (experimental): a classic on-screen pad, plus FIFA Mobile-style gesture buttons with
  possession-aware labels, all movable, resizable and hideable.
- **A Settings page** in the iPhone Settings app for picture, frame rate, controls and saves.
- **Automatic save backups**, **pause when you leave the app**, an **fps counter**, and a **patches** inbox
  for option files and `.cpk` mods.
- **Optional community patches** (Xbox 360 versions, experimental) load if you add them yourself. None is
  included. See [community patches](#optional-community-patches).

---

## Contents

1. [What you need](#what-you-need)
2. [Install the app](#install-the-app)
3. [Add the game](#add-the-game)
4. [Playing](#playing)
5. [Settings](#settings)
6. [Files and folders](#files-and-folders)
7. [Patches, option files and mods](#patches-option-files-and-mods)
8. [Updating](#updating)
9. [What's new](#whats-new)
10. [Troubleshooting](#troubleshooting)
11. [Building it yourself](#building-it-yourself)
12. [Credits and licence](#credits-and-licence)

---

## What you need

| | |
|---|---|
| **iPhone** | arm64, iOS 16 or newer. Tested: iPhone 14 Pro. A 6 GB+ RAM model is recommended. |
| **Free storage** | about **7 GB** for the installed game, plus the disc image while you install from it (about 8.7 GB) |
| **The game** | *Pro Evolution Soccer 2018* for **Xbox 360**, as a disc image (`.iso`) or its extracted files: see [Which copy of the game](#which-copy-of-the-game) below |
| **A way to sideload** | AltStore Classic (2.2+), SideStore, Impactor or Xcode. See below. |
| **Optional** | a Bluetooth controller (Xbox, PlayStation or MFi) |

### Which copy of the game

The app is recompiled from **one exact game executable** and checks it before installing, so the copy must
match this:

| | Required |
|---|---|
| **Game** | *Pro Evolution Soccer 2018* |
| **Platform** | **Xbox 360** (not PS3, PS4, Xbox One or PC) |
| **Region** | a **Europe / PAL** or **North America** release (the executable allows both) |
| **Version** | the **disc release as shipped (no title update)**: title updates are not used |
| **Title ID** | `4A3007D3` |
| **Disc image** | a full Xbox 360 game-disc image (`.iso`, XGD3), about **8.7 GB** |
| **`default.xex`** | **31,674,368 bytes** (about 30 MB) |
| **`default.xex` SHA-256** | `57185a354d728081f88675ffeee081e1e982c6ef7cd6369db3fd9abaf6e7cc72` |
| **Other files needed** | every `.cpk` archive on the disc (`dt00_x36.cpk`, `dt10_x36.cpk`, the `dt20_*` language packs and the rest) and `nxeart` |

- **Rip your own disc.** No game files are provided here, and none are linked.
- To check an extracted `default.xex`: on Windows, `certutil -hashfile default.xex SHA256`; on a Mac or Linux,
  `shasum -a 256 default.xex`. The result must match the SHA-256 above.
- A `default.xex` of **16 KB** is the disc's DVD-video placeholder, not the game: use an *Xbox 360* ISO tool
  to extract (see [Add the game](#add-the-game)).
- A different region or version is refused at install with a "not the version this build was recompiled
  from" message. Supporting another version means rebuilding the IPA from that version's `default.xex`
  (see [Building it yourself](#building-it-yourself)).

## Install the app

1. Download the newest `PES2018v….ipa` (the number after `b` is the build) from the [Releases](../../releases) page.
2. Sign and install it with **AltStore Classic 2.2+**, **SideStore**, **Impactor** or **Xcode**.
   - The app asks for Apple's *increased memory limit* entitlement. Those tools keep it. **Sideloadly drops
     it**, and so do **eSign** and other on-device signers using shared or bought certificates (most of those
     certificates don't include it): the app still runs, but with about half the memory, which can mean
     crashes after a match, a white pitch or missing textures. Keep **Compressed textures** on if you use one.
3. Open the app once. It creates its folder, which you'll see in the **Files** app under
   **On My iPhone → PES 2018**.

## Add the game

Pick **one** of these.

### Option A: the disc image (easiest)

The app reads the `.iso` directly and extracts what the game needs by itself on first launch, so you don't
need to extract anything on a PC first.

1. Copy your PES 2018 Xbox 360 `.iso` into **Files → On My iPhone → PES 2018** (anywhere in that folder).
   - From a PC: **Apple Devices** (or iTunes) → your iPhone → **Files** → **PES 2018**, drag the ISO in.
   - Or download it on the phone and move it there in Files.
2. Open the app. It finds the ISO, checks it is the right version and installs the game (about 6.5 GB) into
   `game/`. A progress message shows on screen; this takes a few minutes.
3. When installation finishes, the Launcher shows **Game ready**. Tap **เริ่มเกม / PLAY GAME** to start.
4. Once it works, you can **delete the `.iso`** in Files to get the space back. The app keeps the ISO
   otherwise, so a reinstall can use it again.

### Option B: the extracted files

1. Extract the disc with an **Xbox 360** ISO tool (for example `extract-xiso` or `xdvdfs`).
   > 7-Zip and Windows Explorer only see the disc's DVD-video part: the `default.xex` they show is a 16 KB
   > placeholder, not the game.
2. Copy these into **Files → On My iPhone → PES 2018 → game** (create `game` if it isn't there):
   - `default.xex` (about 32 MB)
   - every `.cpk` file (`dt00_x36.cpk`, `dt10_x36.cpk`, the `dt20_*` language packs and the rest)
   - `nxeart`
3. Open the app. The game starts as soon as `game/default.xex` is there.

## Playing

### With a controller (recommended)

Connect an Xbox, PlayStation or MFi controller in iOS Bluetooth settings. The on-screen controls hide
themselves while a controller is connected. The controller works exactly like a pad on an Xbox 360.

To remap the controller's buttons, use iOS itself: **Settings → General → Game Controller →
Customizations**, where you can add PES 2018 for per-app mappings.

### Touch controls (experimental)

> **Work in progress.** The touch controls are usable but half-finished and experimental. A controller is
> the best way to play.

Two layouts, switched with the **PAD / GEST** button at the top:

- **Classic pad:** an on-screen Xbox controller (sticks, A/B/X/Y, shoulders, triggers, d-pad). Use it for
  menus, or if you prefer a regular pad.
- **Gesture controls**, laid out like FIFA Mobile's, for two thumbs:
  - **Left half:** a floating stick. Push past its edge to sprint.
  - **PASS, THROUGH, SHOOT:** hold for power. A quick swipe up, down, left or right as your thumb lands picks
    a different action. The options show around the button, and the chosen one turns red. With the ball, the
    labels show attacking actions; without it, the defending ones (in blue).

    | Button | Tap / hold | Swipe ↑ | Swipe ↓ | Swipe ← | Swipe → |
    |---|---|---|---|---|---|
    | PASS | Pass · *Press* | Lofted pass / cross · *Slide* | One-two | Ground cross | Low cross |
    | THROUGH | Through ball · *Keeper out* | Lofted through ball | – | – | – |
    | SHOOT | Shot · *Team press* | Chip | Placed shot | Fake shot | Low shot |

    While a button is held, a small ring of four segments shows what each swipe does; the chosen one lights up, with a firm vibration. Every swipe can be changed in Settings.
  - **Skill area (upper right, dashed):** swipe for skill moves. Double-tap, then swipe, for a teammate's run.
  - **Small buttons:** SWITCH (change player), CANCEL, TACTICS (shows the d-pad), BACK, START, PAD, EDIT.
  - **Set pieces (experimental):** tap **SET** at a dead ball. With your ball the big buttons work as
    normal (the game kicks with pass, lofted, through and shoot), and the extras its control box names appear
    top right: **TAKER, GUIDE** (help guides), **FIX** (fix trajectory), **MOD** (short corner / position
    shift; hold it and tap ▲▼ to change a free kick's setup) and **CAM**, plus the d-pad (◀ then a direction
    picks a corner strategy). With theirs, the big buttons become **STAY DOWN, NEAR POST** and **JUMP**, with
    **CHARGE** and the marking (**MIXED, MAN, ZONAL**). The side follows possession; tap **ATTACK / DEFEND** to
    turn it over. The skill area becomes the off-the-ball controls. After the kick the normal controls come
    back by themselves (or tap **PLAY**).
  - **EDIT:** drag any button to move it. To resize, tap it, then use **SIZE −** / **SIZE +** (or keep holding
    it and pinch with a second finger). The **STICK** circle is the joystick: move and resize it the same way
    (with **Fixed joystick** on, that's where it stays). The **SKILLS** handle in the middle of the skill swipe
    area moves and resizes that area. Double-tap to hide or show a button (or the skill area). **RESET**
    restores the default layout, and **DONE** saves.

> **Important:** the gesture buttons press whatever the game's **Button Configuration** says. If you change
> it in the game (Type 1, Type 2 or a custom layout), set **Settings → PES 2018 → Button type** to match.

## Settings

**Display, graphics and performance** can be changed directly from **Launcher → Settings** before you start a match. The choices are saved and applied to the game Runtime before its first frame. This includes resolution (Performance / Native 720p / Sharp with FSR), widescreen, anti-aliasing, dynamic resolution, crowd, texture filtering, FSR sharpness, colour, brightness, ball size, compressed textures, and FPS limit.

For phones that struggle to keep a steady frame rate, choose **Settings → Performance → Graphics quality preset**:
- **Low:** 960×540 performance resolution, anti-aliasing off, dynamic resolution on, crowd off, 4× texture filtering and 30 FPS.
- **Medium:** native 720p, anti-aliasing off, dynamic resolution on, crowd on, 8× texture filtering and 30 FPS.
- **High:** 720p with FSR, 2× anti-aliasing, dynamic resolution off, crowd on, 16× texture filtering and 60 FPS.

Choosing any individual graphics/performance option changes the preset to **Custom**. Compressed textures remain enabled in all three presets to reduce memory use. These are launch-time profiles; they are not a guarantee of a particular FPS on every iPhone.

The more detailed **touch-control** options (button mapping, swipe actions, gesture timing, joystick and button layout) remain in the iPhone's **Settings app → PES 2018**. Changes made there are read when the app starts, so close the app fully (swipe it away) and reopen it after changing those options.

### Picture

| Setting | What it does | Default |
|---|---|---|
| **Resolution** | *Performance* 960×540 · *Native* 1280×720, the console's resolution · *Sharp* 720p with AMD FSR upscaling to the screen | Native |
| **Sharpness** | How strongly *Sharp* sharpens: Soft, Medium, Sharp, Maximum | Sharp |
| **Anti-aliasing** | Edge smoothing (MSAA): **Off**, **On** (2x, as on the console) or **4x** (smoothest, costs the most GPU). | On |
| **Dynamic resolution** | Drops the resolution for a moment when the phone runs hot or a frame takes too long, to hold the frame rate (never below half of 720p). | Off |
| **Crowd** | Off draws empty stands: a little more performance and battery. | On |
| **Texture filtering** | 4×, 8× or 16×: keeps the far side of the pitch crisp | 16× |
| **Colour** | Natural, Vivid, Extra vivid: more contrast and colour than the 2016 look | Natural |
| **Brightness** | Darker, Normal, Brighter | Normal |
| **Ball size** | Normal, Large, Larger, Huge: easier to follow on a phone screen | Normal |
| **Widescreen** | Fills the whole iPhone screen instead of 16:9 | On |
| **Compressed textures** | Converts textures to a format the iPhone's GPU reads natively and keeps them (up to 512 MB) for faster loading and less memory. Turn off if a texture ever looks wrong. | On |
| **Frame rate** | 60 fps · 30 fps (least heat and battery) · 30 fps + frame generation (shows 60 while the phone does about half the work: cooler, better battery, slightly softer motion) | 60 |
| **Show frame rate** | An fps counter in the top-left corner | Off |

### Touch controls

| Setting | What it does | Default |
|---|---|---|
| **Button type** | Must match the game's Button Configuration: *Type 1* (PES default), *Type 2* (FIFA style), or *Custom* | Type 1 |
| **Custom buttons** | For *Custom*: which pad button is pass, shoot, lofted, through, sprint, special controls, modifier and manual | – |
| **What each swipe does** | The full list of gestures | – |
| **Swipe actions** | Change what each of the 12 swipes does (taps stay fixed) | as the table above |
| **Swipe distance** | How far your thumb must move to count as a swipe: Short (about 2 mm), Medium (about 3 mm), Long (about 4 mm) | Medium |
| **Gesture window** | How long a button waits for a swipe before a still press counts as a tap: 200 to 800 ms. Lower it if plain presses feel late; raise it if a swipe after a pause comes out as a plain press. | 500 ms |
| **Always show swipe rings** | Shows each button's ring of swipe options faintly all the time, not only while held | On |
| **Fixed joystick** | The stick stays at one spot (drawn all the time) instead of appearing under your thumb. Move and resize it in EDIT (the STICK circle). | Off |
| **Button opacity** | 40%, 60%, 80% or 100% | 80% |
| **Automatic labels** | Labels switch between attacking and defending names with possession | On |
| **My team** | Home or Away: the side you play, for Automatic labels. If labels are the wrong way round, switch it. | Home |
| **Set piece button** | Shows the SET button | On |
| **Manual passing** | Adds the manual-control button to every pass and shot (no aim assist) | Off |
| **Full pad** | Start with the classic pad instead of the gestures | Off |
| **Haptics** | A firm tap when a swipe registers, a light one for a plain press | On |

### Behaviour and saves

| Setting | What it does | Default |
|---|---|---|
| **Pause when leaving** | Presses START when a notification, Control Centre or the app switcher takes over, so you come back to the pause menu | On |
| **Backups kept** | Each launch copies your saves to `backups/` (only when they changed); how many to keep: Off, 3, 5 or 10 | 5 |

## Files and folders

What you see in **Files → On My iPhone → PES 2018**:

| Folder / file | What it is |
|---|---|
| `game/` | The installed game (`default.xex`, the `.cpk` archives, `nxeart`). About 6.5 GB. |
| `game/mods/` | Replacement files read instead of the game's own (see below) |
| `saves/` | Your saves (Master League, Become a Legend, edit data, system data), one folder per save |
| `backups/` | Dated copies of `saves/` |
| `patches/` | Drop-box for option files and mods (see below) |
| `Logs/pes18.log` | The log of the last session: useful for bug reports |
| `env_override` | Optional: advanced `PES17_*` switches, one `NAME=value` per line, for testing |
| `*.iso` | Your disc image, if you installed from one: safe to delete once the game works |

## Patches, option files and mods

No rebuild is needed for any of this.

1. Put the file in **`patches/`**.
2. Close the app fully and reopen it. What was done is listed in `patches/imported.txt`.

- **Option files / edit data** (an Xbox 360 save package: CON, LIVE or PIRS) are unpacked into
  `saves/<file name>/`. Keep the package's original file name. A save already there is kept as `.bak`.
- **Any other file** (usually a `.cpk`) goes to `game/mods/`, and **folders** are merged into it. A file in
  `game/mods/` is used instead of the game's file with the same path. Delete it to undo.

Patches must be made for the **Xbox 360** version. PC and PS4 option files and `.cpk` files are a different
format and won't load.

### Optional: community patches

**No patch is included with this app, and none is needed to play.** If you want updated teams, kits and
badges, you can download a community patch yourself and add it the same way:

1. Download the patch and unzip it on your phone. Keep the files' original names.
2. Copy the parts you want into **`patches/`**: the patch's archives, its `DpFileList.bin` and, if it has
   one, its option file (`EDIT00000000`).
3. Close the app fully and reopen it. The archives and `DpFileList.bin` go to `game/mods/`, and the option
   file goes to `saves/` (your old edit data is kept as `.bak`).

You can **leave parts out**, for example faces or stadiums to save space. You don't need to edit
`DpFileList.bin`: anything it lists that isn't installed is skipped, and the log shows which.

To remove a patch, delete `game/mods/DpFileList.bin` (and the archives next to it). The game then loads
as it came. If the game ever stays on a black loading screen after adding a patch, do this first.

#### Patches

No PES 2018 patch has been tested with this port yet.


#### Other patches

Other **Xbox 360** PES 2018 patches should work the same way (archives listed in a `DpFileList.bin`,
option files, or replacement files), but only the patch above has been tested. A patch, or part of one, that
needs the game's **title update** may not load or may stall, as this port runs the original v1.00
(official data packs, `dt80_*.cpk`, are the usual case). If one doesn't work, open an
issue with the patch's name and your `Logs/pes18.log`: the log shows which files the game asked for and didn't
find.

## Updating

Install a new IPA **over** the existing app. **Don't delete the app first**: deleting it also deletes its
folder, including the installed game and your saves. Updating keeps them.

## What's new

**v1.0.0** (first PES 2018 build)
- PES 2018's Xbox 360 executable recompiled for iPhone, on the PES 2017 port's runtime.
- New launcher: night-pitch design, a game-status card and an install page (choose the ISO in Files, an
  ISO cut into numbered pieces, or a download from your own link).
- PLAY needs a launcher key (`JPCPhone.key` or a `PES18-` code) from the developer.

## Troubleshooting

| Problem | Try |
|---|---|
| "Not enough disk space" on first launch | Free up space: the install needs about 7 GB on top of the ISO. |
| "Wrong disc" / "not the version" / it won't install | It must be the **Xbox 360** disc release: compare your `default.xex` with the size and SHA-256 in [Which copy of the game](#which-copy-of-the-game). |
| Crashes, missing textures | Check your sideloading tool kept the memory entitlement (not Sideloadly, and not inside LiveContainer: `Logs/pes18.log` warns when the app gets under 3.5 GB). Try Compressed textures on, Anti-aliasing off. |
| The game closes when you leave the app | Fixed in v1.1: update. |
| Older or 4 GB iPhones (iPhone 11 and similar) | Resolution → Performance, Anti-aliasing off, Compressed textures on. Untested: share your log either way. |
| Low frame rate or heat | Frame rate → 30 + frame generation, Anti-aliasing off, Resolution → Native. Low Power Mode slows the game. |
| Touch buttons do the wrong thing | Set **Button type** to match the game's Button Configuration. |
| Defending/attacking labels are swapped | Switch **My team** (Home/Away). |
| Black loading screen after adding a patch | Delete `game/mods/DpFileList.bin` to boot without it, then check the patch is the Xbox 360 version. |
| Anything else | Open an issue and attach `Logs/pes18.log` from Files → PES 2018. |

## Building it yourself

The IPA is built on GitHub Actions (macOS runner) by `.github/workflows/ios.yml`. In a fork:

1. Add a repository secret **`GAME_URL`**: a direct or Google Drive link to the Xbox 360 release's
   `default.xex` (about 32 MB). Only that file is used by the build. Keep the link private.
2. For a public fork, also add **`RELEASE_TOKEN`** (a fine-grained token with *Contents: read and write* on a
   private repository) and **`RELEASE_REPO`** (that repository, `owner/name`). The IPA and the compiled game
   code go there, never to the public repository.
3. Push to the `ios` branch or run **iOS build** from the Actions tab. The first build takes about two hours;
   later ones reuse the compiled game code and take about ten minutes.

More detail: [docs/ios.md](docs/ios.md) and [runtime/ios/README.md](runtime/ios/README.md). The Android
project's own README is [README-Android.md](README-Android.md).

## Credits and licence

- **The PES 2017 Android recompilation** ([dzakyraf/pes2017-recomp](https://github.com/dzakyraf/pes2017-recomp))
  and everyone credited in [LICENSE](LICENSE). This iOS version is their project converted to iPhone:
  the recompilation, runtime, renderer, audio and installer are theirs.
- [XenonRecomp](https://github.com/hedge-dev/XenonRecomp), [MoltenVK](https://github.com/KhronosGroup/MoltenVK),
  AMD FidelityFX Super Resolution (FSR 1), and the Xenia project's research into the Xbox 360.
- The iOS conversion (app shell, MoltenVK support, touch controls, settings) was made with the help of
  Claude (Anthropic).

Licensed under **GPL-3.0-only**, like the project it is based on (see [LICENSE](LICENSE)); the source of
every release is in this repository. *Pro Evolution Soccer* and *PES* are trademarks of Konami Digital
Entertainment. This project is not affiliated with or endorsed by Konami.
