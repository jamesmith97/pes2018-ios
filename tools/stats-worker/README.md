# Stats worker (❤️ and player count)

A Cloudflare Worker with a D1 database. The launcher reads its address from
`store/updates.json` (`"stats_url"`), sends `POST /open` once per launch and
`POST /heart` when the player taps ❤️. Only a random id made by the app is
sent; the database keeps that id, a day and a time, nothing else.

Setup (Cloudflare dashboard, free plan):
1. Storage & Databases > D1 > Create database, name `pes18-stats`.
2. Open it > Console, paste `schema.sql`, Execute.
3. Workers & Pages > Create > Worker, name `pes18-stats`, Deploy.
4. Edit code: replace everything with `worker.js`, Deploy.
5. Worker > Settings > Bindings > Add > D1 database: variable `DB`,
   database `pes18-stats`. Save (it redeploys).
6. Check `https://pes18-stats.<subdomain>.workers.dev/stats` shows
   `{"hearts":0,"players":0,"today":0}`.
7. Put that address (without `/stats`) in `store/updates.json` as `stats_url`.

## Launcher keys (POST /key)

PLAY asks `POST /key` whether the key may play on this device. Each key gets a
row in `keys` the first time it is used (named after the key's holder) and may
play on any number of devices (2 until 2026-12-24; in the owner's database the
trigger `keys_any_device` lifts the older worker's 2 on each new key). Until the worker has this route, the app lets every key play.

Add it to a worker set up before: run the two `keys` / `key_devices` lines of
`schema.sql` in the D1 Console, then replace the worker's code with `worker.js`
and Deploy.

In the D1 Console:
- Who uses which key: `SELECT k.name, k.revoked, k.max_devices, COUNT(d.device) AS devices FROM keys k LEFT JOIN key_devices d ON d.key = k.id GROUP BY k.id;`
- Revoke a key: `UPDATE keys SET revoked = 1 WHERE name = 'holder name';`
- Limit one key's devices: `UPDATE keys SET max_devices = 3 WHERE name = 'holder name';`
- Free a key's devices (the holder changed phones): `DELETE FROM key_devices WHERE key = (SELECT id FROM keys WHERE name = 'holder name');`

Offline, a key that passed the check in the last 7 days still plays.

## Players' chat (GET/POST /chat)

The launcher's floating 💬 opens a chat room that polls `GET /chat` every 4 s.
Run the `chat` / `chat_bans` lines of `schema.sql` in the D1 Console and deploy
`worker.js`. Moderation in the D1 Console:
- Recent messages: `SELECT id, name, text, device, datetime(at/1000, 'unixepoch', '+7 hours') FROM chat ORDER BY id DESC LIMIT 50;`
- Hide one: `UPDATE chat SET hidden = 1 WHERE id = 123;`
- Block a device (and hide all it wrote): `INSERT OR IGNORE INTO chat_bans VALUES ('<device>'); UPDATE chat SET hidden = 1 WHERE device = '<device>';`
- Photos: players can send one JPEG (resized to 800 px, at most ~250 KB) every 30 s. Hiding a message also stops its photo being served. To add photos to a database made before them, run once: `ALTER TABLE chat ADD COLUMN image INTEGER; CREATE TABLE IF NOT EXISTS chat_images (id INTEGER PRIMARY KEY AUTOINCREMENT, data BLOB, at INTEGER);`
- Reactions and files (build 90): a long press on a message gives Facebook-style reactions 👍❤️😂😮😢😡 (one per phone per message) and "copy"; 📎 sends one file of at most 1 MB a minute (game files, archives and IPAs are refused). To add them to an existing database, run once in the D1 Console, then redeploy `worker.js`:
  ```sql
  ALTER TABLE chat ADD COLUMN file INTEGER;
  CREATE TABLE IF NOT EXISTS chat_reactions (message INTEGER, device TEXT, emoji TEXT, at INTEGER, PRIMARY KEY (message, device));
  CREATE TABLE IF NOT EXISTS chat_files (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, size INTEGER, data BLOB, at INTEGER);
  ```
  To remove a file: `DELETE FROM chat_files WHERE id = N;`. Free-tier D1 holds 5 GB, so files are cheap but do clear old ones now and then: `DELETE FROM chat_files WHERE at < (strftime('%s','now') - 30*86400) * 1000;`
- Dev mode (build 93): set a Worker secret named `ADMIN_KEY` (Workers > your worker > Settings > Variables and Secrets > Add, type Secret, at least 8 characters; never put it in git). In the app, long-press the chat title and type it. That phone's messages then show a red name with a DEV tag, nobody else can post under that name, and the long-press menu can delete a message, ban its sender (also deletes all their messages) or clear the whole chat. Run once on an existing database: `ALTER TABLE chat ADD COLUMN dev INTEGER DEFAULT 0;`
- Replies (build 94): long-press > ตอบกลับ. Run once: `ALTER TABLE chat ADD COLUMN reply_to INTEGER;` The worker reads this column, so run it before deploying the new worker.js.
- Online count: the app posts `/ping` every minute while open; the chat title shows how many installs pinged in the last 2 minutes. Needs `CREATE TABLE IF NOT EXISTS presence (id TEXT PRIMARY KEY, at INTEGER);`
- Delete the photos of hidden messages (frees space): `DELETE FROM chat_images WHERE id IN (SELECT image FROM chat WHERE hidden = 1 AND image IS NOT NULL);`


## Crash and log reports (POST /crash, build 97)
After a game dies in front of the player (crash, kill, or a force-quit after a hang), the next launch asks to send the log; the 🐞 button opens a form (a message and up to 3 pictures) that sends the log too. Each report keeps the last 400 KB of the log.
- Run once in the D1 Console: `CREATE TABLE IF NOT EXISTS crash_reports (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER, device TEXT, build TEXT, model TEXT, ios TEXT, kind TEXT, note TEXT, log TEXT);` and `CREATE INDEX IF NOT EXISTS crash_device ON crash_reports (device, at);`
- Pictures (build 150), before deploying the worker that keeps them: `CREATE TABLE IF NOT EXISTS crash_images (report INTEGER, n INTEGER, data BLOB, PRIMARY KEY (report, n));` See one: `https://<worker>/crash/img?id=<n>&n=<0..2>&admin=<ADMIN_KEY>`.
- List reports in a browser: `https://<worker>/crash?admin=<ADMIN_KEY>`; download one: `https://<worker>/crash/log?id=<n>&admin=<ADMIN_KEY>`.
- Clean up old ones: `DELETE FROM crash_reports WHERE at < (strftime('%s','now') - 30*86400) * 1000;`

## Cloud saves (POST /save/part, /save/done; GET /save/info, /save/part; build 98)
Saves > ☁️ backs up Documents/saves (no .bak copies) under a 12-character save code kept on the phone; typing the code on another phone restores it there (the old saves are kept as saves-before-cloud-<time>). Up to 20 parts of 1.5 MB in D1.
- Run once: `CREATE TABLE IF NOT EXISTS cloud_saves (code TEXT, upload INTEGER, part INTEGER, data BLOB, PRIMARY KEY (code, upload, part));` and `CREATE TABLE IF NOT EXISTS cloud_save_meta (code TEXT PRIMARY KEY, upload INTEGER, parts INTEGER, size INTEGER, at INTEGER, device TEXT);`
- Space used: `SELECT COUNT(*), SUM(size) FROM cloud_save_meta;`
