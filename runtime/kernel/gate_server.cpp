// Online probe: a stand-in for Konami's PES 2018 game servers, inside the app.
//
// With "ทดสอบออนไลน์" on, the title connects to 10.126.0.1:27000 (net.cpp) and
// talks to it in the format worked out from the probe logs:
//
//   every byte of a packet is XORed with 5B 9F 2E 64 (repeating from its start)
//   (a message longer than 1024 bytes comes in parts 0x0070, 0x0071 ..., 0x0072: see Take)
//   header, 24 bytes: be16 0x0060, be16 body length, be32 sequence,
//                     MD5 of (the first 8 header bytes + the body)
//   body: Blowfish ECB (the title's own P/S tables at 83D85BF0, the 56-byte key
//         the title schedules in sub_839DB290) of
//         be32 payload length, be32 unpacked length, u8 1 = zlib / 0 = plain,
//         payload, zero padding to 8 bytes
//   payload: one msgpack map, { msgid: "CMD_...", rqid: n, svrtype, client, ... }
//
// Every message the title sends is decoded and logged ("probe: gate <- ...").
// CMD_GET_SVRLIST is answered with a list of servers that all point back here;
// any other command gets { msgid, rqid, result: "NOERR" }, so the log shows what
// the title asks for next. "result" is a string: the title's reply parser for
// CMD_GET_SVRLIST (sub_83807248) copies it into a std::string; it read our first
// guess, the integer 0, as nothing and stopped there.
#include "gate_server.h"
#include "server_link.h"
#include "kernel.h"
#include "../guest.h"
#include "../log.h"

#include <zlib.h>

#include <cerrno>
#include <cstdlib>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <unistd.h>

