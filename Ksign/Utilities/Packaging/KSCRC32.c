//
//  KSCRC32.c
//  Ksign
//

#include "KSCRC32.h"
#include "libdeflate/libdeflate.h"
#include <zlib.h>

uint32_t ks_crc32(uint32_t crc, const void *data, size_t length) {
	// libdeflate restarts from 0 when given a NULL buffer.
	return length ? libdeflate_crc32(crc, data, length) : crc;
}

uint32_t ks_crc32_combine(uint32_t first, uint32_t second, uint64_t second_length) {
	return (uint32_t)crc32_combine(first, second, (z_off_t)second_length);
}
