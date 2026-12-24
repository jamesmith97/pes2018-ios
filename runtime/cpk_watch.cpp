// See cpk_watch.h.
#include "cpk_watch.h"
#include "env.h"
#include "log.h"

#include <algorithm>
#include <cctype>
#include <cstring>
#include <fstream>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <vector>

namespace fs = std::filesystem;

namespace
{
    // Entries skipped in every build, "archive:path" or "path" -- filled in once
    // a hang is traced to one file of a known pack.
    const char* const kBuiltInSkips[] = { nullptr };

    std::string Lower(std::string s)
    {
        for (auto& c : s) c = char(std::tolower(uint8_t(c)));
        return s;
    }

    uint16_t Be16(const uint8_t* p) { return uint16_t(p[0] << 8 | p[1]); }
    uint32_t Be32(const uint8_t* p) { return uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | p[3]; }
    uint64_t Be64(const uint8_t* p) { return uint64_t(Be32(p)) << 32 | Be32(p + 4); }
    uint64_t Le64(const uint8_t* p) { uint64_t v = 0; for (int i = 7; i >= 0; i--) v = v << 8 | p[i]; return v; }

    // An @UTF table, decrypted if CRI's XOR mask hid it. `raw` is where it sits
    // in the caller's buffer, so a change can be written back.
    struct Utf
    {
        std::vector<uint8_t> plain;
        uint8_t* raw = nullptr;
        bool masked = false;

        struct Cell { uint8_t type = 0xff; uint64_t number = 0; uint32_t stringAt = 0; bool present = false; };
        std::vector<std::string> names;
        std::vector<std::vector<Cell>> rows;
        uint32_t strings = 0;

        bool Load(uint8_t* p, size_t avail)
        {
            if (avail < 32) return false;
            raw = p;
            plain.assign(p, p + std::min<size_t>(avail, 8));
            masked = std::memcmp(p, "@UTF", 4) != 0;
            auto unmask = [&](size_t n)
            {
                plain.assign(p, p + n);
                if (!masked) return;
                uint32_t m = 0x0000655f;
                for (size_t i = 0; i < n; i++) { plain[i] ^= uint8_t(m); m *= 0x00004115; }
            };
            unmask(8);
            if (std::memcmp(plain.data(), "@UTF", 4) != 0) return false;
            const size_t total = size_t(Be32(plain.data() + 4)) + 8;
            if (total > avail || total < 32) return false;
            unmask(total);
            const uint8_t* b = plain.data();
            const uint32_t rowsAt = Be16(b + 10) + 8u;
            strings = Be32(b + 12) + 8u;
            const uint16_t columns = Be16(b + 24);
            const uint16_t rowLength = Be16(b + 26);
            const uint32_t rowCount = Be32(b + 28);
            if (strings >= total || rowsAt > total || size_t(rowsAt) + size_t(rowLength) * rowCount > total) return false;

            static const int kSize[16] = { 1, 1, 2, 2, 4, 4, 8, 8, 4, 8, 4, 8, -1, -1, -1, -1 };
            struct Column { uint8_t flags; Cell constant; };
            std::vector<Column> cols;
            size_t at = 32;
            auto readCell = [&](uint8_t type, size_t& pos, Cell& cell) -> bool
            {
                const int n = kSize[type & 15];
                if (n < 0 || pos + n > total) return false;
                cell.type = type & 15; cell.present = true;
                if (cell.type == 0xA) cell.stringAt = Be32(b + pos);
                else if (cell.type == 0xB) cell.number = Be32(b + pos);
                else if (n == 1) cell.number = b[pos];
                else if (n == 2) cell.number = Be16(b + pos);
                else if (n == 4) cell.number = Be32(b + pos);
                else cell.number = Be64(b + pos);
                pos += size_t(n);
                return true;
            };
            for (uint16_t c = 0; c < columns; c++)
            {
                if (at + 5 > total) return false;
                Column col{ b[at], {} };
                const uint32_t name = Be32(b + at + 1);
                at += 5;
                names.push_back(StringAt(name));
                const uint8_t storage = col.flags & 0xf0;
                if (storage == 0x30 || storage == 0x70)
                    if (!readCell(col.flags, at, col.constant)) return false;
                cols.push_back(col);
            }
            for (uint32_t r = 0; r < rowCount; r++)
            {
                size_t pos = rowsAt + size_t(r) * rowLength;
                std::vector<Cell> row(cols.size());
                for (size_t c = 0; c < cols.size(); c++)
                {
                    const uint8_t storage = cols[c].flags & 0xf0;
                    if (storage == 0x50) { if (!readCell(cols[c].flags, pos, row[c])) return false; }
                    else if (storage == 0x30 || storage == 0x70) row[c] = cols[c].constant;
                }
                rows.push_back(std::move(row));
            }
            return true;
        }

