#!/usr/bin/env python3
"""Checks the IPA extractor (Ksign/Utilities/Packaging/KSUnzip.c).

Usage: unzip_checks.py <harness>
The harness is scripts/unzip_check.c built against KSUnzip.c; it runs
`harness <archive> <destination> <threads>` and exits with -result.
Every good archive is compared with Python's own extraction, byte for byte,
including Unix permissions and symlinks.
"""
import io
import os
import random
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import zipfile

OK, IO, UNSUPPORTED, CORRUPT = 0, 1, 2, 3
HARNESS = os.path.abspath(sys.argv[1])
ROOT = tempfile.mkdtemp(prefix="ksunzip-")
failures = []


def run(archive, threads=4, destination=None):
    destination = destination or tempfile.mkdtemp(dir=ROOT)
    result = subprocess.run([HARNESS, archive, destination, str(threads)], capture_output=True, text=True)
    return result.returncode, destination, result.stdout.strip()


def check(name, condition, detail=""):
    if not condition:
        failures.append(f"{name}: {detail}")
        print(f"FAIL {name} {detail}")


def entry(name, mode):
    info = zipfile.ZipInfo(name, date_time=(2026, 1, 1, 0, 0, 0))
    info.create_system = 3
    info.external_attr = mode << 16
    return info


def write_archive(path, files, method=zipfile.ZIP_DEFLATED, comment=b""):
    """files: list of (name, bytes or None for a folder, mode, link target or None)."""
    with zipfile.ZipFile(path, "w") as archive:
        archive.comment = comment
        for name, data, mode, link in files:
            if link is not None:
                archive.writestr(entry(name, stat.S_IFLNK | 0o777), link, compress_type=zipfile.ZIP_STORED)
            elif data is None:
                archive.writestr(entry(name, stat.S_IFDIR | mode), b"")
            else:
                archive.writestr(entry(name, stat.S_IFREG | mode), data, compress_type=method)
    return path


def tree(folder):
    """{relative path: (kind, content or link target, permission bits)}"""
    found = {}
    for current, folders, names in os.walk(folder):
        for name in folders + names:
            full = os.path.join(current, name)
            relative = os.path.relpath(full, folder)
            info = os.lstat(full)
            if stat.S_ISLNK(info.st_mode):
                found[relative] = ("link", os.readlink(full), None)
            elif stat.S_ISDIR(info.st_mode):
                found[relative] = ("dir", None, None)
            else:
                with open(full, "rb") as f:
                    found[relative] = ("file", f.read(), stat.S_IMODE(info.st_mode))
    return found


def expected_tree(files):
    found = {}
    for name, data, mode, link in files:
        if name.startswith("__MACOSX/"):
            continue
        parts = name.rstrip("/").split("/")
        for i in range(1, len(parts)):
            found["/".join(parts[:i])] = ("dir", None, None)
        key = "/".join(parts)
        if link is not None:
            found[key] = ("link", link, None)
        elif data is None:
            found[key] = ("dir", None, None)
        else:
            found[key] = ("file", data, mode | 0o600)
    return found


def same_tree(name, archive, files, threads=4):
    code, destination, output = run(archive, threads)
    check(name, code == OK, f"exit {code} {output}")
    if code == OK:
        got, want = tree(destination), expected_tree(files)
        if got != want:
            diff = sorted(set(got.items()) ^ set(want.items()), key=str)[:4]
            check(name, False, f"tree differs: {[(k, v[0]) for k, v in diff]}")


def patched(path, out, offset_of, change):
    data = bytearray(open(path, "rb").read())
    change(data, offset_of(data))
    open(out, "wb").write(data)
    return out


