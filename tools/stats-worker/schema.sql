CREATE TABLE IF NOT EXISTS devices (id TEXT PRIMARY KEY, first INTEGER);
CREATE TABLE IF NOT EXISTS opens (id TEXT, day TEXT, PRIMARY KEY (id, day));
CREATE TABLE IF NOT EXISTS hearts (id TEXT PRIMARY KEY, at INTEGER);
-- Launcher keys (POST /key): one row per key, and the devices each key has played on.
CREATE TABLE IF NOT EXISTS keys (id TEXT PRIMARY KEY, name TEXT, revoked INTEGER DEFAULT 0, max_devices INTEGER DEFAULT 1000000, first INTEGER);
CREATE TABLE IF NOT EXISTS key_devices (key TEXT, device TEXT, first INTEGER, last INTEGER, PRIMARY KEY (key, device));
-- Players' chat (GET/POST /chat). chat.hidden = 1 hides a message; chat_bans blocks a device.
CREATE TABLE IF NOT EXISTS chat (id INTEGER PRIMARY KEY AUTOINCREMENT, device TEXT, name TEXT, text TEXT, at INTEGER, hidden INTEGER DEFAULT 0, image INTEGER, file INTEGER, dev INTEGER DEFAULT 0, reply_to INTEGER);
CREATE INDEX IF NOT EXISTS chat_device ON chat (device, at);
CREATE TABLE IF NOT EXISTS chat_bans (device TEXT PRIMARY KEY);
-- dev = 1 marks the owner's messages (POST /chat with the ADMIN_KEY secret). Older databases:
-- ALTER TABLE chat ADD COLUMN dev INTEGER DEFAULT 0;
-- reply_to = the message this one answers. Older databases: ALTER TABLE chat ADD COLUMN reply_to INTEGER;
-- Chat photos (POST /chat "image", GET /chat/img?id=). chat.image points here.
-- A database made before photos existed also needs: ALTER TABLE chat ADD COLUMN image INTEGER;
CREATE TABLE IF NOT EXISTS chat_images (id INTEGER PRIMARY KEY AUTOINCREMENT, data BLOB, at INTEGER);
-- Who is online (POST /ping): one row per app install, refreshed every minute.
CREATE TABLE IF NOT EXISTS presence (id TEXT PRIMARY KEY, at INTEGER);
-- Chat reactions (POST /chat/react): one emoji per device and message.
CREATE TABLE IF NOT EXISTS chat_reactions (message INTEGER, device TEXT, emoji TEXT, at INTEGER, PRIMARY KEY (message, device));
-- Chat files (POST /chat "file", GET /chat/file?id=). chat.file points here.
-- A database made before files existed also needs: ALTER TABLE chat ADD COLUMN file INTEGER;
CREATE TABLE IF NOT EXISTS chat_files (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, size INTEGER, data BLOB, at INTEGER);
-- Crash and log reports from players (POST /crash; read with GET /crash?admin=ADMIN_KEY).
CREATE TABLE IF NOT EXISTS crash_reports (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER, device TEXT, build TEXT, model TEXT, ios TEXT, kind TEXT, note TEXT, log TEXT);
CREATE INDEX IF NOT EXISTS crash_device ON crash_reports (device, at);
-- Up to 3 pictures of a report (POST /crash "images", GET /crash/img?id=&n=).
CREATE TABLE IF NOT EXISTS crash_images (report INTEGER, n INTEGER, data BLOB, PRIMARY KEY (report, n));
-- Cloud saves (POST /save/part, /save/done; GET /save/info, /save/part). A save is up to 20 parts of 1.5 MB.
CREATE TABLE IF NOT EXISTS cloud_saves (code TEXT, upload INTEGER, part INTEGER, data BLOB, PRIMARY KEY (code, upload, part));
CREATE TABLE IF NOT EXISTS cloud_save_meta (code TEXT PRIMARY KEY, upload INTEGER, parts INTEGER, size INTEGER, at INTEGER, device TEXT);
