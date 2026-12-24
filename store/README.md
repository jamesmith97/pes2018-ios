# In-app store lists

The launcher reads these files from `main` each time a player opens a store
page (no new build needed). Editing them does not start an IPA build.

## updates.json
`latest_build` is the GitHub Actions run number of the newest IPA (the N in
`pes18-build-N`). Players on an older build see "มีอัพเดทใหม่" with `notes` and a
button that opens `url` (a link players can open, not the private release).

`ipa_url` (optional, https, build 146+) is a link straight to the IPA itself, not a
page. With it the player can also download inside the app and pass the file to any
signing app. `ipa_sha256` (optional) is its checksum; a file that differs is refused.

`stats_url` (optional) is the counter worker (tools/stats-worker) behind the
launcher's ❤️ button and player count.

`contact_url` (optional, https) is opened when players tap "by JPCPhone" or
"ติดต่อสอบถาม 👇" on the launcher. Without it the hint stays hidden.

```json
{ "latest_build": 30, "version": "1.0.1", "notes": "แก้ ...", "url": "https://..." }
```

## patches.json / saves.json
A list. Each entry has `id`, `name`, optional `desc`, and either one `url` or
`files` (each `name` + `url`; the file is saved under `name`). Links must be
https. A save file keeps its save name, e.g. `EDIT00000000`.

An entry with `files` may also have `mirror` (build 148+): a download page (gofile) the app
opens for phones that cannot reach GitHub. It holds either one .zip with the same files or
the files themselves; .rar and .7z are not unpacked.

```json
[
  { "id": "thai18", "name": "แพทช์ภาษาไทย", "desc": "เมนูภาษาไทย",
    "url": "https://github.com/jamesmith97/pes2018-ios/releases/download/patch-thai/patch.zip" },
  { "id": "option-2627", "name": "Option File 26/27",
    "files": [ { "name": "EDIT00000000", "url": "https://.../EDIT00000000" } ] }
]
```
