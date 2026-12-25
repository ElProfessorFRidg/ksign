#include "sha256x2.h"

#ifdef ZSIGN_SHA256_X2

#include <arm_neon.h>
#include <string.h>

namespace {

alignas(16) const uint32_t K[64] = {
	0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
	0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
	0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
	0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
	0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
	0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
	0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
	0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};

const uint32_t kStart[8] = {
	0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
};

struct State
{
	uint32x4_t abcd, efgh;
};

inline uint32x4_t Load(const uint8_t* p)
{
	return vreinterpretq_u32_u8(vrev32q_u8(vld1q_u8(p)));
}

// Four rounds of both messages, side by side.
#define ROUNDS(i, wa, wb)                                      \
	{                                                          \
		const uint32x4_t k = vld1q_u32(K + (i));               \
		const uint32x4_t ka = vaddq_u32(wa, k);                \
		const uint32x4_t kb = vaddq_u32(wb, k);                \
		const uint32x4_t ta = a.abcd, tb = b.abcd;             \
		a.abcd = vsha256hq_u32(a.abcd, a.efgh, ka);            \
		b.abcd = vsha256hq_u32(b.abcd, b.efgh, kb);            \
		a.efgh = vsha256h2q_u32(a.efgh, ta, ka);               \
		b.efgh = vsha256h2q_u32(b.efgh, tb, kb);               \
	}

// The next four words of both message schedules.
#define SCHEDULE(w0, w1, w2, w3)                                                  \
	a##w0 = vsha256su1q_u32(vsha256su0q_u32(a##w0, a##w1), a##w2, a##w3);         \
	b##w0 = vsha256su1q_u32(vsha256su0q_u32(b##w0, b##w1), b##w2, b##w3);

inline void Blocks(State& sa, State& sb, const uint8_t* p, const uint8_t* q, size_t blocks)
{
	State a = sa, b = sb;
	for (; blocks > 0; blocks--, p += 64, q += 64) {
		const State a0 = a, b0 = b;
		uint32x4_t aw0 = Load(p), aw1 = Load(p + 16), aw2 = Load(p + 32), aw3 = Load(p + 48);
		uint32x4_t bw0 = Load(q), bw1 = Load(q + 16), bw2 = Load(q + 32), bw3 = Load(q + 48);

		ROUNDS(0, aw0, bw0);
		ROUNDS(4, aw1, bw1);
		ROUNDS(8, aw2, bw2);
		ROUNDS(12, aw3, bw3);
#define SIXTEEN(i)                 \
		SCHEDULE(w0, w1, w2, w3);  \
		ROUNDS(i, aw0, bw0);       \
		SCHEDULE(w1, w2, w3, w0);  \
		ROUNDS(i + 4, aw1, bw1);   \
		SCHEDULE(w2, w3, w0, w1);  \
		ROUNDS(i + 8, aw2, bw2);   \
		SCHEDULE(w3, w0, w1, w2);  \
		ROUNDS(i + 12, aw3, bw3);
		SIXTEEN(16)
		SIXTEEN(32)
		SIXTEEN(48)
#undef SIXTEEN

		a.abcd = vaddq_u32(a.abcd, a0.abcd);
		b.abcd = vaddq_u32(b.abcd, b0.abcd);
		a.efgh = vaddq_u32(a.efgh, a0.efgh);
		b.efgh = vaddq_u32(b.efgh, b0.efgh);
	}
	sa = a;
	sb = b;
}

inline void Store(const State& s, uint8_t* hash)
{
	vst1q_u8(hash, vrev32q_u8(vreinterpretq_u8_u32(s.abcd)));
	vst1q_u8(hash + 16, vrev32q_u8(vreinterpretq_u8_u32(s.efgh)));
}

}

void SHA256x2(const uint8_t* data1, const uint8_t* data2, size_t size, uint8_t* hash1, uint8_t* hash2)
{
	State a = { vld1q_u32(kStart), vld1q_u32(kStart + 4) };
	State b = a;
	const size_t blocks = size / 64, rest = size % 64;
	Blocks(a, b, data1, data2, blocks);

	// The end of both messages: 0x80, zeros, the size in bits.
	uint8_t tail1[128] = { 0 }, tail2[128] = { 0 };
	const size_t tail = rest < 56 ? 64 : 128;
	memcpy(tail1, data1 + blocks * 64, rest);
	memcpy(tail2, data2 + blocks * 64, rest);
	tail1[rest] = tail2[rest] = 0x80;
	const uint64_t bits = (uint64_t)size * 8;
	for (int i = 0; i < 8; i++) {
		tail1[tail - 1 - i] = tail2[tail - 1 - i] = (uint8_t)(bits >> (8 * i));
	}
	Blocks(a, b, tail1, tail2, tail / 64);

	Store(a, hash1);
	Store(b, hash2);
}

#endif
