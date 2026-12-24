// A mod archive's PC-made stadium tables are turned into the title's byte order as they are
// read (runtime/cpk_watch.cpp), and nothing else is touched. The archive is a small one made
// here, with the scrambled column names the real packs have.
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>
#include "cpk_watch.h"

namespace
{
    using Bytes = std::vector<uint8_t>;
    int failures = 0;

    void Check(bool good, const char* what)
    {
        if (!good) { failures++; std::printf("FAIL: %s\n", what); }
    }

    void Be(Bytes& out, uint64_t value, int width) { for (int i = width - 1; i >= 0; i--) out.push_back(uint8_t(value >> (i * 8))); }

    struct Column { std::string name; uint8_t type; };
    Bytes Table(const std::vector<Column>& columns, const std::vector<std::vector<uint64_t>>& rows, std::string strings, bool scramble)
    {
        Bytes cols, cells;
        for (const Column& c : columns)
        {
            const size_t at = strings.size();
            strings += c.name + '\0';
            cols.push_back(uint8_t(0x50 | c.type));
            Be(cols, (scramble && c.name != "FileOffset") ? 0x70000000u + at : at, 4);
        }
        const auto width = [](uint8_t type) { return type == 6 ? 8 : 4; };
        uint32_t rowLength = 0;
        for (const Column& c : columns) rowLength += uint32_t(width(c.type));
        for (const auto& row : rows)
            for (size_t c = 0; c < columns.size(); c++) Be(cells, row[c], width(columns[c].type));
        const uint32_t rowsAt = uint32_t(24 + cols.size()), stringsAt = uint32_t(rowsAt + cells.size());
        const uint32_t total = uint32_t(stringsAt + strings.size());
        Bytes out{ '@', 'U', 'T', 'F' };
        Be(out, total, 4); Be(out, rowsAt, 4); Be(out, stringsAt, 4); Be(out, total, 4); Be(out, 0, 4);
        Be(out, columns.size(), 2); Be(out, rowLength, 2); Be(out, rows.size(), 4);
        out.insert(out.end(), cols.begin(), cols.end());
        out.insert(out.end(), cells.begin(), cells.end());
        out.insert(out.end(), strings.begin(), strings.end());
        return out;
    }
    Bytes Chunk(const char* magic, const Bytes& table)
    {
        Bytes out(magic, magic + 4);
        out.resize(16);
        for (int i = 0; i < 8; i++) out[8 + size_t(i)] = uint8_t(uint64_t(table.size()) >> (i * 8));
        out.insert(out.end(), table.begin(), table.end());
        return out;
    }
}

int main()
{
    const Bytes pcList{ 2, 0, 0, 0, 1, 0, 0, 0, 0x30, 0, 0, 0 }, list{ 0, 0, 0, 2, 0, 0, 0, 1, 0, 0, 0, 0x30 };
    const Bytes pcEdit{ 1, 0, 0, 0, 0, 4, 0, 5, 5, 0, 0, 0, 2, 0, 0, 0, 0, 2, 0, 1, 8, 0, 0, 0 };
    const Bytes edit{ 0, 0, 0, 1, 0, 4, 0, 5, 5, 0, 0, 0, 0, 0, 0, 2, 0, 2, 0, 1, 8, 0, 0, 0 };

    const std::string strings = std::string("common/etc") + '\0' + "data_st_list.bin" + '\0' + "StadiumEditParam.bin" + '\0' + "other.bin" + '\0';
    const auto at = [&](const char* s) { return uint64_t(strings.find(s)); };
    const uint64_t kToc = 2048, kContent = 8192;
    for (const bool scramble : { true, false })
    {
        const std::string path = scramble ? "/x/Mods/a.cpk" : "/x/Mods/b.cpk";
        Bytes head = Chunk("CPK ", Table({ { "ContentOffset", 6 }, { "TocOffset", 6 }, { "TocSize", 6 } }, { { kContent, kToc, 1024 } }, "", false));
        cpk_watch::OnRead(path, 0, head.data(), head.size());
        const auto offset = [&](uint64_t n) { return kContent + n * 512 - kToc; };
        Bytes toc = Chunk("TOC ", Table({ { "DirName", 0xA }, { "FileName", 0xA }, { "FileSize", 4 }, { "ExtractSize", 4 }, { "FileOffset", 6 } },
            { { at("common/etc"), at("data_st_list.bin"), pcList.size(), pcList.size(), offset(0) },
              { at("common/etc"), at("StadiumEditParam.bin"), pcEdit.size(), pcEdit.size(), offset(1) },
              { at("common/etc"), at("other.bin"), pcList.size(), pcList.size(), offset(2) } }, strings, scramble));
        const Bytes tocBefore = toc;
        cpk_watch::OnRead(path, (long long)kToc, toc.data(), toc.size());
        Check(toc == tocBefore, "the table of contents is left alone");

        const auto read = [&](uint64_t n, Bytes bytes) { cpk_watch::OnRead(path, (long long)(kContent + n * 512), bytes.data(), bytes.size()); return bytes; };
        Check(read(0, pcList) == list, "a PC stadium list is turned round");
        Check(read(0, pcList) == list, "and again when it is read again");
        Check(read(0, list) == list, "the title's own list is left alone");
        Check(read(1, pcEdit) == edit, "a PC stadium edit table is turned round");
        Check(read(1, edit) == edit, "the title's own edit table is left alone");
        Check(read(2, pcList) == pcList, "another file is left alone");
        Check(read(0, Bytes(pcList.begin(), pcList.begin() + 8)) == Bytes(pcList.begin(), pcList.begin() + 8), "a part of the list is left alone");
        Bytes wide(512, 0xEE);
        wide.insert(wide.end(), pcEdit.begin(), pcEdit.end());
        const Bytes got = read(0, wide);
        Check(std::equal(edit.begin(), edit.end(), got.begin() + 512), "an entry inside a longer read is found");
    }
    std::printf(failures ? "%d failures\n" : "all good\n", failures);
    return failures != 0;
}
