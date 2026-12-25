//
//  KSUnzip.c
//  Ksign
//
//  Parallel ZIP extractor for IPAs. See KSUnzip.h.
//
//  Why it is fast:
//  - the archive is mapped, never copied: stored files go straight from the
//    mapping to write(), deflated ones are inflated from it;
//  - libdeflate inflates whole files in one call, two to three times faster
//    than zlib. A big file is inflated straight into its mapped output: it is
//    never copied, and its pages belong to the file, not to the app's memory;
//  - the central directory is parsed once, then files are spread over all
//    cores, largest first, so one big binary does not finish last alone;
//  - each worker keeps one decompressor and one output buffer for the whole run;
//  - every path is opened relative to the destination folder (openat), so no
//    path strings are built, and parent folders are created once up front;
//  - CRC-32 runs on the carry-less multiplication of the CPU (ks_crc32).
//

#include "KSUnzip.h"
#include "KSCRC32.h"
#include "libdeflate/libdeflate.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define KS_OUT_BUFFER (1024 * 1024) // bigger files are inflated into a mapping
#define KS_MAX_THREADS 16
#define KS_MAX_LINK 4096

enum { KIND_FILE, KIND_DIR, KIND_LINK };

typedef struct {
	uint64_t data;   // offset of the file's bytes in the archive
	uint64_t csize;
	uint64_t usize;
	uint32_t crc;
	uint16_t method; // 0 stored, 8 deflated
	uint16_t mode;   // permission bits
	uint8_t kind;
	char *path;      // relative to the destination, NUL-terminated
} ks_entry;

typedef struct {
	const uint8_t *base;
	int dir;
	ks_entry **files;
	size_t count;
	atomic_size_t next;
	atomic_int status;
	char *message;
	size_t message_length;
	uint64_t total;
	atomic_uint_fast64_t done;
	atomic_int reported; // last percent reported
	atomic_flag reporting;
	ks_unzip_progress_fn progress;
	void *context;
	const volatile int *cancel;
} ks_job;

static inline uint16_t rd16(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }
static inline uint32_t rd32(const uint8_t *p) {
	return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}
static inline uint64_t rd64(const uint8_t *p) { return rd32(p) | (uint64_t)rd32(p + 4) << 32; }

static void set_message(char *message, size_t length, const char *format, va_list args) {
	if (message && length) vsnprintf(message, length, format, args);
}

static int fail(char *message, size_t length, int code, const char *format, ...) {
	va_list args;
	va_start(args, format);
	set_message(message, length, format, args);
	va_end(args);
	return code;
}

/// First error wins; the others are dropped.
static void job_fail(ks_job *job, int code, const char *format, ...) {
	int expected = KS_UNZIP_OK;
	if (!atomic_compare_exchange_strong(&job->status, &expected, code)) return;
	va_list args;
	va_start(args, format);
	set_message(job->message, job->message_length, format, args);
	va_end(args);
}

static inline bool job_stopped(ks_job *job) {
	if (atomic_load_explicit(&job->status, memory_order_relaxed) != KS_UNZIP_OK) return true;
	if (job->cancel && *job->cancel) {
		job_fail(job, KS_UNZIP_CANCELLED, "Cancelled");
		return true;
	}
	return false;
}

static void job_advance(ks_job *job, uint64_t bytes) {
	if (!job->progress || !job->total) return;
	uint64_t done = atomic_fetch_add_explicit(&job->done, bytes, memory_order_relaxed) + bytes;
	int percent = (int)(done * 100 / job->total);
	if (percent <= atomic_load_explicit(&job->reported, memory_order_relaxed)) return;
	// One caller at a time; a step skipped here is covered by the next one.
	if (atomic_flag_test_and_set(&job->reporting)) return;
	if (percent > atomic_load(&job->reported)) {
		atomic_store(&job->reported, percent);
		job->progress(job->context, (double)done / (double)job->total);
	}
	atomic_flag_clear(&job->reporting);
}

static bool write_all(int fd, const uint8_t *data, size_t length) {
	while (length) {
		ssize_t written = write(fd, data, length > (size_t)INT_MAX ? (size_t)INT_MAX : length);
		if (written < 0) {
			if (errno == EINTR) continue;
			return false;
		}
		data += written;
		length -= (size_t)written;
	}
	return true;
}

