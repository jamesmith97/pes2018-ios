#pragma once
// Reads a zip from anywhere bytes can be read (launcher/disc.h, RandomAccess): a file, or
// an archive on a web server read in ranges, so a 10 GB pack is unpacked as it downloads and
// never stored. Entries go to disk piece by piece; zip64 (over 4 GB) is understood.
#include "../../launcher/disc.h"

#include <cstdint>
#include <filesystem>
#include <functional>
#include <memory>
#include <string>
#include <vector>

namespace install
{
    struct ZipEntry
    {
        std::string name;       // as stored, with "/" separators
        uint64_t size = 0;      // unpacked
        uint64_t packed = 0;
        uint64_t header = 0;    // where its local header is
        uint32_t crc = 0;
        uint16_t method = 0;    // 0 stored, 8 deflated; no other is unpacked
        bool encrypted = false;
    };

    std::unique_ptr<RandomAccess> OpenLocalFile(const std::filesystem::path& path);

    // Lists the files (no folders, no paths that would leave the destination).
    bool ReadZipDirectory(RandomAccess& zip, std::vector<ZipEntry>& entries, std::string& error);

    // Unpacks one entry to `out`, checked against its CRC. `progress` is told the packed bytes
    // read so far and stops the work by returning false. A failed entry leaves no file.
    bool ExtractZipEntry(RandomAccess& zip, const ZipEntry& entry, const std::filesystem::path& out,
                         const std::function<bool(uint64_t done)>& progress, std::string& error);
}
