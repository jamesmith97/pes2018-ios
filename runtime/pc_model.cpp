#include "pc_model.h"

#include <cstring>
#include <vector>

namespace
{
    // The file as the PC wrote it, and the converted copy. Everything is 32-bit words
    // but for the runs named below: 16-bit indices, and text.
    struct Model
    {
        const uint8_t* in;
        size_t size;
        std::vector<uint8_t> out;
        bool good = true;

        bool Has(uint64_t at, uint64_t length) { return good = good && at + length <= size; }

        uint32_t U32(uint64_t at)
        {
            if (!Has(at, 4)) return 0;
            return uint32_t(in[at]) | uint32_t(in[at + 1]) << 8 | uint32_t(in[at + 2]) << 16 | uint32_t(in[at + 3]) << 24;
        }

        void Swap(uint64_t at, uint64_t length, unsigned width)
        {
            if (!Has(at, length)) return;
            for (uint64_t i = 0; i + width <= length; i += width)
                for (unsigned b = 0; b < width; b++) out[at + i + b] = in[at + i + width - 1 - b];
        }

        void Text(uint64_t at)
        {
            for (; Has(at, 1); at++)
            {
                out[at] = in[at];
                if (!in[at]) return;
            }
        }
    };

    // A list is { header size, count, ... }; no real model comes near this many.
    constexpr uint32_t kMostEntries = 4096;

    // Bytes for one value of each vertex type: two, three, four floats, a 3x4 matrix,
    // four packed bytes (a word on both sides).
    uint32_t TypeSize(uint32_t type)
    {
        switch (type)
        {
        case 1: return 2;
        case 4: return 8;
        case 5: return 12;
        case 6: return 16;
        case 7: return 48;
        case 8: case 9: return 4;
        default: return 0;
        }
    }
}

PcModel ConvertPcModel(uint8_t* data, size_t size)
{
    static constexpr uint8_t kHead[12] = { 'M', 'O', 'D', 'E', 'L', 0, 0, 0, 0x10, 0, 0, 0 };
    if (size < 0x50 || std::memcmp(data, kHead, sizeof kHead) != 0) return PcModel::NotOne;

    Model m{ data, size, std::vector<uint8_t>(data, data + size) };
    m.Swap(8, (size - 8) & ~size_t(3), 4);
    m.Swap(0xC, 4, 2);
    // Which console it is for: 9 on the PC's; the Xbox 360's own have
    // 20 00 00 00 (all 1,164 in the title's files that were looked at).
    static constexpr uint8_t kXbox360[4] = { 0x20, 0, 0, 0 };
    std::memcpy(&m.out[0x10], kXbox360, sizeof kXbox360);

    const auto count = [&m](uint64_t list)
    {
        const uint32_t n = m.U32(list + 4);
        if (n > kMostEntries) m.good = false;
        return m.good ? n : 0;
    };

    // The directory: eleven sections, their offsets from the directory itself.
    constexpr uint64_t kDirectory = 0x18;
    if (m.U32(kDirectory) != 0xC || m.U32(kDirectory + 4) != 11) return PcModel::Damaged;
    uint64_t section[11];
    for (int i = 0; i < 11; i++) section[i] = kDirectory + m.U32(kDirectory + 0xC + 4 * i);

    // Section 0, the bones: matrices, and 16-bit bone numbers for each mesh.
    for (uint32_t i = 0, n = count(section[0]); i < n && m.good; i++)
    {
        const uint64_t table = section[0] + m.U32(section[0] + 0xC + 4 * i);
        for (uint32_t k = 0, entries = count(table); k < entries && m.good; k++)
        {
            const uint64_t entry = table + 0x10 + 12 * k;
            if (m.U32(entry + 4) == 1) m.Swap(table + m.U32(entry), uint64_t(m.U32(entry + 8)) * 2, 2);
        }
    }

    // Section 1, the meshes: for each its vertex streams and its 16-bit indices. An
    // edited model keeps them after the end, at any alignment. Offsets are from the
    // section.
    const uint64_t meshes = section[1];
    for (uint32_t i = 0, n = count(meshes); i < n && m.good; i++)
    {
        const uint64_t mesh = meshes + 0xC + 0x14 * i;
        const uint64_t groups = meshes + m.U32(mesh + 4), indices = meshes + m.U32(mesh + 8);
        for (uint32_t g = 0, n2 = count(groups); g < n2 && m.good; g++)
        {
            const uint64_t group = meshes + m.U32(groups + 0xC + 4 * g);
            for (uint32_t k = 0, streams = count(group); k < streams && m.good; k++)
            {
                const uint64_t stream = group + 0x14 + 0x14 * k;
                const uint32_t width = TypeSize(m.U32(stream + 8));
                if (!width) return PcModel::Damaged;
                m.Swap(meshes + m.U32(stream), uint64_t(m.U32(stream + 12)) * width, width == 2 ? 2 : 4);
            }
        }
        for (uint32_t k = 0, runs = count(indices); k < runs && m.good; k++)
        {
            const uint64_t run = indices + 0xC + 0x18 * k;
            if (m.U32(run + 4) != 1) return PcModel::Damaged;
            m.Swap(meshes + m.U32(run), uint64_t(m.U32(run + 12)) * 2, 2);
        }
    }

    // Sections 2, 5 and 6, names: of the materials, the bones and the shaders. Last, as
    // text is copied as it is.
    for (const int i : { 2, 5, 6 })
    {
        const uint32_t stride = m.U32(section[i] + 8);
        if (stride < 4 || stride > 64) return PcModel::Damaged;
        for (uint32_t k = 0, n = count(section[i]); k < n && m.good; k++)
            m.Text(section[i] + m.U32(section[i] + 0xC + uint64_t(stride) * k));
    }

    if (!m.good) return PcModel::Damaged;
    std::memcpy(data, m.out.data(), size);
    return PcModel::Converted;
}