/// Creates `path` and its missing parents below `dir`. One syscall when the
/// parent already exists, which is the usual case.
static int make_dirs(int dir, char *path) {
	if (mkdirat(dir, path, 0755) == 0 || errno == EEXIST) return 0;
	if (errno != ENOENT) return -1;
	char *slash = strrchr(path, '/');
	if (!slash) return -1;
	*slash = 0;
	int result = make_dirs(dir, path);
	*slash = '/';
	if (result) return result;
	return (mkdirat(dir, path, 0755) == 0 || errno == EEXIST) ? 0 : -1;
}

/// Rejects names that could land outside the destination: absolute paths,
/// `..` components, NUL bytes. Drops `./` components and doubled slashes.
static bool clean_path(const uint8_t *name, size_t length, char *out) {
	if (!length || name[0] == '/' || memchr(name, 0, length)) return false;
	size_t o = 0, i = 0;
	while (i < length) {
		size_t start = i;
		while (i < length && name[i] != '/') i++;
		size_t part = i - start;
		if (part == 2 && name[start] == '.' && name[start + 1] == '.') return false;
		if (part && !(part == 1 && name[start] == '.')) {
			if (o) out[o++] = '/';
			memcpy(out + o, name + start, part);
			o += part;
		}
		i++; // skip '/'
	}
	out[o] = 0;
	return o > 0;
}

/// Names must be valid UTF-8 to be created on APFS. Old Windows tools write
/// other encodings; those archives go to an extractor that converts them.
static bool valid_utf8(const uint8_t *s, size_t length) {
	size_t i = 0;
	while (i < length) {
		uint8_t c = s[i];
		if (c < 0x80) { i++; continue; }
		size_t more = (c & 0xE0) == 0xC0 ? 1 : (c & 0xF0) == 0xE0 ? 2 : (c & 0xF8) == 0xF0 ? 3 : 0;
		if (!more || c == 0xC0 || c == 0xC1 || c > 0xF4 || i + more >= length) return false;
		for (size_t k = 1; k <= more; k++) if ((s[i + k] & 0xC0) != 0x80) return false;
		i += more + 1;
	}
	return true;
}

/// True when a link at `path` pointing to `target` stays inside the destination.
static bool link_stays_inside(const char *path, const char *target) {
	if (!*target || target[0] == '/') return false;
	int depth = 0;
	for (const char *p = path; *p; p++) if (*p == '/') depth++; // folders above the link
	const char *p = target;
	while (*p) {
		const char *end = strchr(p, '/');
		size_t part = end ? (size_t)(end - p) : strlen(p);
		if (part == 2 && p[0] == '.' && p[1] == '.') {
			if (--depth < 0) return false;
		} else if (part && !(part == 1 && p[0] == '.')) {
			depth++;
		}
		p += part;
		if (*p == '/') p++;
	}
	return true;
}

/// Reserves `size` bytes for the file. Without it a full disk would only show
/// when the system writes the mapped pages back, too late to report it.
/// Returns 0, or an errno value.
static int reserve(int fd, uint64_t size) {
#ifdef __APPLE__
	fstore_t store = { .fst_flags = F_ALLOCATEALL, .fst_posmode = F_PEOFPOSMODE, .fst_offset = 0, .fst_length = (off_t)size };
	if (fcntl(fd, F_PREALLOCATE, &store) != 0) return errno;
	return ftruncate(fd, (off_t)size) == 0 ? 0 : errno;
#else
	return posix_fallocate(fd, 0, (off_t)size);
#endif
}

/// Inflates an entry into `out`, which holds exactly its size, and checks it.
static bool inflate_entry(ks_job *job, const ks_entry *e, struct libdeflate_decompressor *inflater, uint8_t *out) {
	size_t consumed = 0, produced = 0;
	enum libdeflate_result result = libdeflate_deflate_decompress_ex(
		inflater, job->base + e->data, (size_t)e->csize, out, (size_t)e->usize, &consumed, &produced);
	if (result != LIBDEFLATE_SUCCESS || produced != e->usize || ks_crc32(0, out, produced) != e->crc) {
		job_fail(job, KS_UNZIP_CORRUPT, "%s is damaged", e->path);
		return false;
	}
	return true;
}

