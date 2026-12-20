#!/usr/bin/env python3
"""Checks the crash log (Ksign/Utilities/CrashLog/KSCrashLog.c).

Usage: crashlog_checks.py <harness built from scripts/crashlog_check.c>
For each kind of crash: the process still dies by its signal (so the system
crash report is unchanged), and the log keeps the lines printed just before,
the cause and a backtrace.
"""
import os
import signal
import subprocess
import sys
import tempfile

HARNESS = os.path.abspath(sys.argv[1])
MARKER = "*** KSIGN CRASH"
cases = {
    "segv": (signal.SIGSEGV, "SIGSEGV"),
    "abort": (signal.SIGABRT, "SIGABRT"),
    "trap": (None, None),  # SIGTRAP on arm64, SIGILL on x86
    "overflow": (signal.SIGSEGV, "SIGSEGV"),
}
failures = 0
folder = tempfile.mkdtemp(prefix="crashlog-")
for kind, (expected_signal, name) in cases.items():
    path = os.path.join(folder, kind + ".log")
    process = subprocess.run([HARNESS, path, kind], capture_output=True)
    log = open(path, encoding="utf-8", errors="replace").read()
    problems = []
    if process.returncode >= 0:
        problems.append(f"exit {process.returncode}, not a signal")
    elif expected_signal and -process.returncode != expected_signal:
        problems.append(f"died by signal {-process.returncode}")
    for needed in ("header line written directly", "last line before the crash", "Fatal error: Unexpectedly found nil", MARKER, "Backtrace:", "*** END CRASH"):
        if needed not in log:
            problems.append(f"missing {needed!r}")
    if name and name not in log:
        problems.append(f"missing {name}")
    if log.count(MARKER) != 1:
        problems.append(f"{log.count(MARKER)} crash markers")
    if log.find("last line before the crash") > log.find(MARKER):
        problems.append("lines after the marker")
    print(("FAIL " if problems else "ok   ") + kind + (": " + "; ".join(problems) if problems else ""))
    failures += bool(problems)

path = os.path.join(folder, "none.log")
subprocess.run([HARNESS, path, "none"], capture_output=True)
if MARKER in open(path).read():
    print("FAIL none: crash marker without a crash")
    failures += 1

if failures:
    print(f"{failures} crash log check(s) failed")
    sys.exit(1)
print("Crash log checks passed (bad access, abort, Swift trap, stack overflow, lines before the crash)")
