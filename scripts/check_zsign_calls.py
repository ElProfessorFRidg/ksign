#!/usr/bin/env python3
"""Every Zsign.sign(...) call in the app must pass `completion:`.

zsign() (Zsign/swift/zsign.mm) calls its completion block without checking
it: a call without one crashes the app when signing ends.
"""
import pathlib
import re
import sys

failures = []
calls = 0
for path in pathlib.Path("Ksign").rglob("*.swift"):
    text = path.read_text(encoding="utf-8")
    for match in re.finditer(r"\bZsign\.sign\(", text):
        calls += 1
        depth, i = 1, match.end()
        while depth and i < len(text):
            depth += {"(": 1, ")": -1}.get(text[i], 0)
            i += 1
        if not re.search(r"\bcompletion\s*:", text[match.end():i]):
            line = text.count("\n", 0, match.start()) + 1
            failures.append(f"{path}:{line}: Zsign.sign without completion: (zsign calls it unchecked)")
if not calls:
    failures.append("no Zsign.sign call found: update this check")
for failure in failures:
    print(f"::error::{failure}")
if failures:
    sys.exit(1)
print(f"Zsign calls checked ({calls}, all pass a completion)")