static bool fail_write(ks_job *job, const ks_entry *e, int error) {
	job_fail(job, KS_UNZIP_IO, "Cannot write %s: %s", e->path, strerror(error));
	return false;
}

/// Writes one file to `fd`. Returns false after recording the error.
static bool extract_file(ks_job *job, const ks_entry *e, struct libdeflate_decompressor *inflater, uint8_t *buffer, int fd) {
	const uint8_t *src = job->base + e->data;

	if (e->method == 0) {
		uint32_t crc = 0;
		uint64_t left = e->usize;
		while (left) {
			if (job_stopped(job)) return false;
			size_t n = left > KS_OUT_BUFFER ? KS_OUT_BUFFER : (size_t)left;
			crc = ks_crc32(crc, src, n);
			if (!write_all(fd, src, n)) return fail_write(job, e, errno);
			src += n;
			left -= n;
			job_advance(job, n);
		}
		if (crc != e->crc) {
			job_fail(job, KS_UNZIP_CORRUPT, "%s is damaged", e->path);
			return false;
		}
		return true;
	}

	// Deflate cannot shrink data more than 1032 times: a size beyond that lies.
	// Checked before reserving the disk space.
	if (e->usize / 1032 > e->csize) {
		job_fail(job, KS_UNZIP_CORRUPT, "%s is damaged", e->path);
		return false;
	}

	if (e->usize <= KS_OUT_BUFFER) {
		if (!inflate_entry(job, e, inflater, buffer)) return false;
		if (!write_all(fd, buffer, (size_t)e->usize)) return fail_write(job, e, errno);
	} else {
		size_t size = (size_t)e->usize;
		int error = reserve(fd, e->usize);
		if (error == ENOSPC || error == EDQUOT || error == EFBIG) return fail_write(job, e, error);
		uint8_t *out = error ? MAP_FAILED : mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
		bool mapped = out != MAP_FAILED;
		if (!mapped) { // a volume that cannot do it: through memory
			out = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
			if (out == MAP_FAILED) return fail_write(job, e, errno);
		}
		bool ok = inflate_entry(job, e, inflater, out);
		if (ok && !mapped && !write_all(fd, out, size)) ok = fail_write(job, e, errno);
		munmap(out, size);
		if (!ok) return false;
	}
	job_advance(job, e->usize);
	return true;
}

typedef struct {
	ks_job *job;
} ks_worker_arg;

static void *worker(void *arg) {
	ks_job *job = ((ks_worker_arg *)arg)->job;
	uint8_t *buffer = malloc(KS_OUT_BUFFER);
	struct libdeflate_decompressor *inflater = libdeflate_alloc_decompressor();
	if (!buffer || !inflater) {
		job_fail(job, KS_UNZIP_IO, "Out of memory");
		goto out;
	}
	for (;;) {
		size_t index = atomic_fetch_add_explicit(&job->next, 1, memory_order_relaxed);
		if (index >= job->count || job_stopped(job)) break;
		ks_entry *e = job->files[index];
		// Readable too: big files are mapped.
		int fd = openat(job->dir, e->path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, e->mode);
		if (fd < 0) {
			job_fail(job, KS_UNZIP_IO, "Cannot create %s: %s", e->path, strerror(errno));
			break;
		}
		bool ok = extract_file(job, e, inflater, buffer, fd);
		if (close(fd) != 0 && ok) ok = fail_write(job, e, errno);
		if (!ok) break;
	}
out:
	libdeflate_free_decompressor(inflater);
	free(buffer);
	return NULL;
}

static int compare_size_descending(const void *a, const void *b) {
	uint64_t x = (*(ks_entry *const *)a)->usize, y = (*(ks_entry *const *)b)->usize;
	return x < y ? 1 : x > y ? -1 : 0;
}

