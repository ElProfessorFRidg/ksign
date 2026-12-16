//
//  KSCRC32.c
//  Ksign
//

#include "KSCRC32.h"
#include <string.h>
#include <zlib.h>

#if defined(__aarch64__)
#include <arm_acle.h>
#include <sys/sysctl.h>

__attribute__((target("crc")))
static uint32_t ks_crc32_arm(uint32_t crc, const uint8_t *p, size_t n) {
	crc = ~crc;
	while (n > 0 && ((uintptr_t)p & 7) != 0) {
		crc = __crc32b(crc, *p++);
		n--;
	}
	// Four independent loads per iteration keep the load units busy; the
	// CRC instruction itself has one result per cycle.
	while (n >= 32) {
		uint64_t a, b, c, d;
		memcpy(&a, p, 8);
		memcpy(&b, p + 8, 8);
		memcpy(&c, p + 16, 8);
		memcpy(&d, p + 24, 8);
		crc = __crc32d(crc, a);
		crc = __crc32d(crc, b);
		crc = __crc32d(crc, c);
		crc = __crc32d(crc, d);
		p += 32;
		n -= 32;
	}
	while (n >= 8) {
		uint64_t a;
		memcpy(&a, p, 8);
		crc = __crc32d(crc, a);
		p += 8;
		n -= 8;
	}
	while (n > 0) {
		crc = __crc32b(crc, *p++);
		n--;
	}
	return ~crc;
}

static int ks_has_arm_crc(void) {
	static int cached = -1;
	if (cached < 0) {
		int value = 0;
		size_t size = sizeof(value);
		cached = (sysctlbyname("hw.optional.armv8_crc32", &value, &size, NULL, 0) == 0 && value != 0) ? 1 : 0;
	}
	return cached;
}
#endif

uint32_t ks_crc32(uint32_t crc, const void *data, size_t length) {
	const uint8_t *p = (const uint8_t *)data;
#if defined(__aarch64__)
	if (ks_has_arm_crc()) {
		return ks_crc32_arm(crc, p, length);
	}
#endif
	// zlib takes a 32-bit length.
	uLong value = crc;
	while (length > 0) {
		uInt chunk = length > 0x40000000 ? 0x40000000 : (uInt)length;
		value = crc32(value, p, chunk);
		p += chunk;
		length -= chunk;
	}
	return (uint32_t)value;
}
