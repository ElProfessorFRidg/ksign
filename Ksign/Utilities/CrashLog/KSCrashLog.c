//
//  KSCrashLog.c
//  Ksign
//
//  Keeps the log of a session that crashed. Everything the signal handler
//  calls is async-signal-safe: write, read, fcntl, fsync, sigaction, raise,
//  backtrace (and backtrace_symbols_fd, which allocates nothing).
//

#include "KSCrashLog.h"

#include <errno.h>
#include <execinfo.h>
#include <fcntl.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define KS_LOG_LIMIT (8 * 1024 * 1024)

static int g_fd = -1;
static atomic_int g_pipe = -1;
static atomic_llong g_written = 0;
static atomic_int g_crashing = 0;

static const int k_signals[] = { SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGTRAP, SIGFPE, SIGSYS };
#define KS_SIGNAL_COUNT (sizeof k_signals / sizeof k_signals[0])
static struct sigaction g_previous[KS_SIGNAL_COUNT];

static void put(const char *text) {
	if (g_fd < 0) return;
	size_t length = 0;
	while (text[length]) length++;
	while (length) {
		ssize_t n = write(g_fd, text, length);
		if (n <= 0) { if (n < 0 && errno == EINTR) continue; return; }
		text += n;
		length -= (size_t)n;
	}
}

static void put_hex(uintptr_t value) {
	char buffer[2 + sizeof value * 2 + 1];
	char *p = buffer + sizeof buffer - 1;
	*p = 0;
	do {
		*--p = "0123456789abcdef"[value & 15];
		value >>= 4;
	} while (value && p > buffer + 2);
	*--p = 'x';
	*--p = '0';
	put(p);
}

static const char *signal_name(int sig) {
	switch (sig) {
	case SIGSEGV: return "SIGSEGV (bad memory access)";
	case SIGBUS: return "SIGBUS (bad memory access)";
	case SIGABRT: return "SIGABRT (abort)";
	case SIGILL: return "SIGILL (illegal instruction)";
	case SIGTRAP: return "SIGTRAP (Swift runtime error or breakpoint)";
	case SIGFPE: return "SIGFPE (arithmetic error)";
	case SIGSYS: return "SIGSYS (bad system call)";
	default: return "signal";
	}
}

/// Copies what the log reader has not read yet, so the last lines are kept.
static void drain_pipe(void) {
	int fd = atomic_load(&g_pipe);
	if (fd < 0 || g_fd < 0) return;
	int flags = fcntl(fd, F_GETFL);
	if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) return;
	char buffer[4096];
	for (int rounds = 0; rounds < 256; rounds++) { // at most 1 MB
		ssize_t n = read(fd, buffer, sizeof buffer);
		if (n <= 0) break;
		ssize_t done = 0;
		while (done < n) {
			ssize_t w = write(g_fd, buffer + done, (size_t)(n - done));
			if (w <= 0) return;
			done += w;
		}
	}
}

static void handler(int sig, siginfo_t *info, void *context) {
	(void)context;
	// A second crash while reporting the first: go straight to the default.
	if (atomic_exchange(&g_crashing, 1) == 0 && g_fd >= 0) {
		drain_pipe();
		put("\n" KS_CRASH_MARKER ": ");
		put(signal_name(sig));
		if (info && (sig == SIGSEGV || sig == SIGBUS)) {
			put(" at ");
			put_hex((uintptr_t)info->si_addr);
		}
		put("\nBacktrace:\n");
		void *frames[64];
		int count = backtrace(frames, 64);
		backtrace_symbols_fd(frames, count, g_fd);
		put("*** END CRASH\n");
		fsync(g_fd);
	}
	// Back to what was there before (the system's crash reporter) and again.
	for (size_t i = 0; i < KS_SIGNAL_COUNT; i++) {
		if (k_signals[i] == sig) {
			sigaction(sig, &g_previous[i], NULL);
			break;
		}
	}
	raise(sig);
}

int ks_crashlog_install(const char *path) {
	int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND | O_CLOEXEC, 0644);
	if (fd < 0) return -1;
	g_fd = fd;
	atomic_store(&g_written, 0);

	// Its own stack, so a stack overflow can still be reported.
	static char alternate[64 * 1024];
	stack_t stack = { .ss_sp = alternate, .ss_size = sizeof alternate, .ss_flags = 0 };
	sigaltstack(&stack, NULL);

	struct sigaction action;
	memset(&action, 0, sizeof action);
	action.sa_sigaction = handler;
	action.sa_flags = SA_SIGINFO | SA_ONSTACK;
	sigemptyset(&action.sa_mask);
	for (size_t i = 0; i < KS_SIGNAL_COUNT; i++) {
		sigaction(k_signals[i], &action, &g_previous[i]);
	}
	// A write to a closed pipe must fail, not end the app.
	signal(SIGPIPE, SIG_IGN);
	return 0;
}

void ks_crashlog_set_pipe(int read_fd) {
	atomic_store(&g_pipe, read_fd);
}

void ks_crashlog_write(const char *text, size_t length) {
	if (g_fd < 0 || !length) return;
	long long before = atomic_fetch_add(&g_written, (long long)length);
	if (before >= KS_LOG_LIMIT) return;
	if (before + (long long)length > KS_LOG_LIMIT) {
		length = (size_t)(KS_LOG_LIMIT - before);
	}
	while (length) {
		ssize_t n = write(g_fd, text, length);
		if (n <= 0) { if (n < 0 && errno == EINTR) continue; return; }
		text += n;
		length -= (size_t)n;
	}
}
