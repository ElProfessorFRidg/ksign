//
//  KSDeflate.h
//  Ksign
//

#ifndef KSDeflate_h
#define KSDeflate_h

#include <stdbool.h>
#include <stddef.h>

/// Room ks_deflate_part needs for `length` bytes.
size_t ks_deflate_bound(size_t length);

/// Compresses one part of a file as raw deflate data. Parts are compressed on
/// several cores, then joined: the result is one valid deflate stream.
///
/// `data` points at the part itself; the `history` bytes before it (32 KB at
/// most) belong to the previous part and are only used to find repetitions.
/// `last` ends the stream. `level` goes from 1 to 9.
/// Returns the compressed size, 0 on failure.
size_t ks_deflate_part(const void *data, size_t length, size_t history, bool last, int level,
					   void *out, size_t capacity);

#endif
