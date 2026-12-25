#pragma once
#include <stddef.h>
#include <stdint.h>

// SHA-256 of two messages of the same size at the same time.
//
// Every round of SHA-256 waits for the one before, so one message leaves the
// SHA unit of the CPU idle most of the time. The pages of a binary are separate
// messages: the rounds of a second page fill the gaps of the first.
//
// Only built for ARM processors with the SHA-2 instructions, which every
// device with iOS 16 has. `ZSHA::Pages256` falls back to one page at a time.
#if defined(__aarch64__) && (defined(__ARM_FEATURE_SHA2) || defined(__ARM_FEATURE_CRYPTO))
#define ZSIGN_SHA256_X2 1

void SHA256x2(const uint8_t* data1, const uint8_t* data2, size_t size, uint8_t* hash1, uint8_t* hash2);
#endif