random.seed(7)
noise = bytes(random.getrandbits(8) for _ in range(3 * 1024 * 1024))
text = b"Ksign extracts IPAs in parallel.\n" * 400_000  # ~13 MB, compresses well
app = "Payload/Test.app/"
files = [
    ("Payload/", None, 0o755, None),
    (app, None, 0o755, None),
    (app + "Test", noise[:900_000], 0o755, None),
    (app + "Info.plist", b"<plist/>", 0o644, None),
    (app + "empty", b"", 0o644, None),
    (app + "big.txt", text, 0o644, None),
    (app + "noise.bin", noise, 0o644, None),
    (app + "Frameworks/A.framework/A", noise[:50_000], 0o755, None),
    (app + "Frameworks/A.framework/Current", None, 0o755, None),
    (app + "Frameworks/A.framework/Latest", None, 0, "Current"),
    (app + "Frameworks/A.framework/Up", None, 0, "../A.framework/A"),
    (app + "fr.lproj/Écran ü 名前.strings", "« bonjour »".encode(), 0o644, None),
    (app + "deep/" + "/".join(f"d{i}" for i in range(30)) + "/leaf", b"leaf", 0o600, None),
    ("__MACOSX/Payload/._Test", b"junk", 0o644, None),
] + [(app + f"Assets/{i:04}.png", bytes([i % 251]) * (i * 37 % 4000), 0o644, None) for i in range(800)]

# 1. A normal IPA, deflated, on 1, 2 and 8 threads.
archive = write_archive(os.path.join(ROOT, "app.ipa"), files)
for threads in (1, 2, 8):
    same_tree(f"deflated, {threads} threads", archive, files, threads)

# 2. Stored (no compression), with an archive comment.
same_tree("stored + comment", write_archive(os.path.join(ROOT, "stored.ipa"), files, zipfile.ZIP_STORED, b"x" * 1000), files)

# 3. Streamed: sizes in data descriptors (flag bit 3), as some tools write them.
class Unseekable(io.RawIOBase):
    def __init__(self, f): self.f = f
    def writable(self): return True
    def write(self, b): return self.f.write(b)
streamed = os.path.join(ROOT, "streamed.ipa")
with open(streamed, "wb") as raw, zipfile.ZipFile(Unseekable(raw), "w", zipfile.ZIP_DEFLATED) as z:
    for name, data, mode, link in files[:8]:
        if data is not None and link is None:
            with z.open(entry(name, stat.S_IFREG | mode), "w") as f:
                f.write(data)
same_tree("data descriptors", streamed, [f for f in files[:8] if f[1] is not None and f[3] is None])

# 4. ZIP64: forced ZIP64 sizes, and more than 65,535 entries.
zip64 = os.path.join(ROOT, "zip64.ipa")
with zipfile.ZipFile(zip64, "w", zipfile.ZIP_DEFLATED) as z:
    with z.open(entry(app + "Test", stat.S_IFREG | 0o755), "w", force_zip64=True) as f:
        f.write(noise)
same_tree("zip64 sizes", zip64, [(app + "Test", noise, 0o755, None)])
many_files = [(f"Payload/M.app/{i // 1000}/{i}", b"", 0o644, None) for i in range(66_000)]
same_tree("zip64 entry count", write_archive(os.path.join(ROOT, "many.ipa"), many_files, zipfile.ZIP_STORED), many_files)

# 5. Damaged data: one flipped byte fails the CRC.
stored = write_archive(os.path.join(ROOT, "crc.ipa"), [(app + "Test", noise[:100_000], 0o755, None)], zipfile.ZIP_STORED)
bad = patched(stored, os.path.join(ROOT, "crc-bad.ipa"), lambda d: d.find(noise[:64]) + 5000, lambda d, at: d.__setitem__(at, d[at] ^ 0xFF))
check("flipped byte", run(bad)[0] == CORRUPT)
deflated = write_archive(os.path.join(ROOT, "crc2.ipa"), [(app + "big.txt", text, 0o644, None)])
bad = patched(deflated, os.path.join(ROOT, "crc2-bad.ipa"), lambda d: 30 + len(app + "big.txt") + 200, lambda d, at: d.__setitem__(at, d[at] ^ 0x55))
check("damaged deflate stream", run(bad)[0] == CORRUPT)

