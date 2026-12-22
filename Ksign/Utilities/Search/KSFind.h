//
//  KSFind.h
//  Ksign
//

#ifndef KSFind_h
#define KSFind_h

#include <stddef.h>
#include <stdint.h>

/// First occurrence of `needle` in `haystack`, or NULL. Same result as
/// memmem, whose speed depends on the system: this one compares 64 bytes at
/// a time, against the first and last byte of the needle.
const uint8_t *_Nullable ks_find(const uint8_t *_Nonnull haystack, size_t length,
								 const uint8_t *_Nonnull needle, size_t needle_length);

#endif
