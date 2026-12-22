// Test harness for KSCrashLog.c, used by scripts/crashlog_checks.py.
// Usage: crashlog_check <log path> <segv|abort|trap|overflow|none>
// Prints lines into a pipe nobody reads, then crashes the requested way.
#include "KSCrashLog.h"
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static volatile int sink;
static volatile int keep_going = 1;
static int recurse(int depth) {
	volatile char pad[1024];
	pad[0] = (char)depth;
	return keep_going ? recurse(depth + 1) + pad[0] : 0;
}

int main(int argc, char **argv) {
	if (argc < 3 || ks_crashlog_install(argv[1]) != 0) return 64;
	const char *header = "header line written directly\n";
	ks_crashlog_write(header, strlen(header));

	int fds[2];
	if (pipe(fds) != 0) return 65;
	dup2(fds[1], STDOUT_FILENO);
	setvbuf(stdout, NULL, _IOLBF, 0);
	ks_crashlog_set_pipe(fds[0]);
	printf("last line before the crash\n");
	printf("Fatal error: Unexpectedly found nil while unwrapping an Optional value\n");

	if (!strcmp(argv[2], "segv")) sink = *(volatile int *)(uintptr_t)8;
	else if (!strcmp(argv[2], "abort")) abort();
	else if (!strcmp(argv[2], "trap")) __builtin_trap();
	else if (!strcmp(argv[2], "overflow")) sink = recurse(0);
	return 0;
}
