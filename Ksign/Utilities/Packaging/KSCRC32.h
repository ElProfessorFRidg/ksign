//
//  KSCRC32.h
//  Ksign
//

#ifndef KSCRC32_h
#define KSCRC32_h

#include <stddef.h>
#include <stdint.h>

/// CRC-32 as used by ZIP (same result as zlib's crc32). Uses the ARMv8 CRC32
/// instructions when the CPU has them (every iOS 16 device), zlib otherwise.
uint32_t ks_crc32(uint32_t crc, const void *data, size_t length);

#endif
