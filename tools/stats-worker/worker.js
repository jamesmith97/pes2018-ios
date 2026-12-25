// PES 2018 iOS launcher: anonymous counters (hearts and players).
// Cloudflare Worker with a D1 database bound as DB (schema.sql).
// The app sends only a random id it made itself (no name, no Apple id).
//
//   GET  /stats            -> { hearts, players, today }
//   POST /open  {"id":..}  -> counts this device once ever and once a day
//   POST /heart {"id":..}  -> one heart per device
//   POST /key {"key":..,"device":..,"name":..} -> { ok, reason?, max? }
//        whether a launcher key may play on this device: refused when the owner
//        revoked it (keys.revoked = 1) or it is already on max_devices other devices.
const ID = /^[0-9a-f]{32}$/;
const DEFAULT_MAX_DEVICES = 1000000;   // any number of devices, the owner's choice (2026-12-24)
//   GET  /chat?after=<id>  -> { messages: [{ id, name, text, at, image }] } (the last 60 when after=0)
//   POST /chat {"device":..,"name":..,"text":..,"image"?: base64 JPEG} -> { ok, reason? }
//        one message every 3 s per device, one photo every 30 s; chat_bans blocks a device;
//        chat.hidden hides one (and its photo).
//   GET  /chat/img?id=<n>  -> the JPEG stored as chat_images.id = n
//   GET  /chat also takes &from=<oldest id shown>&device=<id> and then returns
//        reactions: [{ message, emoji, n }] and mine: [{ message, emoji }] for those messages.
//   POST /chat/react {"device":..,"id":<message>,"emoji":..} -> { ok }  one reaction per device and
//        message (Facebook style); the same emoji again, or "", takes it back.
//   POST /chat may carry "file" (base64, at most 1 MB) and "file_name"; one file a minute per
//        device; game files (.cpk .xex .iso ...) are refused.
//   GET  /chat/file?id=<n> -> the file, as a download named as it was sent
//   POST /ping {"id":..}   -> { online }  the app sends this every minute while it is open
//        (launcher or in a match); online = devices heard from in the last 2 minutes.
//        GET /chat also returns online.
//   Dev (owner) mode: the Worker secret ADMIN_KEY (Settings > Variables, type Secret) is the
//   password. A POST /chat whose "admin" matches it is marked dev (red name in the app), and
//   nobody else may post under a dev's name.
//   POST /chat/admin {"admin":..,"action":"check"|"hide"|"ban"|"unban_all"|"clear","id"?:<message>}
//        hide = delete one message; ban = block its sender's device and delete all their messages;
//        clear = delete every message. GET /chat returns hidden: [ids] (from &from=) so phones
//        that already show a deleted message drop it.
//   POST /crash {"device":..,"build":..,"model":..,"ios":..,"kind":"crash"|"manual","note"?:..,"log":..,
//        "images"?:[base64 JPEG, ...]} -> { ok, id, images }
//        a player's log (the app sends the last 400 KB) with up to 3 pictures, at most one of each
//        kind every 2 minutes per device. images = how many pictures were kept.
//   GET  /crash?admin=<ADMIN_KEY>            -> the last 100 reports (no logs)
//   GET  /crash/log?id=<n>&admin=<ADMIN_KEY> -> one report's log as a text download
//   GET  /crash/img?id=<n>&n=<0..2>&admin=<ADMIN_KEY> -> one of its pictures
//   Cloud saves, keyed by a 12-character save code the phone makes (A-Z, 2-9):
//   POST /save/part {"code":..,"device":..,"upload":<ms>,"part":n,"parts":N,"data":base64 <= 1.5 MB}
//   POST /save/done {"code":..,"upload":..,"parts":N,"size":bytes} -> makes that upload the save and
//        drops the older one (an upload cut short never replaces a good save)
//   GET  /save/info?code=..          -> { ok, parts, size, at }
//   GET  /save/part?code=..&part=n   -> the bytes of one part
const ONLINE_WINDOW = 120000;
const SAVE_CODE = /^[A-Z2-9]{12}$/;
const SAVE_PART = 1536 * 1024;
const SAVE_PARTS = 20;
const MAX_LOG = 512 * 1024;
const CRASH_EVERY = 120000;
const CRASH_IMAGES = 3;
const MAX_NOTE = 2000;
const MAX_IMAGE = 300 * 1024;
const IMAGE_EVERY = 30000;
const MAX_FILE = 1024 * 1024;
const FILE_EVERY = 60000;
const EMOJI = ["👍", "❤️", "😂", "😮", "😢", "😡"];
const REFUSED_FILES = /\.(cpk|xex|iso|god|xcp|bin|img|dat|zip|rar|7z|ipa|apk)$/i;