#include <cstdio>
#include <ctime>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace
{
    constexpr uint8_t kXor[4] = { 0x5B, 0x9F, 0x2E, 0x64 };
    constexpr uint32_t kBlowfishTables = 0x83D85BF0;   // P[18] then S[4][256], big-endian

    // ---- MD5 (RFC 1321)
    struct Md5
    {
        uint32_t a = 0x67452301, b = 0xefcdab89, c = 0x98badcfe, d = 0x10325476;
        uint64_t total = 0;
        uint8_t buf[64];
        size_t used = 0;

        static uint32_t Rol(uint32_t x, int c) { return (x << c) | (x >> (32 - c)); }
        void Block(const uint8_t* p)
        {
            static const uint32_t K[64] = {
                0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
                0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
                0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
                0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
                0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
                0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
                0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
                0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391 };
            static const int R[64] = { 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
                                       5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
                                       4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
                                       6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21 };
            uint32_t m[16];
            for (int i = 0; i < 16; i++)
                m[i] = p[i * 4] | (p[i * 4 + 1] << 8) | (p[i * 4 + 2] << 16) | (uint32_t(p[i * 4 + 3]) << 24);
            uint32_t A = a, B = b, C = c, D = d;
            for (int i = 0; i < 64; i++)
            {
                uint32_t f;
                int g;
                if (i < 16) { f = (B & C) | (~B & D); g = i; }
                else if (i < 32) { f = (D & B) | (~D & C); g = (5 * i + 1) % 16; }
                else if (i < 48) { f = B ^ C ^ D; g = (3 * i + 5) % 16; }
                else { f = C ^ (B | ~D); g = (7 * i) % 16; }
                const uint32_t t = D;
                D = C;
                C = B;
                B = B + Rol(A + f + K[i] + m[g], R[i]);
                A = t;
            }
            a += A; b += B; c += C; d += D;
        }
        void Add(const uint8_t* p, size_t n)
        {
            total += n;
            while (n--)
            {
                buf[used++] = *p++;
                if (used == 64) { Block(buf); used = 0; }
            }
        }
        void Finish(uint8_t out[16])
        {
            const uint64_t bits = total * 8;
            const uint8_t one = 0x80, zero = 0;
            Add(&one, 1);
            while (used != 56) Add(&zero, 1);
            uint8_t len[8];
            for (int i = 0; i < 8; i++) len[i] = uint8_t(bits >> (8 * i));
            Add(len, 8);
            const uint32_t v[4] = { a, b, c, d };
            for (int i = 0; i < 16; i++) out[i] = uint8_t(v[i / 4] >> (8 * (i % 4)));
        }
    };

    // ---- Blowfish with the title's own initial tables
    struct Blowfish
    {
        uint32_t P[18], S[4][256];
        bool ready = false;

        uint32_t F(uint32_t x) const
        {
            return ((S[0][x >> 24] + S[1][(x >> 16) & 255]) ^ S[2][(x >> 8) & 255]) + S[3][x & 255];
        }
        void Encrypt(uint32_t& l, uint32_t& r) const
        {
            for (int i = 0; i < 16; i++) { l ^= P[i]; r ^= F(l); std::swap(l, r); }
            std::swap(l, r);
            r ^= P[16];
            l ^= P[17];
        }
        void Decrypt(uint32_t& l, uint32_t& r) const
        {
            for (int i = 17; i > 1; i--) { l ^= P[i]; r ^= F(l); std::swap(l, r); }
            std::swap(l, r);
            r ^= P[1];
            l ^= P[0];
        }
        void SetKey(const uint8_t* key, size_t n)
        {
            const be32* t = GuestPtr<be32>(kBlowfishTables);
            for (int i = 0; i < 18; i++) P[i] = uint32_t(t[i]);
            for (int i = 0; i < 1024; i++) S[i / 256][i % 256] = uint32_t(t[18 + i]);
            for (int i = 0, k = 0; i < 18; i++)
            {
                uint32_t v = 0;
                for (int j = 0; j < 4; j++, k++) v = (v << 8) | key[k % n];
                P[i] ^= v;
            }
            uint32_t l = 0, r = 0;
            for (int i = 0; i < 18; i += 2) { Encrypt(l, r); P[i] = l; P[i + 1] = r; }
            for (int s = 0; s < 4; s++)
                for (int i = 0; i < 256; i += 2) { Encrypt(l, r); S[s][i] = l; S[s][i + 1] = r; }
            ready = true;
        }
        void Run(std::vector<uint8_t>& data, bool encrypt) const
        {
            for (size_t i = 0; i + 8 <= data.size(); i += 8)
            {
                uint8_t* p = data.data() + i;
                uint32_t l = (p[0] << 24) | (p[1] << 16) | (p[2] << 8) | p[3];
                uint32_t r = (p[4] << 24) | (p[5] << 16) | (p[6] << 8) | p[7];
                if (encrypt) Encrypt(l, r); else Decrypt(l, r);
                for (int j = 0; j < 4; j++) { p[j] = uint8_t(l >> (24 - 8 * j)); p[4 + j] = uint8_t(r >> (24 - 8 * j)); }
            }
        }
    };

    // ---- msgpack: just what these messages use
    struct Value
    {
        enum Kind { Nil, Bool, Int, Str, Arr, Map } kind = Nil;
        int64_t i = 0;
        std::string s;
        std::vector<Value> items;                          // Arr, or Map as key, value, key, value...
        const Value* Get(const char* key) const
        {
            for (size_t k = 0; kind == Map && k + 1 < items.size(); k += 2)
                if (items[k].kind == Str && items[k].s == key) return &items[k + 1];
            return nullptr;
        }
    };

    bool Read(const uint8_t*& p, const uint8_t* end, Value& v, int depth = 0)
    {
        if (p >= end || depth > 16) return false;
        const uint8_t t = *p++;
        auto need = [&](size_t n) { return size_t(end - p) >= n; };
        auto be = [&](int n) { uint64_t x = 0; for (int k = 0; k < n; k++) x = (x << 8) | *p++; return x; };
        auto str = [&](size_t n) { if (!need(n)) return false; v.kind = Value::Str; v.s.assign((const char*)p, n); p += n; return true; };
        auto arr = [&](size_t n, bool map) {
            v.kind = map ? Value::Map : Value::Arr;
            for (size_t k = 0; k < n * (map ? 2 : 1); k++)
            {
                v.items.emplace_back();
                if (!Read(p, end, v.items.back(), depth + 1)) return false;
            }
            return true;
        };
        if (t <= 0x7f) { v.kind = Value::Int; v.i = t; return true; }
        if (t >= 0xe0) { v.kind = Value::Int; v.i = int8_t(t); return true; }
        if ((t & 0xe0) == 0xa0) return str(t & 31);
        if ((t & 0xf0) == 0x90) return arr(t & 15, false);
        if ((t & 0xf0) == 0x80) return arr(t & 15, true);
        switch (t)
        {
        case 0xc0: v.kind = Value::Nil; return true;
        case 0xc2: case 0xc3: v.kind = Value::Bool; v.i = t & 1; return true;
        case 0xcc: if (!need(1)) return false; v.kind = Value::Int; v.i = int64_t(be(1)); return true;
        case 0xcd: if (!need(2)) return false; v.kind = Value::Int; v.i = int64_t(be(2)); return true;
        case 0xce: if (!need(4)) return false; v.kind = Value::Int; v.i = int64_t(be(4)); return true;
        case 0xcf: if (!need(8)) return false; v.kind = Value::Int; v.i = int64_t(be(8)); return true;
        case 0xd0: if (!need(1)) return false; v.kind = Value::Int; v.i = int8_t(be(1)); return true;
        case 0xd1: if (!need(2)) return false; v.kind = Value::Int; v.i = int16_t(be(2)); return true;
        case 0xd2: if (!need(4)) return false; v.kind = Value::Int; v.i = int32_t(be(4)); return true;
        case 0xd3: if (!need(8)) return false; v.kind = Value::Int; v.i = int64_t(be(8)); return true;
        case 0xd9: case 0xc4: if (!need(1)) return false; return str(size_t(be(1)));
        case 0xda: case 0xc5: if (!need(2)) return false; return str(size_t(be(2)));
        case 0xdb: case 0xc6: if (!need(4)) return false; return str(size_t(be(4)));
        case 0xdc: if (!need(2)) return false; return arr(size_t(be(2)), false);
        case 0xdd: if (!need(4)) return false; return arr(size_t(be(4)), false);
        case 0xde: if (!need(2)) return false; return arr(size_t(be(2)), true);
        case 0xdf: if (!need(4)) return false; return arr(size_t(be(4)), true);
        default: return false;   // floats and ext: not seen yet
        }
    }

    std::string Show(const Value& v)
    {
        switch (v.kind)
        {
        case Value::Nil: return "nil";
        case Value::Bool: return v.i ? "true" : "false";
        case Value::Int: return std::to_string(v.i);
        case Value::Str:
        {
            std::string out = "\"";
            for (unsigned char c : v.s) out += (c >= 32 && c < 127) ? char(c) : '.';
            return out + "\"";
        }
        case Value::Arr:
        {
            std::string out = "[";
            for (size_t k = 0; k < v.items.size(); k++) out += (k ? ", " : "") + Show(v.items[k]);
            return out + "]";
        }
        case Value::Map:
        {
            std::string out = "{";
            for (size_t k = 0; k + 1 < v.items.size(); k += 2)
                out += (k ? ", " : "") + Show(v.items[k]) + ": " + Show(v.items[k + 1]);
            return out + "}";
        }
        }
        return "?";
    }

    struct Pack
    {
        std::vector<uint8_t> out;
        void Byte(uint8_t b) { out.push_back(b); }
        void Be(uint64_t x, int n) { for (int k = n - 1; k >= 0; k--) Byte(uint8_t(x >> (8 * k))); }
        void Str(const std::string& s)
        {
            if (s.size() < 32) Byte(uint8_t(0xa0 | s.size()));
            else if (s.size() < 256) { Byte(0xd9); Byte(uint8_t(s.size())); }
            else { Byte(0xda); Be(s.size(), 2); }
            out.insert(out.end(), s.begin(), s.end());
        }
        void Int(int64_t v)
        {
            if (v >= 0 && v <= 0x7f) Byte(uint8_t(v));
            else if (v < 0 && v >= -32) Byte(uint8_t(int8_t(v)));
            else if (v >= 0 && v <= 0xffff) { Byte(0xcd); Be(uint64_t(v), 2); }
            else if (v >= 0 && v <= 0xffffffffll) { Byte(0xce); Be(uint64_t(v), 4); }
            else { Byte(0xd3); Be(uint64_t(v), 8); }
        }
        void Map(size_t n) { if (n < 16) Byte(uint8_t(0x80 | n)); else { Byte(0xde); Be(n, 2); } }
        void Arr(size_t n) { if (n < 16) Byte(uint8_t(0x90 | n)); else { Byte(0xdc); Be(n, 2); } }
    };

    // ---- the connections
    struct Connection
    {
        std::vector<uint8_t> in, out;
        uint32_t sequence = 0;
        std::shared_ptr<gate::ServerLink> remote;   // to the shared server; none: answer here
        std::vector<uint8_t> fromServer; // the server's bytes, split into packets for the log
        // A message in parts (Take): [0] from the server, [1] from the title.
        struct Parts { std::vector<uint8_t> payload; uint32_t raw = 0; uint8_t zipped = 0; } parts[2];
    };

    std::mutex g_lock;
    std::map<uint32_t, Connection> g_connections;
    Blowfish g_blowfish;
    std::vector<uint8_t> g_key;

    void Log(const std::string& line) { kernel::ProbeLog(line.c_str()); }

    void Frame(Connection& c, const std::vector<uint8_t>& payload)
    {
        std::vector<uint8_t> body;
        auto be32 = [&](uint32_t x) { for (int k = 3; k >= 0; k--) body.push_back(uint8_t(x >> (8 * k))); };
        be32(uint32_t(payload.size()));
        be32(uint32_t(payload.size()));
        body.push_back(0);
        body.insert(body.end(), payload.begin(), payload.end());
        while (body.size() % 8) body.push_back(0);
        g_blowfish.Run(body, true);

        std::vector<uint8_t> packet(24);
        packet[0] = 0x00; packet[1] = 0x60;
        packet[2] = uint8_t(body.size() >> 8); packet[3] = uint8_t(body.size());
        const uint32_t seq = ++c.sequence;
        for (int k = 0; k < 4; k++) packet[4 + k] = uint8_t(seq >> (24 - 8 * k));
        Md5 md5;
        md5.Add(packet.data(), 8);
        md5.Add(body.data(), body.size());
        md5.Finish(packet.data() + 8);
        packet.insert(packet.end(), body.begin(), body.end());
        for (size_t k = 0; k < packet.size(); k++) packet[k] ^= kXor[k % 4];
        c.out.insert(c.out.end(), packet.begin(), packet.end());
    }

    void Answer(Connection& c, const Value& message)
    {
        const Value* id = message.Get("msgid");
        const Value* rq = message.Get("rqid");
        const std::string msgid = id && id->kind == Value::Str ? id->s : "";
        const int64_t rqid = rq && rq->kind == Value::Int ? rq->i : 0;

        Pack p;
        if (msgid == "CMD_GET_SVRLIST")
        {
            // The server types the title knows (its svrtype names: GATE, ACCOUNT,
            // MENU, VDPCHAT), all of them here. A name it does not know may fail
            // its lookup and end the session.
            static const char* kTypes[] = { "GATE", "ACCOUNT", "MENU", "VDPCHAT" };
            const size_t n = sizeof kTypes / sizeof kTypes[0];
            p.Map(5);
            p.Str("msgid"); p.Str(msgid);
            p.Str("rqid"); p.Int(rqid);
            p.Str("result"); p.Str("NOERR");
            p.Str("server_num"); p.Int(int64_t(n));
            p.Str("svrlist"); p.Arr(n);
            for (size_t k = 0; k < n; k++)
            {
                p.Map(6);
                p.Str("svrtype"); p.Str(kTypes[k]);
                p.Str("svrport"); p.Int(27000);
                p.Str("svraddr"); p.Str("10.126.0.1");
                p.Str("max_player_num"); p.Int(1000);
                p.Str("player_num"); p.Int(1);
                p.Str("svrgid"); p.Int(int64_t(k + 1));
            }
        }
        else if (msgid == "CMD_GET_URLLIST")
        {
            // url_num (int), ulist [{ type, url }] (strings): no web pages.
            p.Map(5);
            p.Str("msgid"); p.Str(msgid);
            p.Str("rqid"); p.Int(rqid);
            p.Str("result"); p.Str("NOERR");
            p.Str("url_num"); p.Int(0);
            p.Str("ulist"); p.Arr(0);
        }
        else if (msgid == "CMD_GET_SVRVERSION")
        {
            // Every version is a string (parser sub_83805EE4-ish); answer with
            // the title's own, so nothing looks out of date.
            auto text = [&](const char* key, const char* fallback) {
                const Value* v = message.Get(key);
                return v && v->kind == Value::Str ? v->s : std::string(fallback);
            };
            p.Map(9);
            p.Str("msgid"); p.Str(msgid);
            p.Str("rqid"); p.Int(rqid);
            p.Str("result"); p.Str("NOERR");
            p.Str("version"); p.Str(text("patch_version", "1.00.00"));
            p.Str("patch_version"); p.Str(text("patch_version", "1.00.00"));
            p.Str("dlc_version"); p.Str(text("dlc_version", "3.00"));
            p.Str("eula_version"); p.Str("1");
            p.Str("eula_myclub_version"); p.Str("1");
            p.Str("livedata_version"); p.Str(text("livedata_version", "0"));
        }
        else if (msgid == "CMD_GET_GLOBALINFOTITLELIST")
        {
            // The top menu's news: none. (The count's key is spelt with three n's.)
            p.Map(5);
            p.Str("msgid"); p.Str(msgid);
            p.Str("rqid"); p.Int(rqid);
            p.Str("result"); p.Str("NOERR");
            p.Str("announce_info_list"); p.Arr(0);
            p.Str("annnounce_info_list_num"); p.Int(0);
        }
        else if (msgid == "CMD_GET_PLAYERLIST" || msgid == "CMD_CREATE_PLAYER")
        {
            // The ACCOUNT server's player of this console. An empty list sent the
            // title round CREATE_PLAYER -> GET_PLAYERLIST forever, so always
            // answer one player, named as the title last asked to create it.
            // Item types (parser near 8380EC6C): pid, date, point, match_num,
            // rating ints (pid positive only); name and division strings.
            static std::string playerName = "PES Player";
            if (msgid == "CMD_CREATE_PLAYER")
            {
                const Value* name = message.Get("name");
                if (name && name->kind == Value::Str && !name->s.empty()) playerName = name->s;
                p.Map(3);
                p.Str("msgid"); p.Str(msgid);
                p.Str("rqid"); p.Int(rqid);
                p.Str("result"); p.Str("NOERR");
            }
            else
            {
                p.Map(5);
                p.Str("msgid"); p.Str(msgid);
                p.Str("rqid"); p.Int(rqid);
                p.Str("result"); p.Str("NOERR");
                p.Str("player_count"); p.Int(1);
                p.Str("player_data"); p.Arr(1);
                p.Map(7);
                p.Str("pid"); p.Int(1);
                p.Str("date"); p.Int(int64_t(std::time(nullptr)));
                p.Str("point"); p.Int(0);
                p.Str("name"); p.Str(playerName);
                p.Str("match_num"); p.Int(0);
                p.Str("division"); p.Str("1");
                p.Str("rating"); p.Int(0);
            }
        }
        else if (msgid == "CMD_GET_SVRTIME")
        {
            // date: an unsigned integer, taken as seconds since 1970.
            p.Map(4);
            p.Str("msgid"); p.Str(msgid);
            p.Str("rqid"); p.Int(rqid);
            p.Str("result"); p.Str("NOERR");
            p.Str("date"); p.Int(int64_t(std::time(nullptr)));
        }
        else
        {
            p.Map(3);
            p.Str("msgid"); p.Str(msgid);
            p.Str("rqid"); p.Int(rqid);
            p.Str("result"); p.Str("NOERR");
        }
        const uint8_t* q = p.out.data();
        Value echo;
        Read(q, q + p.out.size(), echo);
        Log("gate -> " + Show(echo));
        Frame(c, p.out);
    }

    // One whole packet from the title (or, with "answer" false, from the shared
    // server): header (24) + body.
    void Take(Connection& c, std::vector<uint8_t> packet, bool answer = true)
    {
        for (size_t k = 0; k < packet.size(); k++) packet[k] ^= kXor[k % 4];
        std::vector<uint8_t> body(packet.begin() + 24, packet.end());
        char head[80];
        std::snprintf(head, sizeof head, "%02x%02x %02x%02x seq %u", packet[0], packet[1], packet[2], packet[3],
                      (packet[4] << 24) | (packet[5] << 16) | (packet[6] << 8) | packet[7]);
        if (!g_blowfish.ready) { Log(std::string("gate <- packet ") + head + ", no key yet"); return; }
        g_blowfish.Run(body, false);
        // 0x60 is a whole message. A longer one than a body holds (1024 bytes) comes as
        // 0x70 (which says the whole length first), 0x71 ... and 0x72.
        const uint8_t kind = packet[1];
        const bool more = kind == 0x71 || kind == 0x72;
        const size_t fields = more ? 4 : kind == 0x70 ? 13 : 9;
        if (body.size() < fields) { Log(std::string("gate <- packet ") + head + ", short"); return; }
        auto be32At = [&](size_t at) { return uint32_t(body[at]) << 24 | body[at + 1] << 16 | body[at + 2] << 8 | body[at + 3]; };
        const uint32_t length = be32At(kind == 0x70 ? 4 : 0);
        Connection::Parts& parts = c.parts[answer];
        if (!more) parts = { {}, be32At(fields - 5), body[fields - 1] };
        parts.payload.insert(parts.payload.end(), body.begin() + fields,
                             body.begin() + fields + std::min<size_t>(length, body.size() - fields));
        constexpr size_t kMost = 1 << 20;   // of a whole message
        if (parts.payload.size() > kMost || parts.raw > kMost)
        { parts = {}; Log(std::string("gate <- packet ") + head + ", too long"); return; }
        if (kind == 0x70 || kind == 0x71) return;
        std::vector<uint8_t> payload = std::move(parts.payload);
        if (parts.zipped == 1)
        {
            std::vector<uint8_t> unpacked(parts.raw ? parts.raw : 1);
            uLongf got = uLongf(unpacked.size());
            if (uncompress(unpacked.data(), &got, payload.data(), uLong(payload.size())) != Z_OK)
            { parts = {}; Log(std::string("gate <- packet ") + head + ", zlib failed"); return; }
            unpacked.resize(got);
            payload = std::move(unpacked);
        }
        parts = {};
        const uint8_t* q = payload.data();
        Value message;
        if (!Read(q, q + payload.size(), message))
        { Log(std::string("gate <- packet ") + head + ", not msgpack"); return; }
        if (!answer) { Log(std::string("gate -> (server) ") + Show(message)); return; }
        Log(std::string("gate <- [") + head + "] " + Show(message));
        if (!c.remote) Answer(c, message);
    }

    // Split a byte stream into whole packets (24-byte header + body) for Take.
    void Packets(Connection& c, std::vector<uint8_t>& stream, bool answer)
    {
        while (stream.size() >= 24)
        {
            const uint32_t bodyLength = ((stream[2] ^ kXor[2]) << 8) | (stream[3] ^ kXor[3]);
            if (stream.size() < 24 + bodyLength) break;
            std::vector<uint8_t> packet(stream.begin(), stream.begin() + 24 + bodyLength);
            stream.erase(stream.begin(), stream.begin() + 24 + bodyLength);
            Take(c, std::move(packet), answer);
        }
    }

    // ---- the shared server (PES18_ONLINE_SERVER = "host" or "host:port") -----
    // The title's bytes go there unchanged and its answers come back unchanged;
    // the packets are still decoded here for the log. Without the setting, or if
    // the server can't be reached, the app answers by itself as before.
    int ConnectRemote()
    {
        const char* setting = std::getenv("PES18_ONLINE_SERVER");
        if (!setting || !*setting) return -1;
        std::string host = setting, port = "27000";
        if (const size_t colon = host.rfind(':'); colon != std::string::npos && host.find(':') == colon)
        { port = host.substr(colon + 1); host.resize(colon); }
        addrinfo hints{}, *found = nullptr;
        hints.ai_family = AF_UNSPEC;
        hints.ai_socktype = SOCK_STREAM;
        if (getaddrinfo(host.c_str(), port.c_str(), &hints, &found) != 0 || !found)
        { Log("gate: can't find the server " + host); return -1; }
        int fd = -1;
        for (addrinfo* a = found; a && fd < 0; a = a->ai_next)
        {
            fd = ::socket(a->ai_family, a->ai_socktype, a->ai_protocol);
            if (fd < 0) continue;
            timeval tv{ 5, 0 };
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
            int one = 1;
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
#ifdef SO_NOSIGPIPE
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
            if (::connect(fd, a->ai_addr, a->ai_addrlen) != 0) { ::close(fd); fd = -1; }
        }
        freeaddrinfo(found);
        if (fd < 0) { Log("gate: can't reach the server " + host + ":" + port); return -1; }
        fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
        Log("gate: connected to the server " + host + ":" + port);
        return fd;
    }

    // Move whatever the server has sent into the title's queue.
    void PullRemote(Connection& c)
    {
        if (!c.remote) return;
        const std::vector<uint8_t> bytes = c.remote->Take();
        if (bytes.empty()) return;
        c.out.insert(c.out.end(), bytes.begin(), bytes.end());
        c.fromServer.insert(c.fromServer.end(), bytes.begin(), bytes.end());
        Packets(c, c.fromServer, false);
    }
}