        std::string StringAt(uint32_t offset) const
        {
            const size_t at = size_t(strings) + offset;
            if (at >= plain.size()) return {};
            const char* s = reinterpret_cast<const char*>(plain.data() + at);
            return std::string(s, strnlen(s, plain.size() - at));
        }
        int Column(const char* name) const
        {
            for (size_t i = 0; i < names.size(); i++) if (names[i] == name) return int(i);
            return -1;
        }
        uint64_t Number(uint32_t row, const char* name, uint64_t otherwise = 0) const
        {
            const int c = Column(name);
            return (c < 0 || !rows[row][c].present) ? otherwise : rows[row][c].number;
        }
        std::string Text(uint32_t row, const char* name) const
        {
            const int c = Column(name);
            return (c < 0 || rows[row][c].type != 0xA) ? std::string() : StringAt(rows[row][c].stringAt);
        }
        // Rewrites one byte of the plain table in the caller's buffer, through the mask.
        void Poke(size_t at, uint8_t value)
        {
            raw[at] ^= uint8_t(plain[at] ^ value);
            plain[at] = value;
        }
    };

    uint32_t Le32(const uint8_t* p) { return uint32_t(p[3]) << 24 | uint32_t(p[2]) << 16 | uint32_t(p[1]) << 8 | p[0]; }
    void Swap32(uint8_t* p) { std::swap(p[0], p[3]); std::swap(p[1], p[2]); }

    // Two stadium tables that the 26/27 pack's first archive carries as the PC wrote them.
    // Its last archive has them in the title's byte order and wins when the whole pack is
    // there; with only a part installed the title took the PC ones, read a count of 15 as
    // 251 million, and filled the memory (831FE238) until it crashed or hung at the start.
    // Returns whether `data`, the whole of the entry, was turned round.
    bool FixPcTable(const std::string& name, uint8_t* data, size_t size)
    {
        if (name == "common/etc/data_st_list.bin")
        {
            // A count, then that many stadium ids.
            if (size < 8 || size % 4 || Be32(data) == Le32(data)) return false;
            if (Le32(data) > size / 4 - 1) return false;
            if (Be32(data) <= size / 4 - 1) return false;
            for (size_t at = 0; at < size; at += 4) Swap32(data + at);
            return true;
        }
        if (name == "common/etc/stadiumeditparam.bin")
        {
            // 12-byte records: a stadium id, then single bytes that are the same on both.
            if (!size || size % 12) return false;
            for (size_t at = 0; at < size; at += 12)
                if (Le32(data + at) > 0xFFFF || (Le32(data + at) && Be32(data + at) <= 0xFFFF)) return false;
            for (size_t at = 0; at < size; at += 12) Swap32(data + at);
            return true;
        }
        return false;
    }

    struct Entry { uint64_t offset, size; std::string name; bool logged = false; };
    struct Archive
    {
        uint64_t tocOffset = 0, tocSize = 0, contentOffset = 0;
        bool hasHeader = false, hasToc = false;
        std::vector<Entry> entries; // sorted by offset
    };

    std::mutex g_lock;
    std::map<std::string, Archive> g_archives;

    bool InMods(const fs::path& path)
    {
        for (const auto& part : path.parent_path()) if (Lower(part.string()) == "mods") return true;
        if (const char* dir = env::Text("PES17_MOD_DIR"))
        {
            const std::string p = path.string(), d = dir;
            if (!d.empty() && p.compare(0, d.size(), d) == 0) return true;
        }
        return false;
    }

