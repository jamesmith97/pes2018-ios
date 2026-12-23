#pragma once
#include <cstddef>
#include <cstdint>

// Player models made for the PC version. A "MODEL" file is the same on both, except
// that the PC's numbers are little-endian; the Xbox 360 title reads them as big-endian,
// takes offsets and counts from nonsense, and writes over other memory.
enum class PcModel { NotOne, Converted, Damaged };

// Turns a little-endian MODEL file into the title's byte order, in place. NotOne:
// nothing to do (not touched). Damaged: a PC model whose tables lead outside the file
// (not touched).
PcModel ConvertPcModel(uint8_t* data, size_t size);
