// Streaming unzip (unzip.h). zlib comes with the iOS SDK; the other platforms do not unzip.
#include "unzip.h"

#if defined(PES17_IOS) || defined(PES17_UNZIP_TEST)
#include <zlib.h>

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <fstream>

namespace fs = std::filesystem;

namespace
{
    constexpr size_t kChunk = 1 << 20;

    uint16_t Le16(const uint8_t* p) { return uint16_t(p[0] | p[1] << 8); }
    uint32_t Le32(const uint8_t* p) { return uint32_t(Le16(p)) | uint32_t(Le16(p + 2)) << 16; }
    uint64_t Le64(const uint8_t* p) { return uint64_t(Le32(p)) | uint64_t(Le32(p + 4)) << 32; }

    class LocalFile final : public install::RandomAccess
    {
    public:
        explicit LocalFile(const fs::path& path) : in_(path, std::ios::binary)
        {
            std::error_code ec;
            size_ = fs::file_size(path, ec);
            if (ec) size_ = 0;
        }
        bool Good() const { return bool(in_); }
        uint64_t Size() const override { return size_; }
        bool ReadAt(uint64_t at, void* out, size_t size) override
        {
            if (at > size_ || size > size_ - at) return false;
            in_.clear();
            in_.seekg(std::streamoff(at));
            return bool(in_.read(static_cast<char*>(out), std::streamsize(size)));
        }
    private:
        std::ifstream in_;
        uint64_t size_ = 0;
    };

    bool Unsafe(const std::string& name)
    {
        if (name.empty() || name.front() == '/' || name.find(':') != std::string::npos) return true;
        for (const fs::path& part : fs::path(name)) if (part == "..") return true;
        return false;
    }
}

std::unique_ptr<install::RandomAccess> install::OpenLocalFile(const fs::path& path)
{
    auto file = std::make_unique<LocalFile>(path);
    if (!file->Good()) return nullptr;
    return file;
}

bool install::ReadZipDirectory(RandomAccess& zip, std::vector<ZipEntry>& entries, std::string& error)
{
    entries.clear();
    const uint64_t size = zip.Size();
    if (size < 22) { error = "not a valid zip"; return false; }

    // The end record is within the last 22 bytes plus a comment of up to 64 KB.
    std::vector<uint8_t> tail(size_t(std::min<uint64_t>(size, 22 + 0xFFFF + 20)));
    const uint64_t tailAt = size - tail.size();
    if (!zip.ReadAt(tailAt, tail.data(), tail.size())) { error = "could not read the end of the zip"; return false; }
    size_t end = SIZE_MAX;
    for (size_t i = tail.size() - 22 + 1; i-- > 0; )
        if (Le32(&tail[i]) == 0x06054b50) { end = i; break; }
    if (end == SIZE_MAX) { error = "not a valid zip (no directory)"; return false; }

    uint64_t count = Le16(&tail[end + 10]), length = Le32(&tail[end + 12]), at = Le32(&tail[end + 16]);
    if (end >= 20 && Le32(&tail[end - 20]) == 0x07064b50)   // zip64: the real numbers are in a second record
    {
        const uint64_t record = Le64(&tail[end - 20 + 8]);
        uint8_t r[56];
        if (!zip.ReadAt(record, r, sizeof r) || Le32(r) != 0x06064b50) { error = "broken zip64 record"; return false; }
        count = Le64(r + 32); length = Le64(r + 40); at = Le64(r + 48);
    }
    if (at > size || length > size - at || length > (256u << 20)) { error = "broken zip directory"; return false; }
    std::vector<uint8_t> cd(size_t(length), 0);
    if (length && !zip.ReadAt(at, cd.data(), cd.size())) { error = "could not read the zip directory"; return false; }

    size_t p = 0;
    for (uint64_t i = 0; i < count; ++i)
    {
        if (cd.size() - p < 46 || Le32(&cd[p]) != 0x02014b50) { error = "broken zip directory"; return false; }
        const size_t nameLen = Le16(&cd[p + 28]), extraLen = Le16(&cd[p + 30]), commentLen = Le16(&cd[p + 32]);
        if (cd.size() - p - 46 < nameLen + extraLen + commentLen) { error = "broken zip directory"; return false; }
        ZipEntry e;
        e.encrypted = Le16(&cd[p + 8]) & 1;
        e.method = Le16(&cd[p + 10]);
        e.crc = Le32(&cd[p + 16]);
        e.packed = Le32(&cd[p + 20]);
        e.size = Le32(&cd[p + 24]);
        e.header = Le32(&cd[p + 42]);
        e.name.assign(reinterpret_cast<const char*>(&cd[p + 46]), nameLen);
        // zip64 extra field: only the numbers that read FFFFFFFF, in this order.
        for (size_t x = p + 46 + nameLen, stop = x + extraLen; stop - x >= 4; )
        {
            const uint16_t id = Le16(&cd[x]);
            const size_t len = Le16(&cd[x + 2]);
            x += 4;
            if (len > stop - x) break;
            if (id == 1)
            {
                size_t f = x;
                for (uint64_t* value : { &e.size, &e.packed, &e.header })
                    if (*value == 0xFFFFFFFFu && f + 8 <= x + len) { *value = Le64(&cd[f]); f += 8; }
            }
            x += len;
        }
        p += 46 + nameLen + extraLen + commentLen;
        std::replace(e.name.begin(), e.name.end(), '\\', '/');
        if (e.name.empty() || e.name.back() == '/' || Unsafe(e.name)) continue;
        entries.push_back(std::move(e));
    }
    return true;
}