    std::vector<std::string> SkipList(const fs::path& path)
    {
        const std::string archive = path.filename().string();
        std::vector<std::string> lines;
        for (const char* const* s = kBuiltInSkips; *s; s++) lines.push_back(*s);
        // skip.txt in the Mods folder, and in the archive's own folder when a
        // pack sits in a subfolder of Mods (the player drops it next to the pack).
        // Any skip*.txt counts: a download saved twice becomes "skip (1).txt".
        std::vector<fs::path> dirs;
        if (const char* d = env::Text("PES17_MOD_DIR")) dirs.push_back(fs::path(d));
        if (dirs.empty() || path.parent_path().lexically_normal() != dirs[0].lexically_normal())
            dirs.push_back(path.parent_path());
        std::vector<fs::path> files;
        for (auto& dir : dirs)
        {
            std::error_code ec;
            for (fs::directory_iterator it(dir, ec), end; !ec && it != end; it.increment(ec))
            {
                const std::string name = Lower(it->path().filename().string());
                if (name.rfind("skip", 0) == 0 && name.size() >= 8 && name.compare(name.size() - 4, 4, ".txt") == 0
                    && it->is_regular_file(ec))
                    files.push_back(it->path());
            }
        }
        for (auto& file : files)
        {
            std::ifstream in(file);
            std::string line;
            int n = 0;
            while (std::getline(in, line)) { lines.push_back(line); n++; }
            LOGI("cpk: %s: read %d line(s) of %s", archive.c_str(), n, file.string().c_str());
        }
        std::vector<std::string> out;
        const std::string me = Lower(archive);
        for (auto line : lines)
        {
            while (!line.empty() && std::isspace(uint8_t(line.back()))) line.pop_back();
            size_t start = 0;
            while (start < line.size() && std::isspace(uint8_t(line[start]))) start++;
            line = Lower(line.substr(start));
            if (line.size() >= 3 && uint8_t(line[0]) == 0xef) line = line.substr(3); // BOM
            if (line.empty() || line[0] == '#') continue;
            std::replace(line.begin(), line.end(), '\\', '/');
            const size_t colon = line.find(".cpk:");
            if (colon != std::string::npos)
            {
                std::string which = line.substr(0, colon + 4);
                if (which.rfind("top ", 0) == 0) which = which.substr(4);
                std::string mine = me.rfind("top ", 0) == 0 ? me.substr(4) : me;
                if (which != mine) continue;
                line = line.substr(colon + 5);
            }
            if (!line.empty() && line[0] == '/') line = line.substr(1);
            if (!line.empty()) out.push_back(line);
        }
        return out;
    }

    bool Matches(const std::string& pattern, const std::string& name)
    {
        if (!pattern.empty() && pattern.back() == '*')
            return name.compare(0, pattern.size() - 1, pattern, 0, pattern.size() - 1) == 0;
        return pattern == name;
    }

    void ParseToc(const fs::path& path, Archive& a, uint8_t* toc, size_t avail)
    {
        const std::string archive = path.filename().string();
        if (avail < 16 || std::memcmp(toc, "TOC ", 4) != 0) return;
        Utf t;
        if (!t.Load(toc + 16, avail - 16)) { LOGW("cpk: %s: TOC not readable", archive.c_str()); return; }
        const std::vector<std::string> skips = SkipList(path);
        const uint64_t base = std::min(a.tocOffset, a.contentOffset ? a.contentOffset : a.tocOffset);
        const int fileColumn = t.Column("FileName");
        std::map<uint32_t, int> shared;
        if (fileColumn >= 0)
            for (auto& row : t.rows) shared[row[fileColumn].stringAt]++;
        a.entries.clear();
        int skipped = 0;
        for (uint32_t r = 0; r < t.rows.size(); r++)
        {
            std::string dirName = t.Text(r, "DirName"), fileName = t.Text(r, "FileName");
            std::string name = dirName.empty() ? fileName : dirName + "/" + fileName;
            uint64_t length = t.Number(r, "FileSize");
            // Some packs have their columns' names scrambled; the order is always CRI's own:
            // directory, name, size in the archive.
            const auto& row = t.rows[r];
            if (fileColumn < 0 && row.size() >= 3 && row[0].type == 0xA && row[1].type == 0xA && row[2].type != 0xA)
            {
                dirName = t.StringAt(row[0].stringAt);
                name = t.StringAt(row[1].stringAt);
                if (!name.empty() && !dirName.empty()) name = dirName + "/" + name;
                length = row[2].number;
            }
            if (name.empty()) name = "#" + std::to_string(t.Number(r, "ID", r));
            a.entries.push_back({ base + t.Number(r, "FileOffset"), length, name });
            if (fileColumn < 0 || fileName.empty() || t.rows[r][fileColumn].type != 0xA) continue;
            const std::string lower = Lower(name);
            for (auto& pattern : skips)
            {
                if (!Matches(pattern, lower)) continue;
                const size_t at = size_t(t.strings) + t.rows[r][fileColumn].stringAt;
                t.Poke(at, uint8_t(fileName[0] == '~' ? '^' : '~'));
                skipped++;
                LOGI("cpk: %s: skipping %s (%llu bytes)%s -- the game takes it from the next pack or the disc",
                     archive.c_str(), name.c_str(), (unsigned long long)t.Number(r, "FileSize"),
                     shared[t.rows[r][fileColumn].stringAt] > 1 ? " [name shared with other entries]" : "");
                break;
            }
        }
        std::sort(a.entries.begin(), a.entries.end(), [](const Entry& x, const Entry& y) { return x.offset < y.offset; });
        a.hasToc = true;
        LOGI("cpk: %s: %zu entries%s, %d skipped", archive.c_str(), a.entries.size(), t.masked ? " (masked TOC)" : "", skipped);
    }
}