//   POST /chat may carry "reply_to" (a message id); GET /chat then gives reply_to, reply_name and
//   reply_text (the first 80 characters, empty once that message is deleted).
const CHAT_COLUMNS = "c.id AS id, c.name AS name, c.text AS text, c.at AS at, c.image AS image, c.dev AS dev, " +
  "c.file AS file, f.name AS file_name, f.size AS file_size, c.reply_to AS reply_to, r.name AS reply_name, " +
  "CASE WHEN r.hidden = 0 THEN substr(r.text, 1, 80) ELSE '' END AS reply_text " +
  "FROM chat c LEFT JOIN chat_files f ON f.id = c.file LEFT JOIN chat r ON r.id = c.reply_to";

async function readChat(db, url) {
  const after = Math.max(0, parseInt(url.searchParams.get("after") || "0", 10) || 0);
  const rows = after
    ? await db.prepare("SELECT " + CHAT_COLUMNS + " WHERE c.id > ? AND c.hidden = 0 ORDER BY c.id LIMIT 100").bind(after).all()
    : await db.prepare("SELECT * FROM (SELECT " + CHAT_COLUMNS + " WHERE c.hidden = 0 ORDER BY c.id DESC LIMIT 60) ORDER BY id").all();
  const body = { messages: rows.results, online: await online(db) };
  // Reactions for every message the phone shows (from its oldest one), refreshed each poll.
  const from = Math.max(0, parseInt(url.searchParams.get("from") || "0", 10) || 0);
  if (from) {
    const device = (url.searchParams.get("device") || "").toLowerCase();
    const [all, mine, hidden] = await db.batch([
      db.prepare("SELECT message, emoji, COUNT(*) AS n FROM chat_reactions WHERE message >= ? GROUP BY message, emoji").bind(from),
      db.prepare("SELECT message, emoji FROM chat_reactions WHERE message >= ? AND device = ?").bind(from, ID.test(device) ? device : "-"),
      db.prepare("SELECT id FROM chat WHERE id >= ? AND hidden = 1 ORDER BY id DESC LIMIT 300").bind(from),
    ]);
    body.reactions = all.results;
    body.mine = mine.results;
    body.hidden = hidden.results.map((r) => r.id);
  }
  return json(body);
}

async function react(db, body) {
  const device = typeof body.device === "string" ? body.device.toLowerCase() : "";
  const id = Number.isInteger(body.id) ? body.id : parseInt(body.id, 10) || 0;
  const emoji = typeof body.emoji === "string" ? body.emoji : "";
  if (!ID.test(device) || id <= 0 || (emoji && !EMOJI.includes(emoji))) return json({ ok: false, reason: "bad" }, 400);
  if (await db.prepare("SELECT 1 AS y FROM chat_bans WHERE device = ?").bind(device).first())
    return json({ ok: false, reason: "banned" });
  const had = await db.prepare("SELECT emoji FROM chat_reactions WHERE message = ? AND device = ?").bind(id, device).first();
  if (!emoji || (had && had.emoji === emoji)) {
    await db.prepare("DELETE FROM chat_reactions WHERE message = ? AND device = ?").bind(id, device).run();
  } else {
    await db.prepare("INSERT INTO chat_reactions (message, device, emoji, at) VALUES (?, ?, ?, ?) " +
      "ON CONFLICT(message, device) DO UPDATE SET emoji = excluded.emoji, at = excluded.at").bind(id, device, emoji, Date.now()).run();
  }
  return json({ ok: true });
}

async function readFile(db, url) {
  const id = parseInt(url.searchParams.get("id") || "0", 10) || 0;
  const row = id && await db.prepare(
    "SELECT f.data AS data, f.name AS name FROM chat_files f JOIN chat c ON c.file = f.id WHERE f.id = ? AND c.hidden = 0").bind(id).first();
  if (!row || !row.data) return json({ error: "not found" }, 404);
  return new Response(new Uint8Array(row.data), {
    headers: { "content-type": "application/octet-stream",
               "content-disposition": "attachment; filename*=UTF-8''" + encodeURIComponent(row.name || "file"),
               "cache-control": "public, max-age=31536000, immutable" },
  });
}

