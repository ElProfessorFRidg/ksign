//
//  KSFind.c
//  Ksign
//

#include "KSFind.h"
#include <string.h>

// Compiler vectors: NEON on devices, SSE2 where the checks run on x86.
typedef uint8_t v16 __attribute__((vector_size(16)));

static inline v16 load(const uint8_t *p) {
	v16 v;
	memcpy(&v, p, sizeof v);
	return v;
}

static inline int any(v16 v) {
	uint64_t half[2];
	memcpy(half, &v, sizeof half);
	return (half[0] | half[1]) != 0;
}

const uint8_t *ks_find(const uint8_t *haystack, size_t length, const uint8_t *needle, size_t needle_length) {
	if (needle_length == 0) return haystack;
	if (needle_length > length) return NULL;
	const uint8_t first = needle[0], last = needle[needle_length - 1];
	if (needle_length == 1) return memchr(haystack, first, length);

	// Positions where a match can start; reading `last` stays in the haystack.
	const size_t starts = length - needle_length + 1;
	const size_t offset = needle_length - 1;
	const v16 firsts = first - (v16){0}, lasts = last - (v16){0};
	size_t i = 0;
	for (; i + 64 <= starts; i += 64) {
		const uint8_t *a = haystack + i, *b = a + offset;
		v16 m0 = (v16)(load(a) == firsts) & (v16)(load(b) == lasts);
		v16 m1 = (v16)(load(a + 16) == firsts) & (v16)(load(b + 16) == lasts);
		v16 m2 = (v16)(load(a + 32) == firsts) & (v16)(load(b + 32) == lasts);
		v16 m3 = (v16)(load(a + 48) == firsts) & (v16)(load(b + 48) == lasts);
		if (__builtin_expect(!any(m0 | m1 | m2 | m3), 1)) continue;
		for (size_t j = 0; j < 64; j++) {
			if (a[j] == first && b[j] == last && memcmp(a + j, needle, needle_length) == 0) return a + j;
		}
	}
	for (; i < starts; i++) {
		if (haystack[i] == first && haystack[i + offset] == last && memcmp(haystack + i, needle, needle_length) == 0) return haystack + i;
	}
	return NULL;
}