namespace cpk_watch
{
    std::vector<std::string> NamesIn(const fs::path& archive, const std::string& folder)
    {
        std::vector<std::string> out;
        std::ifstream file(archive, std::ios::binary);
        auto read = [&](uint64_t at, size_t size)
        {
            std::vector<uint8_t> bytes(size);
            file.clear();
            file.seekg(std::streamoff(at));
            file.read(reinterpret_cast<char*>(bytes.data()), std::streamsize(size));
            bytes.resize(size_t(std::max<std::streamsize>(file.gcount(), 0)));
            return bytes;
        };
        std::vector<uint8_t> head = read(0, 0x1000);
        Utf h, t;
        if (head.size() < 64 || std::memcmp(head.data(), "CPK ", 4) != 0) return out;
        if (!h.Load(head.data() + 16, std::min<uint64_t>(head.size() - 16, Le64(head.data() + 8))) || h.rows.empty()) return out;
        const uint64_t at = h.Number(0, "TocOffset"), size = h.Number(0, "TocSize");
        if (!at || size < 64 || size > (64u << 20)) return out;
        std::vector<uint8_t> toc = read(at, size_t(size));
        // Some packs have other bytes in place of "TOC "; the title doesn't mind either.
        if (toc.size() < 64 || !t.Load(toc.data() + 16, toc.size() - 16)) return out;
        for (uint32_t r = 0; r < t.rows.size(); r++)
            if (t.Text(r, "DirName") == folder) out.push_back(t.Text(r, "FileName"));
        return out;
    }

    void OnRead(const fs::path& path, long long position, uint8_t* data, size_t size)
    {
        if (!data || !size || position < 0) return;
        std::string ext = Lower(path.extension().string());
        if (ext != ".cpk" || !InMods(path)) return;
        const std::string archive = path.filename().string();
        std::lock_guard g(g_lock);
        Archive& a = g_archives[path.string()];
        const uint64_t from = uint64_t(position), to = from + size;

        if (from == 0 && size >= 32 && std::memcmp(data, "CPK ", 4) == 0)
        {
            Utf h;
            const size_t utfSize = size_t(Le64(data + 8));
            if (h.Load(data + 16, std::min(size - 16, utfSize ? utfSize : size - 16)) && !h.rows.empty())
            {
                a = Archive{};
                a.tocOffset = h.Number(0, "TocOffset");
                a.tocSize = h.Number(0, "TocSize");
                a.contentOffset = h.Number(0, "ContentOffset");
                a.hasHeader = true;
                LOGI("cpk: %s: TOC at %llu (%llu bytes), content at %llu", archive.c_str(),
                     (unsigned long long)a.tocOffset, (unsigned long long)a.tocSize, (unsigned long long)a.contentOffset);
            }
        }
        if (a.hasHeader && a.tocOffset && from <= a.tocOffset && a.tocOffset + 16 < to)
        {
            ParseToc(path, a, data + (a.tocOffset - from), size_t(to - a.tocOffset));
            return;
        }
        if (!a.hasToc) return;
        // Every entry this read touches, named the first time it is read.
        auto it = std::upper_bound(a.entries.begin(), a.entries.end(), from,
                                   [](uint64_t v, const Entry& e) { return v < e.offset; });
        if (it != a.entries.begin()) --it;
        for (; it != a.entries.end() && it->offset < to; ++it)
        {
            if (it->offset + std::max<uint64_t>(it->size, 1) <= from) continue;
            if (it->size && it->offset >= from && it->offset + it->size <= to &&
                FixPcTable(Lower(it->name), data + (it->offset - from), size_t(it->size)))
                LOGI("cpk: %s: %s is the PC version's; its byte order was turned round", archive.c_str(), it->name.c_str());
            if (it->logged) continue;
            it->logged = true;
            LOGI("cpk: %s -> %s (%llu bytes at %llu)", archive.c_str(), it->name.c_str(),
                 (unsigned long long)it->size, (unsigned long long)it->offset);
        }
    }
}