function decodeFile(b64) {
  if (typeof b64 !== "string" || !b64) return null;
  if (b64.length > Math.ceil(MAX_FILE / 3) * 4 + 8) return "big";
  let bin;
  try { bin = atob(b64); } catch { return "bad"; }
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  return bytes.length ? bytes : "bad";
}

async function online(db) {
  const r = await db.prepare("SELECT COUNT(*) AS n FROM presence WHERE at > ?").bind(Date.now() - ONLINE_WINDOW).first();
  return r ? r.n : 0;
}

async function ping(db, body) {
  const id = typeof body.id === "string" ? body.id.toLowerCase() : "";
  if (!ID.test(id)) return json({ error: "bad id" }, 400);
  const now = Date.now();
  await db.batch([
    db.prepare("INSERT INTO presence (id, at) VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET at = excluded.at").bind(id, now),
    db.prepare("DELETE FROM presence WHERE at < ?").bind(now - 86400000),
  ]);
  return json({ online: await online(db) });
}

async function readImage(db, url) {
  const id = parseInt(url.searchParams.get("id") || "0", 10) || 0;
  const row = id && await db.prepare(
    "SELECT i.data AS data FROM chat_images i JOIN chat c ON c.image = i.id WHERE i.id = ? AND c.hidden = 0").bind(id).first();
  if (!row || !row.data) return json({ error: "not found" }, 404);
  return new Response(new Uint8Array(row.data), {
    headers: { "content-type": "image/jpeg", "cache-control": "public, max-age=31536000, immutable" },
  });
}

function decodeImage(b64) {
  if (typeof b64 !== "string" || !b64) return null;
  if (b64.length > Math.ceil(MAX_IMAGE / 3) * 4 + 8) return "big";
  let bin;
  try { bin = atob(b64); } catch { return "bad"; }
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  if (bytes.length < 4 || bytes[0] !== 0xff || bytes[1] !== 0xd8) return "bad";   // JPEG only
  return bytes;
}

function isAdmin(env, body) {
  const key = typeof body.admin === "string" ? body.admin : "";
  const want = typeof env.ADMIN_KEY === "string" ? env.ADMIN_KEY : "";
  if (want.length < 8 || key.length !== want.length) return false;
  let diff = 0;
  for (let i = 0; i < want.length; i++) diff |= want.charCodeAt(i) ^ key.charCodeAt(i);
  return diff === 0;
}

async function admin(db, env, body) {
  if (!isAdmin(env, body)) return json({ ok: false, reason: "denied" }, 403);
  const id = parseInt(body.id, 10) || 0;
  switch (body.action) {
    case "check":
      return json({ ok: true });
    case "hide":
      await db.prepare("UPDATE chat SET hidden = 1 WHERE id = ?").bind(id).run();
      return json({ ok: true });
    case "ban": {
      const m = await db.prepare("SELECT device, dev FROM chat WHERE id = ?").bind(id).first();
      if (!m || m.dev) return json({ ok: false, reason: "bad" }, 400);
      await db.batch([
        db.prepare("INSERT OR IGNORE INTO chat_bans (device) VALUES (?)").bind(m.device),
        db.prepare("UPDATE chat SET hidden = 1 WHERE device = ?").bind(m.device),
      ]);
      return json({ ok: true });
    }
    case "unban_all":
      await db.prepare("DELETE FROM chat_bans").run();
      return json({ ok: true });
    case "clear":
      await db.prepare("UPDATE chat SET hidden = 1 WHERE hidden = 0").run();
      return json({ ok: true });
  }
  return json({ ok: false, reason: "bad" }, 400);
}

async function postCrash(db, body) {
  const device = typeof body.device === "string" ? body.device.toLowerCase() : "";
  const str = (v, n) => (typeof v === "string" ? v.slice(0, n) : "");
  const log = str(body.log, MAX_LOG);
  if (!ID.test(device) || !log) return json({ ok: false, reason: "bad" }, 400);
  const kind = body.kind === "manual" ? "manual" : "crash";
  const images = (Array.isArray(body.images) ? body.images.slice(0, CRASH_IMAGES) : [])
    .map(decodeImage).filter((i) => i instanceof Uint8Array);
  const now = Date.now();
  const last = await db.prepare("SELECT MAX(at) AS t FROM crash_reports WHERE device = ? AND kind = ?").bind(device, kind).first();
  if (last && last.t && now - last.t < CRASH_EVERY) return json({ ok: false, reason: "slow" });
  const r = await db.prepare(
    "INSERT INTO crash_reports (at, device, build, model, ios, kind, note, log) VALUES (?, ?, ?, ?, ?, ?, ?, ?)")
    .bind(now, device, str(body.build, 16), str(body.model, 40), str(body.ios, 16),
      kind, str(body.note, MAX_NOTE), log).run();
  const id = r.meta.last_row_id;
  // The report is already kept: a picture that cannot be stored must not make the phone send it again.
  let kept = 0;
  for (const image of images) {
    try {
      await db.prepare("INSERT INTO crash_images (report, n, data) VALUES (?, ?, ?)").bind(id, kept, image).run();
      kept++;
    } catch (e) {
      console.error("crash image", e);
    }
  }
  return json({ ok: true, id, images: kept });
}

