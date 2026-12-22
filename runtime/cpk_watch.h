// Names what the game reads out of mod CPK archives, and hides entries the
// player asked to skip. Called by NtReadFile (kernel/files.cpp) for every read,
// on the host copy of the data before it goes into guest memory.
//
// A CRI CPK starts with "CPK " and a header @UTF table that says where the TOC
// is; the TOC (DirName, FileName, FileOffset, FileSize per entry) is read once
// when the archive is bound. With the TOC known, a later read's file position
// maps to an entry name, logged the first time ("cpk: <archive> -> <path>"),
// so a hang that follows a read from a data pack points at one file in it.
//
// Skipping: a line in <mods>/skip.txt (or the built-in list) names an entry,
// "dt80_200U_x36.cpk:common/x/y.bin" or just "common/x/y.bin" (any mod
// archive), a trailing * matching a prefix. When the TOC is read, a matching
// entry's FileName is renamed in place (same length, first letter -> '~'), so
// the game's lookup misses it there and takes the copy in the next archive down
// or the disc -- the rest of the pack still applies.
#pragma once
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <string>
#include <vector>

namespace cpk_watch
{
    void OnRead(const std::filesystem::path& path, long long position, uint8_t* data, size_t size);

    // The files an archive on this phone holds in `folder` ("common/render/symbol/coach").
    std::vector<std::string> NamesIn(const std::filesystem::path& archive, const std::string& folder);
}
