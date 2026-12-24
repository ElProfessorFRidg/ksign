//
//  KSCRC32.h
//  Ksign
//

#ifndef KSCRC32_h
#define KSCRC32_h

#include <stddef.h>
#include <stdint.h>

/// CRC-32 as used by ZIP (same result as zlib's crc32). libdeflate folds many
/// bytes at once with the carry-less multiplication of the CPU (PMULL).
uint32_t ks_crc32(uint32_t crc, const void *data, size_t length);

/// The CRC-32 of two joined parts, from the CRC-32 of each: parts of a file are
/// checksummed on several cores.
uint32_t ks_crc32_combine(uint32_t first, uint32_t second, uint64_t second_length);

#endif