async function readCrashes(db, env, url) {
  if (!isAdmin(env, { admin: url.searchParams.get("admin") || "" })) return json({ ok: false, reason: "denied" }, 403);
  if (url.pathname === "/crash/log") {
    const id = parseInt(url.searchParams.get("id") || "0", 10) || 0;
    const row = await db.prepare("SELECT log, at, build, model FROM crash_reports WHERE id = ?").bind(id).first();
    if (!row) return json({ ok: false }, 404);
    return new Response(row.log, { headers: {
      "content-type": "text/plain; charset=utf-8", "cache-control": "no-store",
      "content-disposition": `attachment; filename="pes18-report-${id}-build${row.build}.log"` } });
  }
  if (url.pathname === "/crash/img") {
    const id = parseInt(url.searchParams.get("id") || "0", 10) || 0;
    const n = parseInt(url.searchParams.get("n") || "0", 10) || 0;
    const row = await db.prepare("SELECT data FROM crash_images WHERE report = ? AND n = ?").bind(id, n).first();
    if (!row) return json({ ok: false }, 404);
    return new Response(new Uint8Array(row.data), { headers: { "content-type": "image/jpeg", "cache-control": "no-store" } });
  }
  const rows = await db.prepare(
    "SELECT id, at, build, model, ios, kind, note, length(log) AS size, " +
    "(SELECT COUNT(*) FROM crash_images i WHERE i.report = crash_reports.id) AS images FROM crash_reports ORDER BY id DESC LIMIT 100").all();
  return json({ reports: rows.results });
}

