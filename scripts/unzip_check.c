// Test harness for KSUnzip.c, used by scripts/unzip_checks.py.
// Usage: unzip_check <archive> <destination> <threads>; exits with -result.
#include "KSUnzip.h"
#include <stdio.h>
#include <stdlib.h>

static double last = -1;
static int backwards = 0;

static void progress(void *context, double fraction) {
	(void)context;
	if (fraction < last || fraction > 1) backwards = 1;
	last = fraction;
}

int main(int argc, char **argv) {
	if (argc < 4) return 64;
	char message[256];
	int result = ks_unzip(argv[1], argv[2], atoi(argv[3]), progress, NULL, NULL, message, sizeof message);
	printf("%d %s\n", result, message);
	if (result == 0 && (backwards || last != 1.0)) {
		printf("progress went backwards or did not end at 1\n");
		return 99;
	}
	return -result;
}