bool install::ExtractZipEntry(RandomAccess& zip, const ZipEntry& e, const fs::path& out,
                              const std::function<bool(uint64_t done)>& progress, std::string& error)
{
    if (e.encrypted) { error = "it is locked with a password"; return false; }
    if (e.method != 0 && e.method != 8) { error = "unsupported compression"; return false; }
    uint8_t head[30];
    if (!zip.ReadAt(e.header, head, sizeof head)) { error = "could not read the zip"; return false; }
    if (Le32(head) != 0x04034b50) { error = "broken zip entry"; return false; }
    uint64_t at = e.header + 30 + Le16(head + 26) + Le16(head + 28);
    if (at > zip.Size() || e.packed > zip.Size() - at) { error = "the zip is cut short"; return false; }

    std::error_code ec;
    if (out.has_parent_path()) fs::create_directories(out.parent_path(), ec);
    std::FILE* file = std::fopen(out.string().c_str(), "wb");
    if (!file) { error = "could not create the file"; return false; }

    std::vector<uint8_t> in(kChunk), plain(e.method == 8 ? kChunk : 0);
    uint64_t left = e.packed, wrote = 0;
    uLong crc = crc32(0, nullptr, 0);
    z_stream s{};
    const bool deflated = e.method == 8;
    bool ok = !deflated || inflateInit2(&s, -MAX_WBITS) == Z_OK;
    if (!ok) error = "out of memory";
    const bool started = ok && deflated;
    bool ended = !deflated;
    auto put = [&](const uint8_t* data, size_t size) {
        crc = crc32(crc, data, uInt(size));
        wrote += size;
        if (wrote > e.size) { error = "broken zip entry"; return false; }
        if (std::fwrite(data, 1, size, file) != size) { error = "no space left on the device"; return false; }
        return true;
    };
    while (ok && left)
    {
        const size_t take = size_t(std::min<uint64_t>(left, kChunk));
        if (!zip.ReadAt(at, in.data(), take)) { error = "could not read the zip"; ok = false; break; }
        at += take; left -= take;
        if (!deflated) ok = put(in.data(), take);
        else
        {
            s.next_in = in.data(); s.avail_in = uInt(take);
            do
            {
                s.next_out = plain.data(); s.avail_out = uInt(plain.size());
                const int r = inflate(&s, Z_NO_FLUSH);
                if (r != Z_OK && r != Z_STREAM_END && r != Z_BUF_ERROR) { error = "broken zip entry"; ok = false; break; }
                ok = put(plain.data(), plain.size() - s.avail_out);
                if (r == Z_STREAM_END) { ended = true; break; }
            } while (ok && s.avail_out == 0);
            if (ended) left = 0;
        }
        if (ok && progress && !progress(e.packed - left)) { error = "cancelled"; ok = false; }
    }
    if (started) inflateEnd(&s);
    if (std::fclose(file) != 0 && ok) { error = "no space left on the device"; ok = false; }
    if (ok && (!ended || wrote != e.size || uint32_t(crc) != e.crc)) { error = "the unpacked file does not match its checksum"; ok = false; }
    if (!ok) fs::remove(out, ec);
    return ok;
}
#endif