function b64bytes(s) {
  const bin = atob(s);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

async function savePart(db, body) {
  const code = String(body.code || "");
  const upload = parseInt(body.upload, 10) || 0, part = parseInt(body.part, 10), parts = parseInt(body.parts, 10);
  if (!SAVE_CODE.test(code) || !upload || !(parts >= 1 && parts <= SAVE_PARTS) || !(part >= 0 && part < parts) ||
      typeof body.data !== "string") return json({ ok: false, reason: "bad" }, 400);
  let data;
  try { data = b64bytes(body.data); } catch (e) { return json({ ok: false, reason: "bad" }, 400); }
  if (data.length > SAVE_PART) return json({ ok: false, reason: "big" }, 413);
  await db.prepare("INSERT OR REPLACE INTO cloud_saves (code, upload, part, data) VALUES (?, ?, ?, ?)")
    .bind(code, upload, part, data).run();
  return json({ ok: true });
}

async function saveDone(db, body) {
  const code = String(body.code || "");
  const upload = parseInt(body.upload, 10) || 0, parts = parseInt(body.parts, 10) || 0, size = parseInt(body.size, 10) || 0;
  if (!SAVE_CODE.test(code) || !upload || !(parts >= 1 && parts <= SAVE_PARTS)) return json({ ok: false, reason: "bad" }, 400);
  const have = await db.prepare("SELECT COUNT(*) AS n FROM cloud_saves WHERE code = ? AND upload = ?").bind(code, upload).first();
  if (!have || have.n !== parts) return json({ ok: false, reason: "missing" });
  const device = typeof body.device === "string" ? body.device.toLowerCase().slice(0, 32) : "";
  await db.batch([
    db.prepare("INSERT OR REPLACE INTO cloud_save_meta (code, upload, parts, size, at, device) VALUES (?, ?, ?, ?, ?, ?)")
      .bind(code, upload, parts, size, Date.now(), device),
    db.prepare("DELETE FROM cloud_saves WHERE code = ? AND upload <> ?").bind(code, upload),
  ]);
  return json({ ok: true });
}

async function readSave(db, url) {
  const code = url.searchParams.get("code") || "";
  if (!SAVE_CODE.test(code)) return json({ ok: false, reason: "bad" }, 400);
  const meta = await db.prepare("SELECT upload, parts, size, at FROM cloud_save_meta WHERE code = ?").bind(code).first();
  if (!meta) return json({ ok: false, reason: "none" }, 404);
  if (url.pathname === "/save/info") return json({ ok: true, parts: meta.parts, size: meta.size, at: meta.at });
  const part = parseInt(url.searchParams.get("part") || "-1", 10);
  const row = await db.prepare("SELECT data FROM cloud_saves WHERE code = ? AND upload = ? AND part = ?")
    .bind(code, meta.upload, part).first();
  if (!row) return json({ ok: false, reason: "none" }, 404);
  // D1 hands a BLOB back as an array of numbers, which Response would write out as text.
  return new Response(new Uint8Array(row.data), { headers: { "content-type": "application/octet-stream", "cache-control": "no-store" } });
}

async function postChat(db, body, env) {
  const device = typeof body.device === "string" ? body.device.toLowerCase() : "";
  const name = typeof body.name === "string" ? body.name.trim().slice(0, 20) : "";
  const text = typeof body.text === "string" ? body.text.trim().slice(0, 200) : "";
  const image = decodeImage(body.image);
  if (image === "big") return json({ ok: false, reason: "big" }, 413);
  if (image === "bad") return json({ ok: false, reason: "bad" }, 400);
  const file = decodeFile(body.file);
  const fileName = typeof body.file_name === "string" ? body.file_name.replace(/[\\/\u0000-\u001f]/g, "_").slice(0, 80) : "";
  if (file === "big") return json({ ok: false, reason: "big_file" }, 413);
  if (file === "bad") return json({ ok: false, reason: "bad" }, 400);
  if (file && (!fileName || REFUSED_FILES.test(fileName))) return json({ ok: false, reason: "file_type" });
  if (!ID.test(device) || name.length < 2 || (!text && !image && !file)) return json({ ok: false, reason: "bad" }, 400);
  const dev = isAdmin(env, body) ? 1 : 0;
  if (!dev && await db.prepare("SELECT 1 AS y FROM chat_bans WHERE device = ?").bind(device).first())
    return json({ ok: false, reason: "banned" });
  // Only the dev may use a name the dev has used.
  if (!dev && await db.prepare("SELECT 1 AS y FROM chat WHERE dev = 1 AND lower(name) = lower(?) LIMIT 1").bind(name).first())
    return json({ ok: false, reason: "name_taken" });
  const replyTo = parseInt(body.reply_to, 10) || 0;
  const now = Date.now();
  const last = await db.prepare("SELECT MAX(at) AS t FROM chat WHERE device = ?").bind(device).first();
  if (last && last.t && now - last.t < 3000) return json({ ok: false, reason: "slow" });
  let imageId = null;
  if (image) {
    const li = await db.prepare("SELECT MAX(at) AS t FROM chat WHERE device = ? AND image IS NOT NULL").bind(device).first();
    if (li && li.t && now - li.t < IMAGE_EVERY) return json({ ok: false, reason: "slow_image" });
    const r = await db.prepare("INSERT INTO chat_images (data, at) VALUES (?, ?)").bind(image, now).run();
    imageId = r.meta.last_row_id;
  }
  let fileId = null;
  if (file) {
    const lf = await db.prepare("SELECT MAX(at) AS t FROM chat WHERE device = ? AND file IS NOT NULL").bind(device).first();
    if (lf && lf.t && now - lf.t < FILE_EVERY) return json({ ok: false, reason: "slow_file" });
    const r = await db.prepare("INSERT INTO chat_files (name, size, data, at) VALUES (?, ?, ?, ?)").bind(fileName, file.length, file, now).run();
    fileId = r.meta.last_row_id;
  }
  await db.prepare("INSERT INTO chat (device, name, text, at, hidden, image, file, dev, reply_to) VALUES (?, ?, ?, ?, 0, ?, ?, ?, ?)")
    .bind(device, name, text, now, imageId, fileId, dev, replyTo > 0 ? replyTo : null).run();
  return json({ ok: true });
}

async function checkKey(db, body) {
  const key = typeof body.key === "string" ? body.key.toLowerCase() : "";
  const device = typeof body.device === "string" ? body.device.toLowerCase() : "";
  const name = typeof body.name === "string" ? body.name.slice(0, 80) : "";
  if (!ID.test(key) || !ID.test(device)) return json({ error: "bad id" }, 400);
  const now = Date.now();
  await db.prepare("INSERT OR IGNORE INTO keys (id, name, revoked, max_devices, first) VALUES (?, ?, 0, ?, ?)")
    .bind(key, name, DEFAULT_MAX_DEVICES, now).run();
  const k = await db.prepare("SELECT revoked, max_devices FROM keys WHERE id = ?").bind(key).first();
  if (k.revoked) return json({ ok: false, reason: "revoked" });
  const known = await db.prepare("SELECT 1 AS y FROM key_devices WHERE key = ? AND device = ?").bind(key, device).first();
  if (!known) {
    const c = await db.prepare("SELECT COUNT(*) AS n FROM key_devices WHERE key = ?").bind(key).first();
    if (c.n >= k.max_devices) return json({ ok: false, reason: "devices", max: k.max_devices });
    await db.prepare("INSERT OR IGNORE INTO key_devices (key, device, first, last) VALUES (?, ?, ?, ?)")
      .bind(key, device, now, now).run();
  } else {
    await db.prepare("UPDATE key_devices SET last = ? WHERE key = ? AND device = ?").bind(now, key, device).run();
  }
  return json({ ok: true });
}

async function stats(db) {
  const today = new Date().toISOString().slice(0, 10);
  const [h, p, t] = await db.batch([
    db.prepare("SELECT COUNT(*) AS n FROM hearts"),
    db.prepare("SELECT COUNT(*) AS n FROM devices"),
    db.prepare("SELECT COUNT(*) AS n FROM opens WHERE day = ?").bind(today),
  ]);
  return { hearts: h.results[0].n, players: p.results[0].n, today: t.results[0].n };
}

function json(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json", "cache-control": "no-store" },
  });
}

