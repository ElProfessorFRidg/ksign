//
//  KSUnzip.h
//  Ksign
//

#ifndef KSUnzip_h
#define KSUnzip_h

#include <stddef.h>

/// Results of ks_unzip.
enum {
	KS_UNZIP_OK = 0,
	/// Reading or writing failed (disk full, missing file…). errno is in the message.
	KS_UNZIP_IO = -1,
	/// The archive uses something this extractor does not handle (encryption,
	/// a compression method other than store/deflate, multi-disk). Use another extractor.
	KS_UNZIP_UNSUPPORTED = -2,
	/// The archive is damaged: bad structure, bad CRC, or a path leaving the destination.
	KS_UNZIP_CORRUPT = -3,
	KS_UNZIP_CANCELLED = -4,
};

/// Called with the fraction of uncompressed bytes written, at most once per
/// percent, from whichever worker thread crosses the step (never two at once).
typedef void (*ks_unzip_progress_fn)(void *context, double fraction);

/// Extracts a ZIP archive (an IPA) into `destination`, which must exist.
///
/// The archive is memory-mapped and its central directory parsed once; files
/// are then inflated by `threads` workers in parallel, largest first, each
/// with its own decompressor and output buffer. Every file is checked against
/// its CRC-32. Unix permissions and symlinks are kept; `__MACOSX` is skipped;
/// paths that would leave `destination` are rejected.
///
/// `cancel` may be NULL; set `*cancel` non-zero from another thread to stop.
/// On failure `message` (if not NULL) receives a short English description.
int ks_unzip(const char *archive,
			 const char *destination,
			 int threads,
			 ks_unzip_progress_fn progress,
			 void *context,
			 const volatile int *cancel,
			 char *message,
			 size_t message_length);

#endif