void gate::SetKey(const uint8_t* key, uint32_t length)
{
    if (!length || length > 56) return;
    std::lock_guard g(g_lock);
    std::vector<uint8_t> k(key, key + length);
    if (k == g_key && g_blowfish.ready) return;
    g_key = k;
    g_blowfish.SetKey(k.data(), k.size());
}

void gate::Connected(uint32_t socket)
{
    std::lock_guard g(g_lock);
    Connection c;
    if (const int fd = ConnectRemote(); fd >= 0)
        c.remote = gate::ServerLink::Start(fd, ConnectRemote, [](const char* line) { Log(line); });
    g_connections[socket] = std::move(c);
}

void gate::Closed(uint32_t socket)
{
    std::lock_guard g(g_lock);
    auto it = g_connections.find(socket);
    if (it == g_connections.end()) return;
    if (it->second.remote) it->second.remote->Close();
    g_connections.erase(it);
}

void gate::Sent(uint32_t socket, const uint8_t* data, uint32_t length)
{
    std::lock_guard g(g_lock);
    auto it = g_connections.find(socket);
    if (it == g_connections.end()) return;
    Connection& c = it->second;
    if (c.remote) c.remote->Send(data, length);
    c.in.insert(c.in.end(), data, data + length);
    Packets(c, c.in, true);
}

bool gate::Readable(uint32_t socket)
{
    std::lock_guard g(g_lock);
    auto it = g_connections.find(socket);
    if (it == g_connections.end()) return false;
    PullRemote(it->second);
    // A closed connection reads as ready too: its recv then says so.
    return !it->second.out.empty() || (it->second.remote && it->second.remote->Ended());
}

int gate::Receive(uint32_t socket, uint8_t* out, uint32_t max)
{
    std::lock_guard g(g_lock);
    auto it = g_connections.find(socket);
    if (it == g_connections.end()) return -1;
    // Asked before the last bytes are taken, so that none is lost behind the end.
    const bool ended = it->second.remote && it->second.remote->Ended();
    PullRemote(it->second);
    // 0 is "the server closed the connection": the title gives up and signs in again. It
    // used to hear nothing and wait for its own timeout (a server restart while playing).
    if (it->second.out.empty()) return ended ? 0 : -1;
    auto& q = it->second.out;
    const uint32_t n = std::min<uint32_t>(max, uint32_t(q.size()));
    std::memcpy(out, q.data(), n);
    q.erase(q.begin(), q.begin() + n);
    return int(n);
}