export default {
  async fetch(request, env) {
    const { pathname } = new URL(request.url);
    try {
      if (request.method === "GET" && pathname === "/stats") return json(await stats(env.DB));
      if (request.method === "GET" && pathname === "/chat/img") return await readImage(env.DB, new URL(request.url));
      if (request.method === "GET" && pathname === "/chat/file") return await readFile(env.DB, new URL(request.url));
      if (request.method === "POST" && pathname === "/chat/react")
        return await react(env.DB, await request.json().catch(() => ({})));
      if (request.method === "GET" && pathname === "/chat") return await readChat(env.DB, new URL(request.url));
      if (request.method === "POST" && pathname === "/chat")
        return await postChat(env.DB, await request.json().catch(() => ({})), env);
      if (request.method === "POST" && pathname === "/save/part")
        return await savePart(env.DB, await request.json().catch(() => ({})));
      if (request.method === "POST" && pathname === "/save/done")
        return await saveDone(env.DB, await request.json().catch(() => ({})));
      if (request.method === "GET" && (pathname === "/save/info" || pathname === "/save/part"))
        return await readSave(env.DB, new URL(request.url));
      if (request.method === "POST" && pathname === "/crash")
        return await postCrash(env.DB, await request.json().catch(() => ({})));
      if (request.method === "GET" && (pathname === "/crash" || pathname === "/crash/log" || pathname === "/crash/img"))
        return await readCrashes(env.DB, env, new URL(request.url));
      if (request.method === "POST" && pathname === "/chat/admin")
        return await admin(env.DB, env, await request.json().catch(() => ({})));
      if (request.method === "POST" && pathname === "/ping")
        return await ping(env.DB, await request.json().catch(() => ({})));
      if (request.method === "POST" && pathname === "/key")
        return await checkKey(env.DB, await request.json().catch(() => ({})));
      if (request.method === "POST" && (pathname === "/open" || pathname === "/heart")) {
        const body = await request.json().catch(() => ({}));
        const id = typeof body.id === "string" ? body.id.toLowerCase() : "";
        if (!ID.test(id)) return json({ error: "bad id" }, 400);
        const now = Date.now();
        if (pathname === "/open") {
          const today = new Date(now).toISOString().slice(0, 10);
          await env.DB.batch([
            env.DB.prepare("INSERT OR IGNORE INTO devices (id, first) VALUES (?, ?)").bind(id, now),
            env.DB.prepare("INSERT OR IGNORE INTO opens (id, day) VALUES (?, ?)").bind(id, today),
          ]);
        } else {
          await env.DB.prepare("INSERT OR IGNORE INTO hearts (id, at) VALUES (?, ?)").bind(id, now).run();
        }
        return json(await stats(env.DB));
      }
      return json({ error: "not found" }, 404);
    } catch (e) {
      return json({ error: "server" }, 500);
    }
  },
};
