// runtime/install/unzip.cpp against archives written here byte by byte.
#include "install/unzip.h"

#include <zlib.h>

#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>

namespace fs = std::filesystem;
using Bytes = std::vector<uint8_t>;

namespace
{
    int g_failed = 0;
    void Check(bool ok, const char* what)
    {
        if (!ok) { std::printf("FAILED: %s\n", what); ++g_failed; }
    }

    class Memory final : public install::RandomAccess
    {
    public:
        explicit Memory(Bytes bytes) : d(std::move(bytes)) {}
        uint64_t Size() const override { return d.size(); }
        bool ReadAt(uint64_t at, void* out, size_t size) override
        {
            if (at > d.size() || size > d.size() - at) return false;
            std::memcpy(out, d.data() + at, size);
            return true;
        }
        Bytes d;
    };

    void Put(Bytes& b, uint64_t v, int n) { for (int i = 0; i < n; ++i) b.push_back(uint8_t(v >> (8 * i))); }
    void Put(Bytes& b, const std::string& s) { b.insert(b.end(), s.begin(), s.end()); }

    struct In { std::string name; Bytes data; bool deflate; };

    Bytes Deflate(const Bytes& in)
    {
        z_stream s{};
        deflateInit2(&s, 6, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY);
        Bytes out(deflateBound(&s, uLong(in.size())));
        s.next_in = const_cast<Bytef*>(in.data()); s.avail_in = uInt(in.size());
        s.next_out = out.data(); s.avail_out = uInt(out.size());
        deflate(&s, Z_FINISH);
        out.resize(s.total_out);
        deflateEnd(&s);
        return out;
    }

    // zip64: every size and offset is written the way an archive over 4 GB writes it.
    Bytes Zip(const std::vector<In>& files, bool zip64)
    {
        Bytes z, cd;
        for (const In& f : files)
        {
            const Bytes packed = f.deflate ? Deflate(f.data) : f.data;
            const uint32_t crc = uint32_t(crc32(0, f.data.data(), uInt(f.data.size())));
            const uint64_t at = z.size();
            const int method = f.deflate ? 8 : 0;
            Put(z, 0x04034b50, 4); Put(z, 45, 2); Put(z, 0, 2); Put(z, method, 2); Put(z, 0, 4); Put(z, crc, 4);
            Put(z, packed.size(), 4); Put(z, f.data.size(), 4); Put(z, f.name.size(), 2); Put(z, 3, 2);
            Put(z, f.name); Put(z, 0, 3);   // an extra field the directory does not have
            z.insert(z.end(), packed.begin(), packed.end());
            const uint32_t all = 0xFFFFFFFFu;
            Put(cd, 0x02014b50, 4); Put(cd, 45, 2); Put(cd, 45, 2); Put(cd, 0, 2); Put(cd, method, 2); Put(cd, 0, 4);
            Put(cd, crc, 4); Put(cd, zip64 ? all : packed.size(), 4); Put(cd, zip64 ? all : f.data.size(), 4);
            Put(cd, f.name.size(), 2); Put(cd, zip64 ? 28 : 0, 2); Put(cd, 0, 2); Put(cd, 0, 2); Put(cd, 0, 2);
            Put(cd, 0, 4); Put(cd, zip64 ? all : at, 4); Put(cd, f.name);
            if (zip64) { Put(cd, 1, 2); Put(cd, 24, 2); Put(cd, f.data.size(), 8); Put(cd, packed.size(), 8); Put(cd, at, 8); }
        }
        const uint64_t cdAt = z.size();
        z.insert(z.end(), cd.begin(), cd.end());
        if (zip64)
        {
            const uint64_t record = z.size();
            Put(z, 0x06064b50, 4); Put(z, 44, 8); Put(z, 45, 2); Put(z, 45, 2); Put(z, 0, 8);
            Put(z, files.size(), 8); Put(z, files.size(), 8); Put(z, cd.size(), 8); Put(z, cdAt, 8);
            Put(z, 0x07064b50, 4); Put(z, 0, 4); Put(z, record, 8); Put(z, 1, 4);
        }
        Put(z, 0x06054b50, 4); Put(z, 0, 4); Put(z, zip64 ? 0xFFFF : files.size(), 2);
        Put(z, zip64 ? 0xFFFF : files.size(), 2); Put(z, zip64 ? 0xFFFFFFFFu : cd.size(), 4);
        Put(z, zip64 ? 0xFFFFFFFFu : cdAt, 4); Put(z, 5, 2); Put(z, "hello");
        return z;
    }

    Bytes Read(const fs::path& p)
    {
        std::ifstream in(p, std::ios::binary);
        return Bytes(std::istreambuf_iterator<char>(in), {});
    }
}

int main()
{
    const fs::path dir = fs::temp_directory_path() / "pes-unzip-test";
    fs::remove_all(dir);
    Bytes big(3500000), zeros(5000000, 0);
    uint32_t r = 1;
    for (uint8_t& b : big) { r = r * 1664525 + 1013904223; b = uint8_t(r >> 24); }
    const std::vector<In> files = { { "pack/a.cpk", big, false }, { "pack/b.cpk", big, true },
                                    { "zeros.bin", zeros, true }, { "empty", {}, false },
                                    { "folder/", {}, false }, { "../out", { 1 }, false }, { "x\\y.bin", { 7, 8 }, false } };
    std::string error;
    for (bool zip64 : { false, true })
    {
        Memory zip(Zip(files, zip64));
        std::vector<install::ZipEntry> list;
        Check(install::ReadZipDirectory(zip, list, error), "directory read");
        Check(list.size() == 5, "folders and unsafe paths left out");
        for (const auto& e : list)
        {
            uint64_t last = 0;
            Check(install::ExtractZipEntry(zip, e, dir / e.name, [&](uint64_t n) { last = n; return true; }, error), e.name.c_str());
            Check(last == e.packed, "progress reaches the end");
        }
        Check(Read(dir / "pack/a.cpk") == big && Read(dir / "pack/b.cpk") == big, "random data comes back");
        Check(Read(dir / "zeros.bin") == zeros, "highly packed data comes back");
        Check(Read(dir / "empty").empty() && fs::exists(dir / "empty"), "an empty file is made");
        Check(Read(dir / "x/y.bin").size() == 2, "a Windows path is a path");

        Check(!install::ExtractZipEntry(zip, list[0], dir / "stop", [](uint64_t) { return false; }, error) &&
              error == "cancelled" && !fs::exists(dir / "stop"), "cancel leaves nothing");
        zip.d[size_t(list[0].header) + 100000] ^= 1;
        Check(!install::ExtractZipEntry(zip, list[0], dir / "bad", nullptr, error) && !fs::exists(dir / "bad"), "damage is seen");
    }
    std::vector<install::ZipEntry> list;
    Memory notZip(Bytes(1000, 0x20));
    Check(!install::ReadZipDirectory(notZip, list, error), "not a zip");
    Bytes cut = Zip(files, false);
    cut.erase(cut.begin(), cut.begin() + 4000000);
    Memory torn(cut);
    Check(!install::ReadZipDirectory(torn, list, error) || !install::ExtractZipEntry(torn, list[0], dir / "t", nullptr, error), "a torn zip");
    fs::remove_all(dir);
    std::printf(g_failed ? "%d failed\n" : "all good\n", g_failed);
    return g_failed != 0;
}