/// Parses the central directory into `entries` (names stored in `names`).
static int parse(const uint8_t *base, uint64_t size, ks_entry **entries_out, size_t *count_out,
				 char **names_out, char *message, size_t message_length) {
	if (size < 22) return fail(message, message_length, KS_UNZIP_CORRUPT, "Not a ZIP archive");

	// End of central directory: the last 22 bytes plus a comment of up to 64 KB.
	const uint8_t *eocd = NULL;
	uint64_t lowest = size > 22 + 65535 ? size - 22 - 65535 : 0;
	for (uint64_t at = size - 22 + 1; at-- > lowest;) {
		const uint8_t *p = base + at;
		if (rd32(p) == 0x06054b50 && at + 22 + rd16(p + 20) <= size) { eocd = p; break; }
	}
	if (!eocd) return fail(message, message_length, KS_UNZIP_CORRUPT, "Not a ZIP archive");

	uint64_t count = rd16(eocd + 10), cd_size = rd32(eocd + 12), cd_offset = rd32(eocd + 16);
	bool multi_disk = rd16(eocd + 4) != 0 || rd16(eocd + 6) != 0;
	uint64_t eocd_at = (uint64_t)(eocd - base);
	if (eocd_at >= 20 && rd32(eocd - 20) == 0x07064b50) { // ZIP64 locator
		uint64_t z64 = rd64(eocd - 20 + 8);
		if (z64 + 56 > eocd_at || rd32(base + z64) != 0x06064b50)
			return fail(message, message_length, KS_UNZIP_CORRUPT, "Bad ZIP64 directory");
		const uint8_t *z = base + z64;
		multi_disk = rd32(z + 16) != 0 || rd32(z + 20) != 0;
		count = rd64(z + 32);
		cd_size = rd64(z + 40);
		cd_offset = rd64(z + 48);
		eocd_at = z64;
	}
	if (multi_disk) return fail(message, message_length, KS_UNZIP_UNSUPPORTED, "Split archives are not supported");
	if (cd_offset > eocd_at || cd_size > eocd_at - cd_offset)
		return fail(message, message_length, KS_UNZIP_UNSUPPORTED, "Unexpected archive layout");
	if (count > cd_size / 46) return fail(message, message_length, KS_UNZIP_CORRUPT, "Bad entry count");

	ks_entry *entries = calloc(count ? count : 1, sizeof *entries);
	char *names = malloc(cd_size + count + 1); // every name fits, plus a NUL each
	if (!entries || !names) {
		free(entries);
		free(names);
		return fail(message, message_length, KS_UNZIP_IO, "Out of memory");
	}

	const uint8_t *p = base + cd_offset, *end = p + cd_size;
	size_t kept = 0, used = 0;
	int code = KS_UNZIP_OK;
	for (uint64_t i = 0; i < count; i++) {
		if (end - p < 46 || rd32(p) != 0x02014b50) { code = KS_UNZIP_CORRUPT; break; }
		uint16_t made_by = rd16(p + 4), flags = rd16(p + 8), method = rd16(p + 10);
		uint32_t crc = rd32(p + 16);
		uint64_t csize = rd32(p + 20), usize = rd32(p + 24);
		uint16_t name_length = rd16(p + 28), extra_length = rd16(p + 30), comment_length = rd16(p + 32);
		uint32_t attributes = rd32(p + 38);
		uint64_t local = rd32(p + 42);
		const uint8_t *name = p + 46, *extra = name + name_length;
		size_t record = 46 + (size_t)name_length + extra_length + comment_length;
		if ((size_t)(end - p) < record) { code = KS_UNZIP_CORRUPT; break; }
		p += record;

		// ZIP64 sizes and offset, in that order, only for fields set to 0xFFFFFFFF.
		for (const uint8_t *x = extra; x + 4 <= extra + extra_length;) {
			uint16_t id = rd16(x), length = rd16(x + 2);
			const uint8_t *v = x + 4, *v_end = v + length;
			if (v_end > extra + extra_length) break;
			if (id == 0x0001) {
				if (usize == 0xFFFFFFFF && v + 8 <= v_end) { usize = rd64(v); v += 8; }
				if (csize == 0xFFFFFFFF && v + 8 <= v_end) { csize = rd64(v); v += 8; }
				if (local == 0xFFFFFFFF && v + 8 <= v_end) { local = rd64(v); v += 8; }
			}
			x = v_end;
		}

		if (name_length >= 9 && memcmp(name, "__MACOSX/", 9) == 0) continue;
		if (flags & 0x41) { code = KS_UNZIP_UNSUPPORTED; snprintf(message, message_length, "Encrypted archives are not supported"); goto done; }

		if (!valid_utf8(name, name_length)) {
			code = KS_UNZIP_UNSUPPORTED;
			snprintf(message, message_length, "File names are not UTF-8");
			goto done;
		}

		ks_entry *e = &entries[kept];
		e->path = names + used;
		if (!clean_path(name, name_length, e->path)) {
			// A name made only of dots and slashes ("./", "../") writes nothing
			// when skipped; anything else that leaves the folder is refused.
			bool harmless = true;
			for (size_t k = 0; k < name_length; k++) if (name[k] != '.' && name[k] != '/') harmless = false;
			if (harmless && name_length && name[0] != '/') continue;
			code = KS_UNZIP_CORRUPT;
			snprintf(message, message_length, "Unsafe path in archive");
			goto done;
		}
		used += strlen(e->path) + 1;

		uint16_t host = made_by >> 8;
		uint32_t unix_mode = (host == 3 || host == 19) ? attributes >> 16 : 0;
		bool is_dir = name[name_length - 1] == '/' || S_ISDIR(unix_mode) || (attributes & 0x10);
		if (is_dir) {
			e->kind = KIND_DIR;
		} else if (S_ISLNK(unix_mode)) {
			e->kind = KIND_LINK;
		} else {
			e->kind = KIND_FILE;
		}
		e->mode = (uint16_t)(((unix_mode & 0777) ? (unix_mode & 0777) : (is_dir ? 0755 : 0644)) | (is_dir ? 0700 : 0600));
		e->method = method;
		e->crc = crc;
		e->csize = csize;
		e->usize = usize;

		if (e->kind != KIND_DIR) {
			if (method != 0 && method != 8) {
				code = KS_UNZIP_UNSUPPORTED;
				snprintf(message, message_length, "Compression method %u is not supported", method);
				goto done;
			}
			if ((method == 0 && csize != usize) || local > size - 30 || rd32(base + local) != 0x04034b50) {
				code = KS_UNZIP_CORRUPT;
				break;
			}
			uint64_t data = local + 30 + rd16(base + local + 26) + rd16(base + local + 28);
			if (data > size || csize > size - data) { code = KS_UNZIP_CORRUPT; break; }
			e->data = data;
			if (e->kind == KIND_LINK && usize > KS_MAX_LINK) { code = KS_UNZIP_CORRUPT; break; }
		}
		kept++;
	}
	if (code == KS_UNZIP_CORRUPT && message && message_length && !*message)
		snprintf(message, message_length, "The archive is damaged");
done:
	if (code != KS_UNZIP_OK) {
		free(entries);
		free(names);
		return code;
	}
	*entries_out = entries;
	*count_out = kept;
	*names_out = names;
	return KS_UNZIP_OK;
}

