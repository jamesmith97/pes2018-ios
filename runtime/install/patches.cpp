// Patches dropped into an inbox folder after the app is built (patches.h).
//
// The one format worth explaining is the console's content package (STFS),
// because an edit save -- the "option file" with the player names, team names
// and kits -- comes as one: a CON package, signed by the console it was made
// on. launcher/package.cpp reads the read-only kind a title update is (LIVE,
// PIRS); a CON differs in where its blocks are. Every hash table is kept twice
// (the console writes one copy while the other stays valid), so each level of
// tables takes two blocks where a read-only package's takes one, and which copy
// is the current one for a block is whichever holds that block's SHA-1. The
// layout follows Xenia's StfsContainerDevice (BlockToOffsetSTFS).
#include "patches.h"
#include "../log.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <fstream>
#include <iterator>
#include <set>
#include <vector>
#if !defined(_WIN32)
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

#ifdef PES17_IOS
#include <zlib.h>   // the iOS SDK ships zlib; used to unzip dropped .zip patches
#endif

namespace fs = std::filesystem;

namespace
{
    // ---- SHA-1, for telling the live hash-table copy from the stale one -------
    std::array<uint8_t, 20> Sha1(const uint8_t* data, size_t size)
    {
        uint32_t h[5] = { 0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0 };
        auto rol = [](uint32_t v, int n) { return (v << n) | (v >> (32 - n)); };
        std::vector<uint8_t> m(data, data + size);
        m.push_back(0x80);
        while (m.size() % 64 != 56) m.push_back(0);
        const uint64_t bits = uint64_t(size) * 8;
        for (int i = 7; i >= 0; i--) m.push_back(uint8_t(bits >> (i * 8)));
        for (size_t chunk = 0; chunk < m.size(); chunk += 64)
        {
            uint32_t w[80];
            for (int i = 0; i < 16; i++)
                w[i] = uint32_t(m[chunk + i * 4]) << 24 | uint32_t(m[chunk + i * 4 + 1]) << 16 |
                       uint32_t(m[chunk + i * 4 + 2]) << 8 | m[chunk + i * 4 + 3];
            for (int i = 16; i < 80; i++) w[i] = rol(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
            uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
            for (int i = 0; i < 80; i++)
            {
                uint32_t f, k;
                if (i < 20)      { f = (b & c) | (~b & d);          k = 0x5A827999; }
                else if (i < 40) { f = b ^ c ^ d;                   k = 0x6ED9EBA1; }
                else if (i < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC; }
                else             { f = b ^ c ^ d;                   k = 0xCA62C1D6; }
                const uint32_t t = rol(a, 5) + f + e + k + w[i];
                e = d; d = c; c = rol(b, 30); b = a; a = t;
            }
            h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e;
        }
        std::array<uint8_t, 20> out{};
        for (int i = 0; i < 5; i++)
            for (int j = 0; j < 4; j++) out[i * 4 + j] = uint8_t(h[i] >> (24 - j * 8));
        return out;
    }

    constexpr uint64_t kBlock = 0x1000;
    constexpr uint64_t kPerTable = 0xAA;    // blocks one hash table covers

    // The bytes of a package: a vector's, or a mapped file's (a 1.9 GB faces
    // pack is mapped, not read, so it never has to fit in memory).
    struct Bytes
    {
        const uint8_t* p = nullptr;
        size_t n = 0;
        uint8_t operator[](size_t i) const { return p[i]; }
        size_t size() const { return n; }
        const uint8_t* data() const { return p; }
        const uint8_t* begin() const { return p; }
    };

    struct Stfs
    {
        Bytes d;
        uint64_t headerBase = 0;            // the header, rounded up to a block
        uint32_t shift = 0;                 // 0: tables once (read-only); 1: twice (CON)

        uint32_t Be32(size_t at) const { return uint32_t(d[at]) << 24 | uint32_t(d[at + 1]) << 16 | uint32_t(d[at + 2]) << 8 | d[at + 3]; }
        uint32_t Be24(size_t at) const { return uint32_t(d[at]) << 16 | uint32_t(d[at + 1]) << 8 | d[at + 2]; }
        uint32_t Le24(size_t at) const { return uint32_t(d[at]) | uint32_t(d[at + 1]) << 8 | uint32_t(d[at + 2]) << 16; }

        // Where data block `index` is: every hash table before it, at every level,
        // sits in front of it (Xenia's BlockToOffsetSTFS).
        uint64_t Offset(uint32_t index) const
        {
            uint64_t block = index;
            uint64_t base = kPerTable;
            for (int level = 0; level < 3; level++)
            {
                block += ((uint64_t(index) + base) / base) << shift;
                if (index < base) break;
                base *= kPerTable;
            }
            return headerBase + block * kBlock;
        }

        bool Have(uint64_t at, uint64_t size) const { return at + size <= d.size(); }

        // The block after `index` in its file. The level-0 table (each copy of
        // it) is the block or two right before its group's first data block;
        // the copy whose entry holds this block's hash is the live one.
        uint32_t Next(uint32_t index) const
        {
            const uint64_t first = Offset(uint32_t(index - index % kPerTable));
            const uint64_t copies = uint64_t(1) << shift;
            const uint64_t data = Offset(index);
            std::array<uint8_t, 20> hash{};
            const bool hashed = Have(data, kBlock);
            if (hashed) hash = Sha1(d.data() + data, kBlock);
            uint32_t fallback = index + 1;
            bool haveFallback = false;
            for (uint64_t copy = 0; copy < copies; copy++)
            {
                const uint64_t entry = first - (copies - copy) * kBlock + (index % kPerTable) * 0x18;
                if (!Have(entry, 0x18)) continue;
                const uint32_t next = Be24(entry + 0x15);
                if (hashed && std::memcmp(d.data() + entry, hash.data(), 20) == 0) return next;
                if (!haveFallback) { fallback = next; haveFallback = true; }
            }
            return fallback;
        }

        // `padded`, when given, lets a package that ends early be read anyway: each
        // block past the end of the file is read as zeros and counted there.
        bool Read(uint32_t start, uint32_t blocks, bool consecutive, std::vector<uint8_t>& out,
                  uint32_t* padded = nullptr) const
        {
            out.clear();
            out.reserve(size_t(blocks) * kBlock);
            uint32_t block = start;
            for (uint32_t i = 0; i < blocks; i++)
            {
                const uint64_t at = Offset(block);
                if (!Have(at, kBlock) && padded)
                {
                    const size_t have = at < d.size() ? size_t(d.size() - at) : 0;
                    out.insert(out.end(), d.begin() + (have ? at : 0), d.begin() + (have ? at + have : 0));
                    out.insert(out.end(), size_t(kBlock - have), uint8_t(0));
                    ++*padded;
                    if (i + 1 < blocks) block = consecutive ? block + 1 : Next(block);
                    continue;
                }
                if (!Have(at, kBlock)) return false;
                out.insert(out.end(), d.begin() + at, d.begin() + at + kBlock);
                if (i + 1 < blocks) block = consecutive ? block + 1 : Next(block);
            }
            return true;
        }
    };

    std::string SafeName(const std::string& in)
    {
        // The rules kernel/content.cpp gives a package's folder, so the game
        // finds it under the same name.
        std::string out;
        for (char c : in)
            out += (std::isalnum(uint8_t(c)) || c == '_' || c == '-') ? c : '_';
        if (out.size() > 41) out.resize(41);
        return out;
    }

    std::string Narrow(const std::u16string& text)
    {
        std::string out;
        for (char16_t c : text) out += (c >= 0x20 && c < 0x7F) ? char(c) : '?';
        return out;
    }

    bool ReadFile(const fs::path& path, std::vector<uint8_t>& bytes)
    {
        std::ifstream in(path, std::ios::binary);
        if (!in) return false;
        in.seekg(0, std::ios::end);
        bytes.resize(size_t(in.tellg()));
        in.seekg(0);
        return bool(in.read(reinterpret_cast<char*>(bytes.data()), std::streamsize(bytes.size())));
    }

    // A .zip the player dropped (by extension or by the local-file signature).
    bool LooksLikeZip(const fs::path& path)
    {
        std::string ext = path.extension().string();
        for (char& c : ext) c = char(std::tolower(uint8_t(c)));
        if (ext == ".zip") return true;
        char magic[4] = {};
        std::ifstream in(path, std::ios::binary);
        return in.read(magic, 4) && std::memcmp(magic, "PK\x03\x04", 4) == 0;
    }

#ifdef PES17_IOS
    uint16_t Le16(const uint8_t* p) { return uint16_t(p[0]) | uint16_t(p[1]) << 8; }
    uint32_t Le32(const uint8_t* p) { return uint32_t(p[0]) | uint32_t(p[1]) << 8 | uint32_t(p[2]) << 16 | uint32_t(p[3]) << 24; }

    bool InflateRaw(const uint8_t* in, size_t inSize, std::vector<uint8_t>& out, size_t expected)
    {
        out.assign(expected, 0);
        if (!expected) return true;
        z_stream s{};
        if (inflateInit2(&s, -MAX_WBITS) != Z_OK) return false;
        s.next_in = const_cast<Bytef*>(in);
        s.avail_in = uInt(inSize);
        s.next_out = out.data();
        s.avail_out = uInt(expected);
        const int r = inflate(&s, Z_FINISH);
        inflateEnd(&s);
        return (r == Z_STREAM_END || r == Z_OK) && s.total_out == expected;
    }

    // Unzip into destDir, keeping each entry's path. STORE and DEFLATE only; a
    // zip64 entry (size 0xFFFFFFFF) or another method is skipped with a note.
    bool ExtractZip(const fs::path& zipPath, const fs::path& destDir, std::string& report)
    {
        std::vector<uint8_t> z;
        if (!ReadFile(zipPath, z) || z.size() < 22) { report += "  could not read the zip\n"; return false; }
        // End-of-central-directory record: scan back for PK\x05\x06.
        size_t eocd = SIZE_MAX;
        for (size_t i = z.size() - 22 + 1; i-- > 0; )
        {
            if (z[i] == 0x50 && z[i + 1] == 0x4B && z[i + 2] == 0x05 && z[i + 3] == 0x06) { eocd = i; break; }
            if (z.size() - i > size_t(0xFFFF) + 22) break;
        }
        if (eocd == SIZE_MAX) { report += "  not a valid zip (no directory)\n"; return false; }
        const uint16_t count = Le16(&z[eocd + 10]);
        uint32_t cd = Le32(&z[eocd + 16]);
        std::error_code ec;
        int wrote = 0;
        for (uint16_t i = 0; i < count && size_t(cd) + 46 <= z.size(); i++)
        {
            if (Le32(&z[cd]) != 0x02014b50) break;
            const uint16_t method     = Le16(&z[cd + 10]);
            const uint32_t compSize   = Le32(&z[cd + 20]);
            const uint32_t uncompSize = Le32(&z[cd + 24]);
            const uint16_t nameLen    = Le16(&z[cd + 28]);
            const uint16_t extraLen   = Le16(&z[cd + 30]);
            const uint16_t commentLen = Le16(&z[cd + 32]);
            const uint32_t localOff   = Le32(&z[cd + 42]);
            std::string name(reinterpret_cast<const char*>(&z[cd + 46]), std::min<size_t>(nameLen, z.size() - cd - 46));
            cd += 46u + nameLen + extraLen + commentLen;
            if (name.empty() || name.back() == '/') continue;              // a directory entry
            for (char& c : name) if (c == '\\') c = '/';
            if (name.find("..") != std::string::npos || name.front() == '/') continue;  // unsafe path
            if (compSize == 0xFFFFFFFFu || uncompSize == 0xFFFFFFFFu) { report += "  " + name + ": zip64 not supported\n"; continue; }
            if (size_t(localOff) + 30 > z.size() || Le32(&z[localOff]) != 0x04034b50) continue;
            const uint16_t lNameLen  = Le16(&z[localOff + 26]);
            const uint16_t lExtraLen = Le16(&z[localOff + 28]);
            const size_t dataAt = size_t(localOff) + 30 + lNameLen + lExtraLen;
            if (dataAt + compSize > z.size()) continue;
            std::vector<uint8_t> data;
            if (method == 0) data.assign(z.begin() + dataAt, z.begin() + dataAt + compSize);
            else if (method == 8) { if (!InflateRaw(&z[dataAt], compSize, data, uncompSize)) { report += "  could not unpack " + name + "\n"; continue; } }
            else { report += "  " + name + ": unsupported compression\n"; continue; }
            const fs::path out = destDir / fs::path(name);
            fs::create_directories(out.parent_path(), ec);
            std::ofstream o(out, std::ios::binary);
            o.write(reinterpret_cast<const char*>(data.data()), std::streamsize(data.size()));
            wrote++;
        }
        if (!wrote) { report += "  the zip had nothing to extract\n"; return false; }
        return true;
    }
#endif  // PES17_IOS

    bool LooksLikePackage(const fs::path& path)
    {
        char magic[4] = {};
        std::ifstream in(path, std::ios::binary);
        if (!in.read(magic, 4)) return false;
        return std::memcmp(magic, "CON ", 4) == 0 || std::memcmp(magic, "LIVE", 4) == 0 ||
               std::memcmp(magic, "PIRS", 4) == 0;
    }

    // Moving is a rename inside Documents, so a 2 GB .cpk costs nothing; across
    // volumes it falls back to copying.
    bool MoveInto(const fs::path& from, const fs::path& to, std::string& error)
    {
        std::error_code ec;
        fs::create_directories(to.parent_path(), ec);
        if (fs::exists(to, ec)) fs::remove_all(to, ec);
        fs::rename(from, to, ec);
        if (!ec) return true;
        ec.clear();
        fs::copy(from, to, fs::copy_options::recursive | fs::copy_options::overwrite_existing, ec);
        if (ec) { error = ec.message(); return false; }
        fs::remove_all(from, ec);
        return true;
    }

    bool UnpackPackage(const fs::path& file, const fs::path& saves, const fs::path& mods,
                       std::string& report, bool& intoMods);

    std::string SaveName(const fs::path& path);
    bool InstallSaveFile(const fs::path& file, const fs::path& saves, const std::string& name,
                         const std::string& inner, std::string& report);

    // A folder's files into game/mods, keeping their paths; existing ones are replaced.
    // A file that is itself an Xbox content package (CON/LIVE/PIRS) is unpacked, not
    // copied raw: Xbox 360 patches ship DpFileList.bin and some .cpk inside CON
    // containers, and the game must read the files that are *inside* them, not the
    // container (reading a CON as a flat DpFileList.bin yields garbage names).
    int MergeFolder(const fs::path& from, const fs::path& mods, const fs::path& saves, std::string& report)
    {
        int moved = 0;
        std::error_code ec;
        std::vector<fs::path> files;
        for (auto it = fs::recursive_directory_iterator(from, ec); !ec && it != fs::recursive_directory_iterator(); it.increment(ec))
            if (it->is_regular_file(ec) && it->path().filename().string()[0] != '.') files.push_back(it->path());
        for (const fs::path& file : files)
        {
            const fs::path relative = fs::relative(file, from, ec);
            std::string error;
            // An option file (EDIT00000000), already taken out of its package, or a
            // folder named after the save holding it: a save, not a mod.
            const std::string asSave = SaveName(file);
            const std::string inSave = SaveName(file.parent_path());
            if (!LooksLikePackage(file) && (!asSave.empty() || !inSave.empty()))
            {
                const bool named = !asSave.empty();
                if (InstallSaveFile(file, saves, named ? asSave : inSave,
                                    named ? "data.bin" : file.filename().string(), report))
                {
                    moved++;
                    continue;
                }
            }
            if (LooksLikePackage(file))
            {
                // Unpack into the same subfolder this file sits in, so the extracted
                // DpFileList.bin / archives land beside the folder's other files.
                const fs::path dest = mods / relative.parent_path();
                bool intoMods = false;
                report += "  " + relative.generic_string() + " is an Xbox package; unpacking\n";
                if (UnpackPackage(file, saves, dest, report, intoMods)) { moved++; continue; }
                report += "  (could not unpack; copying it as-is)\n";
            }
            if (MoveInto(file, mods / relative, error))
            {
                report += "  mods/" + relative.generic_string() + "\n";
                moved++;
            }
            else report += "  could not move " + relative.generic_string() + ": " + error + "\n";
        }
        return moved;
    }

    // Files that belong beside the disc's archives, not in a save: a .cpk, and
    // the list of extra archives (DpFileList.bin, read from GAME:\). Xbox 360
    // patches ship both inside CON packages made for a modded console's USB
    // stick; the game here reads them from game/mods/.
    bool BelongsInMods(const std::string& path)
    {
        std::string lower = path;
        for (char& c : lower) c = char(std::tolower(uint8_t(c)));
        const std::string leaf = fs::path(lower).filename().string();
        return leaf == "dpfilelist.bin" || (leaf.size() > 4 && leaf.compare(leaf.size() - 4, 4, ".cpk") == 0);
    }

    // The name the game saves under, when a file (or folder) carries one:
    // EDIT00000000 (the edit / option file) or SYSTEM00000000, in any case, with
    // or without an extension added on the way. Returned upper-case, the way the
    // game asks for it (kernel/content.cpp); empty for anything else.
    std::string SaveName(const fs::path& path)
    {
        std::string name = path.filename().string();
        if (const size_t dot = name.find('.'); dot != std::string::npos && dot > 0) name.resize(dot);
        for (char& c : name) c = char(std::toupper(uint8_t(c)));
        for (const char* prefix : { "EDIT", "SYSTEM" })
        {
            const size_t n = std::strlen(prefix);
            if (name.size() != n + 8 || name.compare(0, n, prefix) != 0) continue;
            bool hex = true;
            for (size_t i = n; i < name.size(); i++) hex = hex && std::isxdigit(uint8_t(name[i]));
            if (hex) return name;
        }
        return {};
    }

    // The record the game lists saves by (kernel/content.cpp, ListContent):
    // XCONTENT_DATA -- device, type, display name (UTF-16BE), file name.
    void WriteSaveRecord(const fs::path& target, const std::string& name, uint32_t contentType,
                         const std::u16string& displayName)
    {
        std::array<uint8_t, 0x134> record{};
        auto be32 = [&](size_t at, uint32_t v) {
            for (int i = 0; i < 4; i++) record[at + i] = uint8_t(v >> (24 - i * 8));
        };
        be32(0, 1);                                         // the save device (kernel.h, kSaveDeviceId)
        be32(4, contentType ? contentType : 1);
        for (size_t i = 0; i < displayName.size() && i < 127; i++)
        {
            record[8 + i * 2] = uint8_t(displayName[i] >> 8);
            record[8 + i * 2 + 1] = uint8_t(displayName[i]);
        }
        std::memcpy(record.data() + 264, name.data(), std::min<size_t>(name.size(), 41));
        std::ofstream(target / ".xcontent", std::ios::binary)
            .write(reinterpret_cast<const char*>(record.data()), std::streamsize(record.size()));
    }

    // A save already there is kept as <name>.bak (one generation), once per import.
    void BackUpSave(const fs::path& saves, const std::string& name, std::string& report)
    {
        std::error_code ec;
        const fs::path target = saves / name;
        if (!fs::exists(target, ec)) return;
        fs::path backup = target;
        backup += ".bak";
        fs::remove_all(backup, ec);
        fs::rename(target, backup, ec);
        report += "  the save already there is kept as saves/" + name + ".bak\n";
    }

    // An option file taken out of its package (what PC save tools export, and what
    // patch zips often ship): the bare data, no CON header. It becomes the package
    // folder saves/<NAME>/ with the file inside as `inner` -- data.bin, the file the
    // game reads and writes in its packages (it saves data.tmp, then renames it).
    // A second file for a save (a folder named after it holding several) joins the
    // first; the save is backed up only when the file would replace one.
    bool InstallSaveFile(const fs::path& file, const fs::path& saves, const std::string& name,
                         const std::string& inner, std::string& report)
    {
        std::error_code ec;
        const fs::path target = saves / name;
        if (fs::exists(target / inner, ec)) BackUpSave(saves, name, report);
        fs::create_directories(target, ec);
        std::string error;
        if (!MoveInto(file, target / inner, error))
        {
            report += "  could not put it in saves/" + name + ": " + error + "\n";
            return false;
        }
        if (!fs::exists(target / ".xcontent", ec))
            WriteSaveRecord(target, name, 1, std::u16string(name.begin(), name.end()));
        report += "  save file -> saves/" + name + "/" + inner + "\n";
        LOGI("patches: save file %s -> saves/%s/%s", file.filename().string().c_str(), name.c_str(), inner.c_str());
        return true;
    }

    bool UnpackPackage(const fs::path& file, const fs::path& saves, const fs::path& mods, std::string& report,
                       bool& intoMods)
    {
        intoMods = false;
        std::vector<uint8_t> bytes;
        if (!ReadFile(file, bytes)) { report += "  could not read it\n"; return false; }
        install::ContentPackage package;
        std::string error;
        if (!install::ReadContentPackage(bytes, package, error))
        {
            report += "  not a readable content package: " + error + "\n";
            return false;
        }
        // The extracted files are now copied into `package`; drop the raw container
        // bytes so peak memory is ~one archive, not two (matters for big patch .cpk).
        std::vector<uint8_t>().swap(bytes);
        // The package's own file name is the name the game saved it under; an
        // extension added on the way (".bin", ".con") is not part of it.
        std::string name = file.filename().string();
        if (const size_t dot = name.find('.'); dot != std::string::npos && dot > 0) name.resize(dot);
        name = SafeName(name);
        if (const std::string save = SaveName(name); !save.empty()) name = save;  // edit00000000 -> EDIT00000000
        std::error_code ec;

        // A package of archives (a patch's kits, stadiums, data packs) or of the
        // archive list is unpacked into mods, not saves.
        bool archives = !package.files.empty();
        for (const auto& [path, data] : package.files)
            if (!BelongsInMods(path)) archives = false;
        if (archives)
        {
            for (auto& [path, data] : package.files)
            {
                const fs::path out = mods / fs::path(path).filename();
                fs::create_directories(out.parent_path(), ec);
                std::ofstream o(out, std::ios::binary);
                o.write(reinterpret_cast<const char*>(data.data()), std::streamsize(data.size()));
                report += "  mods/" + fs::path(path).filename().string() + " (" + std::to_string(data.size()) + " bytes)\n";
                std::vector<uint8_t>().swap(data);
            }
            report += "  " + package.magic + " package of archives -> mods/\n";
            intoMods = true;
            return true;
        }
        const fs::path target = saves / name;
        BackUpSave(saves, name, report);
        fs::create_directories(target, ec);
        for (const auto& [path, data] : package.files)
        {
            const fs::path out = target / fs::path(path);
            fs::create_directories(out.parent_path(), ec);
            std::ofstream o(out, std::ios::binary);
            o.write(reinterpret_cast<const char*>(data.data()), std::streamsize(data.size()));
            report += "  saves/" + name + "/" + path + " (" + std::to_string(data.size()) + " bytes)\n";
        }
        WriteSaveRecord(target, name, package.contentType, package.displayName);
        if (package.paddedBlocks)
            report += "  WARNING: the package ends " + std::to_string(package.paddedBlocks * 4) +
                      " KB early (cut short); the missing part was filled with zeros\n";
        char line[160];
        std::snprintf(line, sizeof line, "  %s package, type %u, title %08X, \"%s\" -> saves/%s\n",
                      package.magic.c_str(), package.contentType, package.titleId,
                      Narrow(package.displayName).c_str(), name.c_str());
        report += line;
        return true;
    }
}

namespace
{
    struct PackageFile { std::string path; bool consecutive; uint32_t blocks, start, size; };

