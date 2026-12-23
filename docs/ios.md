# PES 2017 on iOS

The iOS build is the Android port's runtime with an iOS shell around it
(`runtime/ios/README.md` has how). It is built on a GitHub macOS runner by
`.github/workflows/ios.yml` and comes out as an unsigned `PES2017.ipa`.

Status: plays full matches at 60 fps on an iPhone 14 Pro (iOS 26). The user-facing
guide is the top-level [README.md](../README.md); this file is the detail.

## Building

1. Add a repository secret `GAME_URL`: a direct or Google Drive link to the
   Europe Xbox 360 release's `default.xex` (about 32 MB), or to a `.zip` of it.
   Only that file is downloaded into the build.
2. In a public repository, add `RELEASE_TOKEN` and `RELEASE_REPO` (a private
   repository): the IPA, `default.xex` and the compiled game code are kept
   there as releases, and nothing derived from the game stays in the public
   repository (no caches, no artifacts).
3. Run **iOS build** from the Actions tab (or push to the `ios` branch). The
   first run takes about two hours; later runs reuse the compiled game code
   (the private `build-cache` release) and take about ten minutes.

## Installing

- Install new builds **over** the old app (don't delete it first): iOS keeps the
  app's folder -- the installed game, saves and mods -- across updates.
- Sign and install the IPA with **AltStore Classic 2.2+, Impactor or Xcode**.
  They keep the increased-memory-limit entitlement the app asks for; Sideloadly
  drops it, and the app then has about half the memory.
- Open the app once, then give it the game in one of two ways (Files app, or
  Apple Devices on a PC → your iPhone → Files → PES 2017):
  - **the disc image** (`.iso`), anywhere in the app's folder: the app installs
    from it (the port's own installer, which checks `default.xex` against the
    build) and keeps it, so a fresh install can use it again; delete it in Files
    when you no longer need it. The installed game needs about 6.5 GB on top.
  - **the extracted files** in `game/`: `default.xex`, every `.cpk` file and
    `nxeart` (about 6.5 GB). Extract with an *Xbox 360* ISO tool: 7-Zip and
    Windows only see the disc's DVD-video layer, whose `default.xex` is a 16 KB
    placeholder.
  The game starts by itself once `game/default.xex` is there.

## Playing

- On-screen controls (runtime/ios/touch.mm has the full table, and Settings →
  PES 2017 → What each swipe does lists it), laid out like FIFA Mobile's, for
  two thumbs:
  - **Left half:** a floating stick; push past its rim to sprint.
  - **PASS, THROUGH and SHOOT:** radial buttons. Hold for power; a swipe up,
    down, left or right as the thumb lands picks the option (no diagonals). The
    options open as pills on those sides, with the chosen one in red; each shows
    its attacking action in white and its defending action in blue.
    - PASS: tap for a pass, up for a lofted pass or cross, right for a low
      cross, left for a ground cross, down for a one-two.
    - THROUGH: tap for a through ball, up for a lofted one.
    - SHOOT: tap for a shot, down for a placed shot, up for a chip, left for a
      fake shot, right for a low shot.
  - **Skill area:** a dashed swipe area in the upper right (not a stick). Double
    tap and swipe for a teammate's run.
  - **Small buttons:** SWITCH (LB), CANCEL (RB+RT), TACTICS (the d-pad), BACK,
    START, PAD (the classic Xbox layout, for menus) and EDIT.
  - **SET:** the set-piece layout (shoulders and d-pad shown, SHOOT's down
    swipe becomes a knuckle or dipping shot); PLAY goes back.
  - **EDIT:** drag any button to move it, pinch with a second finger to resize
    the one being held, and double tap to hide or show it. RESET puts them all
    back, and DONE saves.
- A Bluetooth controller (Xbox, PlayStation, MFi) hides the on-screen controls
  while it is connected.

## Settings

The iPhone's Settings app has a page for the game (Settings → PES 2017). It is
read when the game starts, so close the app fully after changing it.

| setting | what it does |
|---|---|
| Resolution | Performance: 960x540. Native: 1280x720 (the default). Sharp: 720p with the FSR upscaler. (HD, 2560x1440, was taken out: about 45 fps and black players on the A16; a phone set to it gets Sharp.) |
| Sharpness | FSR's strength in Sharp: soft, medium, sharp (default), maximum (`PES17_FSR_SHARPNESS`) |
| Anti-aliasing | the game's own MSAA, on by default (`PES17_NO_MSAA`) |
| Texture filtering | 4x, 8x or 16x anisotropic (default; `PES17_MAX_ANISO`) |
| Colour | natural, vivid or extra vivid: an S-curve over the game's colour table (`PES17_VIVID`) |
| Brightness | darker, normal or brighter (`PES17_GAMMA`) |
| Ball size | normal, large, larger, huge (`PES17_BALL_SCALE`) |
| Widescreen | widens the cameras to fill the phone's screen (on by default) |
| Compressed textures | the disc's BC textures converted to ASTC (which the A16 samples) instead of RGBA8, a quarter of the memory, and kept in a 512 MB store for the next session (on by default) |
| Frame rate | 60, 30, or 30 with frame generation (shows 60). A saved 45 is moved to 30. |
| Show frame rate | an fps counter in the top left |
| Button type | Type 1 (PES default), Type 2 (FIFA style: A pass, B shoot, X lofted, Y through, RT dash, RB special, LB modifier, LT manual; from guides) or Custom (each action's pad button): must match the game's own Button Configuration; the swipes stay put and press whatever it says |
| What each swipe does | the controls, as a list |
| Swipe actions | what each of the twelve swipes does (taps stay fixed) |
| Swipe distance | how far a thumb moves to pick a swipe option: short, medium (default) or long, about 2, 3 or 4 mm on SHOOT |
| Gesture window | how long the radial buttons wait for a swipe: 30, 50 (default), 80 or 110 ms |
| Button opacity | 40, 60, 80 (default) or 100% |
| Automatic labels | attacking names while your team has the ball, defending ones (blue) while the other team has it (runtime/ios/finder.h, ios::possession) |
| My team | home (default) or away: which side's possession is yours |
| Set piece button | shows SET, which swaps in the set-piece layout |
| Manual passing | touch passes and shots hold LT (no aim assist) |
| Full pad | start with the classic layout instead of the gestures |
| Pause when leaving | START is pressed when a notification, Control Centre or the app switcher takes over (on by default) |
| Backups kept | how many copies of `saves/` are kept in `backups/` |

`Documents/env_override` still overrides any of these for testing.

The display runs at 60 Hz, the console's pacing, and the swapchain has three
images.

## Save backups

Each time the app starts with saves that changed since the last copy,
`saves/` is copied to `backups/<date time>/saves`, and the newest five are kept
(Settings → Backups kept). To restore one, close the game and copy the backup's
folders back into `saves/` with the Files app.

## Patches (after the IPA is built)

The Files app shows the app's Documents folder; nothing here needs a rebuild.

- **`patches/`** is an inbox. Drop files in, then close the game fully and open
  it again. What was done is listed in `patches/imported.txt`.
  - An Xbox 360 **save package** (a CON, LIVE or PIRS file — an edit / option
    file with player names, teams and kits) is unpacked into
    `saves/<its file name>/`. Keep the package's original file name: the game
    finds a save by it. A save already there is kept as `<name>.bak`.
  - A **package of archives** (a CON/LIVE/PIRS whose files are all `.cpk`, or
    a `DpFileList.bin`: how Xbox 360 patches ship kits, stadiums and data
    packs) is unpacked into `game/mods/` instead, and the package is deleted.
  - **Any other file** (a `.cpk`, mostly) is moved to `game/mods/`. A CPK
    archive without its extension gets `.cpk` back; one named `DLC 1.0` ..
    `DLC 9.0` (Konami's data packs, as patches name them) becomes
    `dt80_100U_x36.cpk` .. `dt80_900U_x36.cpk`.
  - The game reads its list of extra archives from `GAME:\DpFileList.bin`, so a
    `DpFileList.bin` in `game/mods/` decides which of them it loads.
  - A **folder** is merged into `game/mods/`, keeping its paths.
- **`game/mods/`** holds files read *instead of* the disc's file with the same
  path (the match ignores case). To undo a mod, delete it from there.
- **`saves/`** holds the saves, one folder per save, as the game wrote them.

Patches must be made for the **Xbox 360** version (or PS3, if converted): a PC
or PS4 option file or `.cpk` is a different format and will not load.

## When something goes wrong

- `pes17.log` in the app's Documents folder (visible in Files) has the run's log;
  a crash writes its backtrace there too.
- `env_override` in the same folder takes `PES17_*` switches, one `NAME=value`
  per line (`docs/switches.md`), read at start.

## Thai (ภาษาไทย)

When the phone's first language is Thai, the app shows Thai in three places. Nothing
changes for any other language, and a line with no Thai entry stays English.

- **Settings → PES 2017:** `cmake/ios/Settings.bundle/th.lproj/*.strings`, one file per
  plist, keyed by the English text in the plist. `Controls.plist`'s read-only rows carry
  `Values`/`Titles` so the Settings app looks their text up in the strings file. The
  workflow copies the whole bundle, so a new language is a new `xx.lproj` folder there.
- **On-screen controls and first-run messages:** `runtime/ios/l10n.h` holds the Thai table
  (`ios::l10n::Tr` / `T`). `touch.mm` and `app.mm` pass what they draw through it; the
  control names used as ids (SWITCH, EDIT, ...) stay English in the code. Thai is drawn in
  Thonburi (`Put()` in `touch.mm`), because a `CATextLayer` does not fall back to another
  font for letters its font lacks.
- **`CFBundleLocalizations`** in `Info.plist.in` lists `en` and `th`.

To add a line: put the English text and its Thai in the table in `l10n.h` (keep the same
`%` specifiers in a format string). The text shown by the game itself (its menus,
commentary) comes from the disc's files, not from this app.
