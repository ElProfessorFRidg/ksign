//
//  KSDeflate.c
//  Ksign
//

#include "KSDeflate.h"
#include "libdeflate/libdeflate.h"

#include <stdint.h>
#include <string.h>
#include <zlib.h>

size_t ks_deflate_bound(size_t length) {
	// Stored blocks at worst, plus the empty block that ends a part.
	return length + length / 1000 + 1024;
}

size_t ks_deflate_part(const void *data, size_t length, size_t history, bool last, int level,
					   void *out, size_t capacity) {
	if (last && history == 0) {
		// The whole file in one part, as most are: libdeflate, faster than zlib.
		struct libdeflate_compressor *compressor = libdeflate_alloc_compressor(level);
		if (!compressor) return 0;
		size_t size = libdeflate_deflate_compress(compressor, data, length, out, capacity);
		libdeflate_free_compressor(compressor);
		return size;
	}

	z_stream stream;
	memset(&stream, 0, sizeof stream);
	if (length > UINT32_MAX || capacity > UINT32_MAX) return 0;
	if (deflateInit2(&stream, level, Z_DEFLATED, -MAX_WBITS, 9, Z_DEFAULT_STRATEGY) != Z_OK) return 0;
	const Bytef *start = data;
	size_t size = 0;
	if (history == 0 || deflateSetDictionary(&stream, start - history, (uInt)history) == Z_OK) {
		stream.next_in = (Bytef *)start;
		stream.avail_in = (uInt)length;
		stream.next_out = out;
		stream.avail_out = (uInt)capacity;
		// A sync flush ends on a whole byte, where the next part can start.
		int result = deflate(&stream, last ? Z_FINISH : Z_SYNC_FLUSH);
		if (stream.avail_in == 0 && stream.avail_out > 0 && result == (last ? Z_STREAM_END : Z_OK)) {
			size = capacity - stream.avail_out;
		}
	}
	deflateEnd(&stream);
	return size;
}