# 6. Truncated, empty and non-ZIP files.
data = open(archive, "rb").read()
open(os.path.join(ROOT, "cut.ipa"), "wb").write(data[: len(data) // 2])
check("truncated", run(os.path.join(ROOT, "cut.ipa"))[0] == CORRUPT)
open(os.path.join(ROOT, "text.ipa"), "wb").write(b"hello" * 100)
check("not a zip", run(os.path.join(ROOT, "text.ipa"))[0] == CORRUPT)
open(os.path.join(ROOT, "empty.ipa"), "wb").close()
check("empty file", run(os.path.join(ROOT, "empty.ipa"))[0] == CORRUPT)
check("missing file", run(os.path.join(ROOT, "nope.ipa"))[0] == IO)
check("missing destination", run(archive, destination=os.path.join(ROOT, "no", "dir"))[0] == IO)

# 7. Paths leaving the destination are refused and write nothing outside it.
for label, name in (("parent path", "../evil"), ("nested parent", "Payload/../../evil"), ("absolute path", "/tmp/evil")):
    outer = tempfile.mkdtemp(dir=ROOT)
    inner = os.path.join(outer, "in")
    os.mkdir(inner)
    evil = write_archive(os.path.join(ROOT, "evil.ipa"), [(app + "ok", b"ok", 0o644, None), (name, b"x", 0o644, None)])
    check(label, run(evil, destination=inner)[0] == CORRUPT)
    check(label + " wrote nothing outside", os.listdir(outer) == ["in"], str(os.listdir(outer)))
for label, target in (("escaping link", "../../../../etc"), ("absolute link", "/etc/passwd")):
    evil = write_archive(os.path.join(ROOT, "link.ipa"), [(app + "link", None, 0, target)])
    check(label, run(evil)[0] == CORRUPT)

# 8. What another extractor must handle: encryption and other methods.
encrypted = patched(stored, os.path.join(ROOT, "enc.ipa"), lambda d: d.find(b"PK\x01\x02") + 8, lambda d, at: d.__setitem__(at, d[at] | 1))
check("encrypted", run(encrypted)[0] == UNSUPPORTED)
for label, method in (("bzip2", zipfile.ZIP_BZIP2), ("lzma", zipfile.ZIP_LZMA)):
    other = write_archive(os.path.join(ROOT, label + ".ipa"), files[:5], method)
    check(label, run(other)[0] == UNSUPPORTED)

# Names in a legacy encoding (CP437 "é" = 0x82, no UTF-8 flag) go to another extractor.
legacy = write_archive(os.path.join(ROOT, "legacy.ipa"), [(app + "caf_", b"x", 0o644, None)], zipfile.ZIP_STORED)
legacy = patched(legacy, os.path.join(ROOT, "legacy2.ipa"), lambda d: [i for i in range(len(d)) if d[i:i + 4] == b"caf_"], lambda d, spots: [d.__setitem__(i + 3, 0x82) for i in spots])
check("legacy name encoding", run(legacy)[0] == UNSUPPORTED)

# 9. A real-sized run, timed against Python on the same machine (informational).
if len(sys.argv) > 2:
    import time
    big = sys.argv[2]
    start = time.perf_counter()
    code, destination, output = run(big, 0)
    ours = time.perf_counter() - start
    reference = tempfile.mkdtemp(dir=ROOT)
    start = time.perf_counter()
    zipfile.ZipFile(big).extractall(reference)
    python = time.perf_counter() - start
    check("large archive", code == OK, output)
    print(f"large archive: ks_unzip {ours:.2f}s, Python zipfile {python:.2f}s")

shutil.rmtree(ROOT, ignore_errors=True)
if failures:
    print(f"{len(failures)} unzip check(s) failed")
    sys.exit(1)
print("Unzip checks passed (trees, permissions, links, zip64, descriptors, damage, unsafe paths, fallbacks)")
