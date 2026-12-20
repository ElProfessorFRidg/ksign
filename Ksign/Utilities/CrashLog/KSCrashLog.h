//
//  KSCrashLog.h
//  Ksign
//

#ifndef KSCrashLog_h
#define KSCrashLog_h

#include <stddef.h>

/// Line that marks a crash in a session log.
#define KS_CRASH_MARKER "*** KSIGN CRASH"

/// Opens `path` (created or truncated) as the session log and installs
/// handlers for fatal signals. On a crash they write, with async-signal-safe
/// calls only: what is still in the log pipe, the signal, and a backtrace,
/// then let the system crash report happen as before.
/// Returns 0, or -1 if the file cannot be opened.
int ks_crashlog_install(const char *path);

/// Read end of the pipe stdout and stderr are redirected to (-1: none). Its
/// unread bytes are copied into the log on a crash, so the last lines printed
/// before it are kept.
void ks_crashlog_set_pipe(int read_fd);

/// Appends to the session log, from any thread. Stops at `limit` bytes so a
/// long session cannot fill the disk.
void ks_crashlog_write(const char *text, size_t length);

#endif
