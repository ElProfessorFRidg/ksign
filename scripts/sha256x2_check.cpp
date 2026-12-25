// Checks Zsign's two-at-a-time SHA-256 (ARM only) against the reference
// implementation given in Reference(), and prints the speed of both.
#include "sha256x2.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <chrono>
#include <vector>

#ifndef ZSIGN_SHA256_X2
#error "Build this for arm64 with the SHA-2 instructions"
#endif

#ifdef __APPLE__
#include <CommonCrypto/CommonDigest.h>
static void Reference(const uint8_t* data, size_t size, uint8_t* hash) { CC_SHA256(data, (CC_LONG)size, hash); }
#else
#include <openssl/sha.h>
static void Reference(const uint8_t* data, size_t size, uint8_t* hash) { SHA256(data, size, hash); }
#endif

int main(int argc, char** argv)
{
	std::vector<uint8_t> data(1 << 20);
	uint32_t x = 1;
	for (uint8_t& byte : data) {
		x = x * 1664525 + 1013904223;
		byte = (uint8_t)(x >> 24);
	}
	uint8_t a[32], b[32], c[32], d[32];
	for (size_t size = 0; size <= 4200; size += (size < 300 || size > 4000) ? 1 : 97) {
		const uint8_t *p = data.data() + 1, *q = data.data() + 5000;
		SHA256x2(p, q, size, a, b);
		Reference(p, size, c);
		Reference(q, size, d);
		if (memcmp(a, c, 32) || memcmp(b, d, 32)) {
			printf("SHA-256 by two differs for %zu bytes\n", size);
			return 1;
		}
	}
	const int rounds = argc > 1 ? atoi(argv[1]) : 200; // 1 MB each
	auto time = [&](auto fn) {
		auto start = std::chrono::steady_clock::now();
		for (int round = 0; round < rounds; round++) {
			for (size_t at = 0; at < data.size(); at += 8192) fn(data.data() + at);
		}
		std::chrono::duration<double> seconds = std::chrono::steady_clock::now() - start;
		return (double)rounds * data.size() / 1e9 / seconds.count();
	};
	double two = time([&](const uint8_t* p) { SHA256x2(p, p + 4096, 4096, a, b); });
	double one = time([&](const uint8_t* p) { Reference(p, 4096, a); Reference(p + 4096, 4096, b); });
	printf("SHA-256 by two: same hashes, %.2f GB/s per core (%.2f GB/s one page at a time)\n", two, one);
	return 0;
}