int ks_unzip(const char *archive, const char *destination, int threads,
			 ks_unzip_progress_fn progress, void *context, const volatile int *cancel,
			 char *message, size_t message_length) {
	if (!message) message_length = 0; // snprintf(NULL, 0, …) is then a no-op
	if (message_length) message[0] = 0;

	int fd = open(archive, O_RDONLY | O_CLOEXEC);
	if (fd < 0) return fail(message, message_length, KS_UNZIP_IO, "Cannot open the archive: %s", strerror(errno));
	struct stat info;
	if (fstat(fd, &info) != 0 || info.st_size <= 0) {
		close(fd);
		return fail(message, message_length, KS_UNZIP_CORRUPT, "Empty archive");
	}
	uint64_t size = (uint64_t)info.st_size;
	const uint8_t *base = mmap(NULL, (size_t)size, PROT_READ, MAP_PRIVATE, fd, 0);
	close(fd); // the mapping keeps the file
	if (base == MAP_FAILED) return fail(message, message_length, KS_UNZIP_UNSUPPORTED, "Cannot map the archive: %s", strerror(errno));

	int dir = -1, code;
	ks_entry *entries = NULL, **files = NULL;
	char *names = NULL;
	size_t count = 0;

	code = parse(base, size, &entries, &count, &names, message, message_length);
	if (code != KS_UNZIP_OK) goto out;

	dir = open(destination, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
	if (dir < 0) { code = fail(message, message_length, KS_UNZIP_IO, "Cannot open the destination: %s", strerror(errno)); goto out; }

	// Folders first, on this thread: workers then only create files.
	files = malloc((count ? count : 1) * sizeof *files);
	if (!files) { code = fail(message, message_length, KS_UNZIP_IO, "Out of memory"); goto out; }
	size_t file_count = 0;
	uint64_t total = 0;
	const char *last_parent = NULL;
	size_t last_parent_length = 0;
	for (size_t i = 0; i < count; i++) {
		ks_entry *e = &entries[i];
		if (e->kind == KIND_DIR) {
			if (make_dirs(dir, e->path) != 0) {
				code = fail(message, message_length, KS_UNZIP_IO, "Cannot create %s: %s", e->path, strerror(errno));
				goto out;
			}
			continue;
		}
		char *slash = strrchr(e->path, '/');
		size_t parent_length = slash ? (size_t)(slash - e->path) : 0;
		if (parent_length && !(last_parent && parent_length == last_parent_length && memcmp(last_parent, e->path, parent_length) == 0)) {
			*slash = 0;
			int made = make_dirs(dir, e->path);
			*slash = '/';
			if (made != 0) {
				code = fail(message, message_length, KS_UNZIP_IO, "Cannot create the folder of %s: %s", e->path, strerror(errno));
				goto out;
			}
			last_parent = e->path;
			last_parent_length = parent_length;
		}
		if (e->kind == KIND_FILE) {
			files[file_count++] = e;
			total += e->usize;
		}
	}
	qsort(files, file_count, sizeof *files, compare_size_descending);

	ks_job job = {
		.base = base, .dir = dir, .files = files, .count = file_count,
		.message = message, .message_length = message_length,
		.total = total, .progress = progress, .context = context, .cancel = cancel,
	};
	atomic_init(&job.next, 0);
	atomic_init(&job.status, KS_UNZIP_OK);
	atomic_init(&job.done, 0);
	atomic_init(&job.reported, -1);
	atomic_flag_clear(&job.reporting);

	if (threads <= 0) {
		long cores = sysconf(_SC_NPROCESSORS_ONLN);
		threads = cores > 0 ? (int)cores : 1;
	}
	if (threads > KS_MAX_THREADS) threads = KS_MAX_THREADS;
	if ((size_t)threads > file_count) threads = file_count ? (int)file_count : 1;

	pthread_t ids[KS_MAX_THREADS];
	ks_worker_arg arg = { &job };
	int started = 0;
	for (int t = 1; t < threads; t++) {
		if (pthread_create(&ids[started], NULL, worker, &arg) == 0) started++;
	}
	worker(&arg); // this thread works too
	for (int t = 0; t < started; t++) pthread_join(ids[t], NULL);

	code = atomic_load(&job.status);
	if (code != KS_UNZIP_OK) goto out;

	// Links last, so no file is ever written through one.
	for (size_t i = 0; i < count; i++) {
		ks_entry *e = &entries[i];
		if (e->kind != KIND_LINK) continue;
		char target[KS_MAX_LINK + 1];
		if (e->method == 0) {
			memcpy(target, base + e->data, (size_t)e->usize); // both checked by parse()
			if (ks_crc32(0, target, (size_t)e->usize) != e->crc) {
				code = fail(message, message_length, KS_UNZIP_CORRUPT, "%s is damaged", e->path);
				goto out;
			}
		} else {
			struct libdeflate_decompressor *inflater = libdeflate_alloc_decompressor();
			bool ok = inflater && inflate_entry(&job, e, inflater, (uint8_t *)target);
			libdeflate_free_decompressor(inflater);
			if (!ok) {
				code = atomic_load(&job.status);
				if (code == KS_UNZIP_OK) code = fail(message, message_length, KS_UNZIP_IO, "Out of memory");
				goto out;
			}
		}
		target[e->usize] = 0;
		if (memchr(target, 0, e->usize) || !link_stays_inside(e->path, target)) {
			code = fail(message, message_length, KS_UNZIP_CORRUPT, "Unsafe link in archive: %s", e->path);
			goto out;
		}
		unlinkat(dir, e->path, 0);
		if (symlinkat(target, dir, e->path) != 0) {
			code = fail(message, message_length, KS_UNZIP_IO, "Cannot create %s: %s", e->path, strerror(errno));
			goto out;
		}
	}
	if (progress) progress(context, 1.0);
	code = KS_UNZIP_OK;

out:
	if (dir >= 0) close(dir);
	free(files);
	free(entries);
	free(names);
	munmap((void *)base, (size_t)size);
	return code;
}