    // The header and file table of a package: its kind, title, name, and where
    // each file's blocks are. `s` is set up to read them.
    bool ListPackage(Bytes bytes, Stfs& s, install::ContentPackage& out, std::vector<PackageFile>& files,
                     std::string& error)
    {
        if (bytes.size() < 0xA000)
        {
            error = "too small to be a content package";
            return false;
        }
        out.magic.assign(reinterpret_cast<const char*>(bytes.data()), 4);
        if (out.magic != "CON " && out.magic != "LIVE" && out.magic != "PIRS")
        {
            error = "not an Xbox 360 content package";
            return false;
        }
        s.d = bytes;
        const uint32_t headerSize = s.Be32(0x340);
        s.headerBase = (uint64_t(headerSize) + 0xFFF) & ~uint64_t(0xFFF);
        const bool readOnly = (bytes[0x37B] & 1) != 0 || (s.headerBase & 0xF000) == 0xB000;
        s.shift = readOnly ? 0 : 1;
        out.contentType = s.Be32(0x344);
        out.titleId = s.Be32(0x360);
        out.displayName.clear();
        for (size_t at = 0x411; at + 1 < 0x411 + 0x80; at += 2)
        {
            const char16_t c = char16_t(bytes[at] << 8 | bytes[at + 1]);
            if (!c) break;
            out.displayName += c;
        }

        const uint32_t tableBlocks = uint32_t(bytes[0x37C]) | uint32_t(bytes[0x37D]) << 8;
        std::vector<uint8_t> table;
        if (!tableBlocks || !s.Read(s.Le24(0x37E), tableBlocks, false, table))
        {
            error = "its file table is cut short";
            return false;
        }

        // Entries: 0x40 bytes each, a name, flags (0x80 a folder, 0x40 its blocks in
        // a row, the low six bits the name's length), and the folder it is in.
        struct Entry { std::string name; bool folder; bool consecutive; uint32_t blocks, start, size; uint16_t parent; };
        std::vector<Entry> entries;
        for (size_t at = 0; at + 0x40 <= table.size() && table[at]; at += 0x40)
        {
            const uint8_t flags = table[at + 0x28];
            Entry e;
            e.name.assign(reinterpret_cast<const char*>(&table[at]), std::min<size_t>(flags & 0x3F, 0x28));
            e.folder = (flags & 0x80) != 0;
            e.consecutive = (flags & 0x40) != 0;
            e.blocks = uint32_t(table[at + 0x29]) | uint32_t(table[at + 0x2A]) << 8 | uint32_t(table[at + 0x2B]) << 16;
            e.start = uint32_t(table[at + 0x2F]) | uint32_t(table[at + 0x30]) << 8 | uint32_t(table[at + 0x31]) << 16;
            e.parent = uint16_t(table[at + 0x32] << 8 | table[at + 0x33]);
            e.size = uint32_t(table[at + 0x34]) << 24 | uint32_t(table[at + 0x35]) << 16 |
                     uint32_t(table[at + 0x36]) << 8 | table[at + 0x37];
            entries.push_back(e);
        }
        auto pathOf = [&](size_t index) {
            std::string path = entries[index].name;
            std::set<size_t> seen{ index };
            for (uint16_t p = entries[index].parent; p != 0xFFFF && p < entries.size() && !seen.count(p); p = entries[p].parent)
            {
                seen.insert(p);
                path = entries[p].name + "/" + path;
            }
            return path;
        };
        files.clear();
        for (size_t i = 0; i < entries.size(); i++)
        {
            const Entry& e = entries[i];
            if (e.folder) continue;
            const std::string path = pathOf(i);
            if (path.find("..") != std::string::npos) { error = "a file in it has an unsafe name"; return false; }
            files.push_back({ path, e.consecutive, e.blocks, e.start, e.size });
        }
        if (files.empty())
        {
            error = "it holds no files";
            return false;
        }
        return true;
    }
}

bool install::ReadContentPackage(const std::vector<uint8_t>& bytes, ContentPackage& out, std::string& error)
{
    Stfs s{};
    std::vector<PackageFile> files;
    if (!ListPackage(Bytes{ bytes.data(), bytes.size() }, s, out, files, error)) return false;
    out.files.clear();
    out.paddedBlocks = 0;
    // A save (not a package of archives) that ends a few blocks early -- seen in
    // option files passed around online, the package cut at its last full block
    // -- is read with the missing tail as zeros, and says so (paddedBlocks).
    bool archives = !files.empty();
    for (const PackageFile& f : files)
    {
        std::string lower = f.path;
        for (char& c : lower) c = char(std::tolower(uint8_t(c)));
        const std::string leaf = fs::path(lower).filename().string();
        if (!(leaf == "dpfilelist.bin" || (leaf.size() > 4 && leaf.compare(leaf.size() - 4, 4, ".cpk") == 0))) archives = false;
    }
    constexpr uint32_t kMaxPadded = 8;
    for (const PackageFile& f : files)
    {
        std::vector<uint8_t> data;
        uint32_t padded = 0;
        const bool read = f.size && s.Read(f.start, f.blocks, f.consecutive, data, archives ? nullptr : &padded);
        if (read && padded) out.paddedBlocks += padded;
        if (f.size && (!read || data.size() < f.size || out.paddedBlocks > kMaxPadded))
        {
            // Say how big the package should be: a save that was cut short on the way
            // (a download or a copy that stopped early) is the usual cause.
            uint64_t need = 0;
            for (const PackageFile& g : files)
                if (g.blocks) need = std::max<uint64_t>(need, s.Offset(g.start + g.blocks - 1) + kBlock);
            error = f.path + " in it is cut short (the file is " + std::to_string(bytes.size()) +
                    " bytes, it needs " + std::to_string(need) + ")";
            return false;
        }
        data.resize(f.size);
        out.files[f.path] = std::move(data);
    }
    return true;
}

namespace
{
    // A big package of archives (a 1.7-1.9 GB "Version Faces" pack) unpacked
    // without holding it in memory: the file is mapped (clean file pages the
    // system can drop) and each archive is written out block by block. Only
    // for packages whose every file belongs in mods; false leaves it alone.
    bool StreamArchivePackage(const fs::path& file, const fs::path& mods, std::string& report)
    {
#if defined(_WIN32)
        (void)file; (void)mods; report += "  too big to unpack on this platform\n";
        return false;
#else
        const int fd = ::open(file.c_str(), O_RDONLY);
        if (fd < 0) { report += "  could not open it\n"; return false; }
        struct stat st{};
        if (::fstat(fd, &st) != 0 || st.st_size <= 0) { ::close(fd); report += "  could not size it\n"; return false; }
        const size_t n = size_t(st.st_size);
        void* map = ::mmap(nullptr, n, PROT_READ, MAP_PRIVATE, fd, 0);
        ::close(fd);
        if (map == MAP_FAILED) { report += "  could not map it\n"; return false; }
        struct Unmap { void* p; size_t n; ~Unmap() { ::munmap(p, n); } } unmap{ map, n };

        Stfs s{};
        install::ContentPackage meta;
        std::vector<PackageFile> files;
        std::string error;
        if (!ListPackage(Bytes{ static_cast<const uint8_t*>(map), n }, s, meta, files, error))
        {
            report += "  not a readable content package: " + error + "\n";
            return false;
        }
        for (const PackageFile& f : files)
            if (!BelongsInMods(f.path)) { report += "  holds " + f.path + ", not only archives; left as-is\n"; return false; }

        // Room for the archives beside the package (it is removed afterwards).
        uint64_t need = 0;
        for (const PackageFile& f : files) need += f.size;
        std::error_code ec;
        const fs::space_info space = fs::space(mods, ec);
        if (!ec && space.available < need + (256ull << 20))
        {
            report += "  needs " + std::to_string(need >> 20) + " MB free to unpack, " +
                      std::to_string(space.available >> 20) + " MB free; left as-is\n";
            LOGK("DpFileList/repair: %s needs %llu MB free to unpack; left as-is", file.filename().string().c_str(),
                 (unsigned long long)(need >> 20));
            return false;
        }

        std::vector<fs::path> written;
        for (const PackageFile& f : files)
        {
            const fs::path out = mods / fs::path(f.path).filename();
            fs::path part = out; part += ".unpacking";
            std::ofstream o(part, std::ios::binary | std::ios::trunc);
            uint32_t block = f.start;
            uint64_t left = f.size;
            bool ok = bool(o);
            for (uint32_t i = 0; ok && i < f.blocks && left; i++)
            {
                const uint64_t at = s.Offset(block);
                if (!s.Have(at, kBlock)) { ok = false; break; }
                const uint64_t take = std::min<uint64_t>(left, kBlock);
                o.write(reinterpret_cast<const char*>(s.d.data() + at), std::streamsize(take));
                left -= take;
                if (i + 1 < f.blocks) block = f.consecutive ? block + 1 : s.Next(block);
            }
            o.close();
            if (!ok || left || !o)
            {
                fs::remove(part, ec);
                for (const fs::path& w : written) fs::remove(w, ec);
                report += "  " + f.path + " in it is cut short\n";
                return false;
            }
            fs::rename(part, out, ec);
            written.push_back(out);
            report += "  mods/" + fs::path(f.path).filename().string() + " (" + std::to_string(f.size) + " bytes)\n";
        }
        report += "  " + meta.magic + " package of archives -> mods/ (streamed)\n";
        return true;
#endif
    }
}

int install::ImportPatches(const PatchFolders& folders, std::string& report)
{
    report.clear();
    std::error_code ec;
    fs::create_directories(folders.inbox, ec);
    std::vector<fs::path> items;
    for (const auto& entry : fs::directory_iterator(folders.inbox, ec))
    {
        const std::string name = entry.path().filename().string();
        if (name.empty() || name[0] == '.' || name == "done" || name == "imported.txt" || name == "README.txt") continue;
        // An unfinished patch download (patch-*.part) is not a patch.
        if (name.size() > 5 && name.compare(name.size() - 5, 5, ".part") == 0) continue;
        items.push_back(entry.path());
    }
    std::sort(items.begin(), items.end());

    int imported = 0;
    const fs::path done = folders.inbox / "done";
    for (const fs::path& item : items)
    {
        const std::string name = item.filename().string();
        report += name + "\n";
        bool ok = false;
        if (fs::is_directory(item, ec))
        {
            const int moved = MergeFolder(item, folders.mods, folders.saves, report);
            ok = moved > 0;
            if (ok) fs::remove_all(item, ec);
            else report += "  nothing in it to use\n";
        }
        else if (LooksLikeZip(item))
        {
#ifdef PES17_IOS
            // Unzip into a scratch folder, then treat it like a dropped folder:
            // its files go into mods, keeping their paths. A single wrapper folder
            // (common in patch zips) is stepped into first so the archives land at
            // the mod root, not one level too deep.
            const fs::path scratch = folders.inbox / (".unzip_" + name);
            fs::remove_all(scratch, ec);
            fs::create_directories(scratch, ec);
            if (ExtractZip(item, scratch, report))
            {
                fs::path src = scratch;
                for (int depth = 0; depth < 6; depth++)
                {
                    std::vector<fs::path> kids;
                    for (auto& e : fs::directory_iterator(src, ec))
                        if (e.path().filename().string()[0] != '.') kids.push_back(e.path());
                    if (kids.size() == 1 && fs::is_directory(kids[0], ec)) src = kids[0];
                    else break;
                }
                const int moved = MergeFolder(src, folders.mods, folders.saves, report);
                ok = moved > 0;
                report += ok ? "  zip unpacked -> mods/ (" + std::to_string(moved) + " file(s))\n"
                             : "  nothing usable in the zip\n";
            }
            fs::remove_all(scratch, ec);
            if (ok) fs::remove(item, ec);
#else
            report += "  zip import is not available on this platform\n";
            ok = false;
#endif
        }
        else if (LooksLikePackage(item))
        {
            bool intoMods = false;
            ok = UnpackPackage(item, folders.saves, folders.mods, report, intoMods);
            std::string error;
            // A package of archives is as big as what came out of it (hundreds
            // of MB): not kept twice. A save package is kept in done/.
            if (ok && intoMods) fs::remove(item, ec);
            else if (ok && !MoveInto(item, done / name, error)) report += "  (could not move it to done/: " + error + ")\n";
        }
        else if (const std::string save = SaveName(item); !save.empty())
        {
            // An option file already taken out of its package (EDIT00000000).
            ok = InstallSaveFile(item, folders.saves, save, "data.bin", report);
        }
        else
        {
            // A CPK archive that lost its extension on the way (download sites
            // and Files show "Version Kits", not "Version Kits.cpk") gets it back:
            // the game asks for it by its full name.
            std::string target = name;
            bool cpk = false;
            if (std::FILE* in = std::fopen(item.string().c_str(), "rb"))
            {
                char magic[4] = {};
                cpk = std::fread(magic, 1, 4, in) == 4 && std::memcmp(magic, "CPK ", 4) == 0;
                std::fclose(in);
            }
            // Konami's data packs as patches name them ("DLC 1.0" .. "DLC 3.0")
            // are the archives the game lists as dt80_100U_x36.cpk .. 300U.
            if (cpk && name.size() == 7 && name.compare(0, 4, "DLC ") == 0 && name.compare(5, 2, ".0") == 0 &&
                name[4] >= '1' && name[4] <= '9')
                target = std::string("dt80_") + name[4] + "00U_x36.cpk";
            else if (cpk && item.extension() != ".cpk" && item.extension() != ".CPK")
                target += ".cpk";
            std::string error;
            ok = MoveInto(item, folders.mods / target, error);
            report += ok ? "  mods/" + target + " (read in place of, or beside, the disc's files)\n"
                         : "  could not move it: " + error + "\n";
        }
        if (ok) imported++;
    }

    if (!items.empty())
    {
        const std::time_t now = std::time(nullptr);
        char stamp[64];
        std::strftime(stamp, sizeof stamp, "%Y-%m-%d %H:%M:%S", std::localtime(&now));
        std::ofstream out(folders.inbox / "imported.txt", std::ios::app);
        out << "==== " << stamp << " ====\n" << report << "\n";
        LOGI("patches: %d of %zu item(s) imported from %s", imported, items.size(), folders.inbox.string().c_str());
    }
    return imported;
}

int install::RepairModPackages(const fs::path& mods, const fs::path& saves, std::string& report,
                               const RepairProgress& progress)
{
    // MUST run off the launch/main thread: unpacking reads a whole container into
    // memory (a few hundred MB per patch .cpk), one at a time, freeing between
    // files. Doing this synchronously at launch trips the iOS watchdog. A sane
    // upper bound guards against a pathological multi-GB file that happens to
    // carry package magic. The whole pass is wrapped so a parse error can't crash.
    constexpr uintmax_t kMaxRepairBytes = 1600ull * 1024 * 1024;
    int repaired = 0;
    LOGI("patches: scanning %s for stray content packages", mods.string().c_str());
    try
    {
        std::error_code ec;
        if (!fs::exists(mods, ec)) return 0;
        // Older builds filed a bare option file (EDIT00000000, no CON header) into
        // mods, where the game never looks for it: move it to its save.
        {
            std::vector<fs::path> stray;
            for (auto it = fs::recursive_directory_iterator(mods, ec);
                 !ec && it != fs::recursive_directory_iterator(); it.increment(ec))
                if (it->is_regular_file(ec) && !SaveName(it->path()).empty() && !LooksLikePackage(it->path()))
                    stray.push_back(it->path());
            ec.clear();
            for (const fs::path& file : stray)
                if (InstallSaveFile(file, saves, SaveName(file), "data.bin", report)) repaired++;
        }
        // Collect first: unpacking mutates the tree, so we don't iterate it live.
        std::vector<fs::path> packages, big;
        for (auto it = fs::recursive_directory_iterator(mods, ec);
             !ec && it != fs::recursive_directory_iterator(); it.increment(ec))
        {
            if (!it->is_regular_file(ec)) continue;
            const std::string leaf = it->path().filename().string();
            if (leaf.empty() || leaf[0] == '.') continue;
            const uintmax_t bytes = fs::file_size(it->path(), ec);
            if (ec) { ec.clear(); continue; }
            if (!LooksLikePackage(it->path())) continue;   // only reads the first 4 bytes
            if (bytes > kMaxRepairBytes) big.push_back(it->path());
            else packages.push_back(it->path());
        }
        const int total = int(packages.size() + big.size());
        int index = 0;
        // Past what fits in memory: mapped and written out block by block.
        for (const fs::path& pkg : big)
        {
            if (progress) progress(index, total, pkg.filename().string());
            index++;
            std::string one;
            if (StreamArchivePackage(pkg, pkg.parent_path(), one))
            {
                if (fs::exists(pkg, ec) && LooksLikePackage(pkg)) fs::remove(pkg, ec);
                report += "repaired " + fs::relative(pkg, mods, ec).generic_string() + ":\n" + one;
                repaired++;
            }
            else
                LOGK("DpFileList/repair: %s left as-is:\n%s", pkg.filename().string().c_str(), one.c_str());
        }
        for (const fs::path& pkg : packages)
        {
            if (progress) progress(index, total, pkg.filename().string());
            index++;
            bool intoMods = false;
            std::string one;
            // Unpack into the folder the container sits in, then drop the raw
            // container -- but only if it is still a container. When the package
            // held a single file of the same name (a DpFileList.bin inside
            // DpFileList.bin), the extraction already overwrote the raw container
            // with the real file, so removing it would delete what we just wrote.
            if (UnpackPackage(pkg, saves, pkg.parent_path(), one, intoMods))
            {
                if (fs::exists(pkg, ec) && LooksLikePackage(pkg)) fs::remove(pkg, ec);
                report += "repaired " + fs::relative(pkg, mods, ec).generic_string() + ":\n" + one;
                repaired++;
            }
        }
        if (progress && total) progress(total, total, "");
    }
    catch (const std::exception& e) { LOGK("DpFileList/repair: aborted (%s)", e.what()); }
    catch (...) { LOGK("DpFileList/repair: aborted (unknown error)"); }
    if (repaired) LOGI("patches: repaired %d stray content package(s) in %s", repaired, mods.string().c_str());
    return repaired;
}

namespace
{
    // Whether a CRI archive's file table names a folder (e.g. "use/string").
    // The table sits at 0x800 in every PES pack seen; it may be XOR-masked
    // (CRI's @UTF keystream), and patch makers scramble the "TOC " tag itself
    // (Elite Soccer), so only the size after it is trusted. A table that cannot
    // be read is taken as not naming the folder.
    bool ArchiveNamesFolder(const fs::path& cpk, const std::string& folder)
    {
        std::ifstream in(cpk, std::ios::binary);
        if (!in) return false;
        uint8_t head[16] = {};
        in.seekg(0x800);
        if (!in.read(reinterpret_cast<char*>(head), 16)) return false;
        uint64_t size = 0;
        for (int i = 7; i >= 0; i--) size = size << 8 | head[8 + i];   // little-endian
        if (size == 0 || size > (64u << 20)) return false;
        std::vector<uint8_t> t(size_t(size), 0);
        if (!in.read(reinterpret_cast<char*>(t.data()), std::streamsize(t.size()))) return false;
        if (t.size() >= 4 && std::memcmp(t.data(), "@UTF", 4) != 0)
        {
            uint32_t m = 0x655F;
            for (uint8_t& b : t) { b ^= uint8_t(m); m = (m * 0x4115) & 0xFFFF; }
            if (std::memcmp(t.data(), "@UTF", 4) != 0) return false;
        }
        return std::search(t.begin(), t.end(), folder.begin(), folder.end()) != t.end();
    }
}

int install::MergeDpFileLists(const fs::path& mods, std::string& report)
{
    // Record layout (kernel/files.cpp CloseListGaps): 48 bytes each, big-endian
    // slot number at +4, archive name at +16; the first record has the highest
    // slot, and the game loads slots from the highest down to 1.
    constexpr size_t kRecord = 48;
    constexpr size_t kMaxRecords = 64;
    const fs::path root = mods / "DpFileList.bin";
    const fs::path marker = mods / ".dpfilelist_merged";
    const fs::path keep = mods / ".dpfilelist_sources";   // a list that sat at the root
    int merged = 0;
    try
    {
        std::error_code ec;
        if (!fs::is_directory(mods, ec)) return 0;
        // The marker holds the exact bytes last generated: the root list is ours
        // only while it still matches (a newly installed mod may have replaced it).
        auto readAll = [](const fs::path& f) {
            std::ifstream in(f, std::ios::binary);
            return std::vector<uint8_t>((std::istreambuf_iterator<char>(in)), {});
        };
        const bool ours = fs::exists(marker, ec) && fs::exists(root, ec) && readAll(marker) == readAll(root);
        if (fs::exists(marker, ec) && !ours) fs::remove(marker, ec);

        // A list a mod put at the root is a source too: park it before the root
        // is overwritten (dot folders are skipped by the game's subfolder lookup).
        if (fs::exists(root, ec) && !ours)
        {
            fs::create_directories(keep, ec);
            // Several mods may have been dropped at the root over time: keep each.
            fs::path dest = keep / "DpFileList.bin";
            for (int k = 2; fs::exists(dest, ec); k++) dest = keep / (std::to_string(k)) / "DpFileList.bin";
            fs::create_directories(dest.parent_path(), ec);
            fs::rename(root, dest, ec);
        }

        auto lower = [](std::string s) { for (char& c : s) c = char(std::tolower(uint8_t(c))); return s; };
        std::vector<fs::path> sources;
        for (auto it = fs::recursive_directory_iterator(mods, ec); !ec && it != fs::recursive_directory_iterator(); it.increment(ec))
        {
            if (!it->is_regular_file(ec)) continue;
            if (lower(it->path().filename().string()) != "dpfilelist.bin") continue;
            if (it->path() == root) continue;   // the generated one (any other root list was parked)
            sources.push_back(it->path());
        }
        std::sort(sources.begin(), sources.end());

        // Read the lists that have the layout; a CON-wrapped one (not yet
        // unpacked) or anything else is skipped.
        std::vector<std::array<uint8_t, kRecord>> records;
        std::set<std::string> names;
        size_t biggest = 0;
        int usable = 0;
        for (const fs::path& src : sources)
        {
            std::ifstream in(src, std::ios::binary);
            std::vector<uint8_t> d((std::istreambuf_iterator<char>(in)), {});
            if (d.size() < kRecord || std::memcmp(d.data(), "CON ", 4) == 0 ||
                std::memcmp(d.data(), "LIVE", 4) == 0 || std::memcmp(d.data(), "PIRS", 4) == 0) continue;
            bool ok = true, any = false;
            for (size_t at = 0; at + kRecord <= d.size(); at += kRecord)
            {
                const uint8_t* r = d.data() + at;
                if (!r[16]) continue;
                const uint32_t n = uint32_t(r[4]) << 24 | uint32_t(r[5]) << 16 | uint32_t(r[6]) << 8 | r[7];
                if (n == 0 || n > 1024) { ok = false; break; }
                any = true;
            }
            if (!ok || !any) continue;
            usable++;
            biggest = std::max(biggest, d.size());
            for (size_t at = 0; at + kRecord <= d.size(); at += kRecord)
            {
                const uint8_t* r = d.data() + at;
                if (!r[16]) continue;
                const std::string name = lower(std::string(reinterpret_cast<const char*>(r + 16),
                                                           strnlen(reinterpret_cast<const char*>(r + 16), 32)));
                if (!names.insert(name).second) continue;
                if (records.size() >= kMaxRecords)
                {
                    report += "  DpFileList: more than 64 archives, " + name + " left out\n";
                    continue;
                }
                std::array<uint8_t, kRecord> rec;
                std::memcpy(rec.data(), r, kRecord);
                records.push_back(rec);
            }
        }

        // Text and font overrides (a Thai or other language patch ships its own
        // dt20_<lang>_x36.cpk / dt11_x36.cpk) are read in place of the disc's,
        // but the data packs in the list load after the disc and carry their
        // own copies of the same text, so they hid the patch. List a hard link
        // to each such archive last (slot 1, loaded last, wins) so it is on top.
        // The link lives at the Mods root as "TOP <name>" (no extra space used).
        std::vector<std::pair<fs::path, std::string>> tops;   // source, link name
        {
            auto isTextArchive = [&](const std::string& leaf) {
                const std::string l = lower(leaf);
                // dt20 only: the text is all a language patch needs on top
                // (confirmed on device); a 161 MB dt11 listed as a data pack
                // made a match load hang.
                return (l.rfind("dt20_", 0) == 0 && l.size() > 9 && l.compare(l.size() - 4, 4, ".cpk") == 0);
            };
            std::vector<fs::path> found;
            for (const auto& e : fs::directory_iterator(mods, ec))
            {
                const std::string leaf = e.path().filename().string();
                if (leaf.empty() || leaf[0] == '.') continue;
                if (e.is_regular_file(ec) && isTextArchive(leaf)) found.push_back(e.path());
                else if (e.is_directory(ec))
                    for (const auto& f : fs::directory_iterator(e.path(), ec))
                        if (f.is_regular_file(ec) && isTextArchive(f.path().filename().string()))
                            found.push_back(f.path());
            }
            std::sort(found.begin(), found.end());   // the root's copy first, as the game's lookup
            std::set<std::string> seen;
            for (const fs::path& f : found)
            {
                const std::string leaf = f.filename().string();
                if (!seen.insert(lower(leaf)).second) continue;
                const std::string link = "TOP " + leaf;
                if (link.size() > 31) continue;
                tops.emplace_back(f, link);
            }
        }
        // Drop links from an earlier run that are no longer wanted.
        for (const auto& e : fs::directory_iterator(mods, ec))
        {
            const std::string leaf = e.path().filename().string();
            if (leaf.rfind("TOP ", 0) != 0) continue;
            bool want = false;
            for (const auto& t : tops) if (t.second == leaf) want = true;
            if (!want) { std::error_code rec; fs::remove(e.path(), rec); }
        }
        // Only when a data pack really ships that language's text: PES 2018
        // patches such as Elite Soccer keep theirs in another language folder,
        // and a disc text archive listed as a data pack among them broke the
        // menus (bad calls after the top menu) though either one alone worked.
        if (!tops.empty())
        {
            std::vector<std::pair<fs::path, std::string>> needed;
            for (const auto& t : tops)
            {
                const std::string leaf = lower(t.second.substr(4));            // dt20_use_x36.cpk
                const size_t a = leaf.find('_'), b = leaf.find('_', a + 1);
                const std::string folder = (a != std::string::npos && b != std::string::npos)
                    ? leaf.substr(a + 1, b - a - 1) + "/string" : std::string();
                bool ships = folder.empty();
                for (const auto& r : records)
                {
                    if (ships) break;
                    const std::string name(reinterpret_cast<const char*>(r.data() + 16), strnlen(reinterpret_cast<const char*>(r.data() + 16), 32));
                    fs::path pack = mods / name;
                    if (fs::exists(pack, ec)) ships = ArchiveNamesFolder(pack, folder);
                }
                if (ships) needed.push_back(t);
                else
                {
                    LOGI("patches: no data pack ships %s; %s stays a plain override", folder.c_str(), t.first.filename().string().c_str());
                    std::error_code rec; fs::remove(mods / t.second, rec);
                }
            }
            tops.swap(needed);
        }
        const bool withTops = !tops.empty() && usable >= 1 && !records.empty();

        // One list, but in a folder of its own, where the title never looks: it needs the root
        // list as much as several do. Only if its archives are at the root, the one place the
        // title loads a listed archive from.
        bool alone = usable == 1 && !records.empty() && !fs::exists(keep / "DpFileList.bin", ec);
        for (const auto& r : records)
        {
            const char* const name = reinterpret_cast<const char*>(r.data() + 16);
            if (!fs::is_regular_file(mods / std::string(name, strnlen(name, 32)), ec)) alone = false;
        }

        if (usable < 2 && !withTops && !alone)
        {
            // Nothing to merge: undo an earlier merge and put a parked root list back.
            if (ours) { fs::remove(root, ec); fs::remove(marker, ec); }
            if (usable == 1 && !fs::exists(root, ec) && fs::exists(keep / "DpFileList.bin", ec))
                fs::rename(keep / "DpFileList.bin", root, ec);
            fs::remove(keep, ec);   // only if empty
            return 0;
        }

        int onTop = 0;
        if (withTops)
        {
            const std::array<uint8_t, kRecord> pattern = records.front();
            for (const auto& [src, link] : tops)
            {
                const fs::path at = mods / link;
                std::error_code lec;
                bool same = fs::exists(at, lec) && fs::equivalent(at, src, lec);
                if (!same)
                {
                    fs::remove(at, lec);
                    lec.clear();
                    fs::create_hard_link(src, at, lec);
                    if (lec) { lec.clear(); fs::copy_file(src, at, fs::copy_options::overwrite_existing, lec); }
                    if (lec) { LOGK("DpFileList/merge: could not place %s (%s)", link.c_str(), lec.message().c_str()); continue; }
                }
                const std::string key = lower(link);
                if (!names.insert(key).second) continue;
                if (records.size() >= kMaxRecords) { report += "  DpFileList: no room for " + link + "\n"; continue; }
                std::array<uint8_t, kRecord> rec = pattern;
                std::memset(rec.data() + 16, 0, kRecord - 16);
                std::memcpy(rec.data() + 16, link.data(), link.size());
                records.push_back(rec);
                onTop++;
                LOGI("patches: %s goes above the data packs as %s", src.filename().string().c_str(), link.c_str());
            }
        }

        std::vector<uint8_t> out(std::max(biggest, records.size() * kRecord), 0);
        for (size_t k = 0; k < records.size(); k++)
        {
            const uint32_t n = uint32_t(records.size() - k);
            records[k][4] = uint8_t(n >> 24); records[k][5] = uint8_t(n >> 16);
            records[k][6] = uint8_t(n >> 8);  records[k][7] = uint8_t(n);
            std::memcpy(out.data() + k * kRecord, records[k].data(), kRecord);
        }
        std::vector<uint8_t> old;
        if (std::ifstream in{ root, std::ios::binary }) old.assign(std::istreambuf_iterator<char>(in), {});
        if (old != out)
        {
            std::ofstream o(root, std::ios::binary | std::ios::trunc);
            o.write(reinterpret_cast<const char*>(out.data()), std::streamsize(out.size()));
        }
        {
            std::ofstream m(marker, std::ios::binary | std::ios::trunc);
            m.write(reinterpret_cast<const char*>(out.data()), std::streamsize(out.size()));
        }
        merged = usable;
        report += "  DpFileList: merged " + std::to_string(usable) + " lists, " +
                  std::to_string(records.size()) + " archive(s)" +
                  (onTop ? ", " + std::to_string(onTop) + " text patch(es) on top" : "") + "\n";
        LOGI("patches: merged %d DpFileList.bin into one with %zu archive(s)", usable, records.size());
    }
    catch (const std::exception& e) { LOGK("DpFileList/merge: aborted (%s)", e.what()); }
    catch (...) { LOGK("DpFileList/merge: aborted (unknown error)"); }
    return merged;
}
