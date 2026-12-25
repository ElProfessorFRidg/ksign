#!/usr/bin/env python3
"""Checks the signing engine in Zsign/ against an upstream build.

    zsign_checks.py NEW_ZSIGN [OLD_ZSIGN] [--large]

Makes an app (nested bundles, loose and fat libraries, binaries with and
without room for a signature) and a throwaway certificate, signs it, then:

- recomputes from the files every hash that the signatures and CodeResources
  hold, and has openssl verify every CMS signature;
- does the same for an app that needs iOS 15: like Apple's codesign, only
  SHA-256 code directories are made then;
- does the same with hashes made before signing (-H), when the app is as it was,
  when files changed since, and when the hashes are damaged;
- with OLD_ZSIGN, checks that both engines sign the same files the same way.
  The CMS part holds the time, so it can differ, and so do hashes of files
  that contain one: those are what the first point checks.

--large signs an app the size of YouTube and prints the times.
NEW_ZSIGN is built from Zsign/src (all .cpp, zlib and minizip) with g++.
"""
import hashlib
import os
import pathlib
import plistlib
import random
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
PAGE = 4096
failures = []


def check(condition, message):
    if not condition:
        failures.append(message)


# --- making the app -------------------------------------------------------

def macho(rng, code_size, filetype=6, room=0, signed=True, subtype=0):
    """A 64-bit Mach-O with __TEXT, __LINKEDIT and, if signed, a small signature."""
    text = code_size // 2 // PAGE * PAGE
    text = max(text, PAGE)
    code_size = max(code_size, text + 64) // 16 * 16
    blob = struct.pack(">III", 0xFADE0CC0, 12, 0) if signed else b""
    total = code_size + len(blob) + (room if signed else 0)

    def segment(name, offset, size, sections=b"", nsects=0):
        return struct.pack("<II16sQQQQiiII", 0x19, 72 + len(sections), name, offset, (size + 16383) // 16384 * 16384,
                           offset, size, 7, 5, nsects, 0) + sections

    section = struct.pack("<16s16sQQIIIIIIII", b"__text", b"__TEXT", 2048, text - 2048, 2048, 0, 0, 0, 0, 0, 0, 0)
    commands = [segment(b"__TEXT", 0, text, section, 1), segment(b"__LINKEDIT", text, total - text)]
    if signed:
        commands.append(struct.pack("<IIII", 0x1D, 16, code_size, total - code_size))
    body = b"".join(commands)
    header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, subtype, filetype, len(commands), len(body), 0x85, 0)
    start = (header + body).ljust(2048, b"\0")
    return start + rng.randbytes(code_size - len(start)) + blob + bytes(total - code_size - len(blob))


def fat(slices):
    out = struct.pack(">II", 0xCAFEBABE, len(slices))
    offset, places = 16384, []
    for subtype, data in slices:
        places.append(offset)
        out += struct.pack(">iiIII", 0x0100000C, subtype, offset, len(data), 14)
        offset = (offset + len(data) + 16383) // 16384 * 16384
    for place, (_, data) in zip(places, slices):
        out = out.ljust(place, b"\0") + data
    return out


def bundle(path, identifier, executable, data):
    path.mkdir(parents=True)
    (path / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": identifier, "CFBundleExecutable": executable,
        "CFBundleVersion": "1", "CFBundleName": executable}))
    (path / executable).write_bytes(data)
    os.chmod(path / executable, 0o755)


def make_app(app, rng, large):
    mb = 1 << 20
    bundle(app, "com.example.app", "Main", macho(rng, 40 * mb if large else 900_000, 2))
    frameworks = app / "Frameworks"
    if large:
        bundle(frameworks / "Module.framework", "com.example.module", "Module", macho(rng, 170 * mb))
    for i in range(45 if large else 6):
        bundle(frameworks / f"F{i}.framework", f"com.example.f{i}", f"F{i}",
               macho(rng, rng.randrange(20_000, 3 * mb if large else 200_000), room=rng.choice([0, 0, 200_000])))
    for i in range(8 if large else 3):
        appex = app / "PlugIns" / f"P{i}.appex"
        bundle(appex, f"com.example.app.p{i}", f"P{i}", macho(rng, 2 * mb if large else 70_000, 2))
        bundle(appex / "Frameworks" / "Inner.framework", f"com.example.inner{i}", "Inner", macho(rng, 50_000))
        (appex / "data.bin").write_bytes(rng.randbytes(5000))
    # Loose libraries: signed, never signed, fat, one reached by two paths.
    (frameworks / "loose.dylib").write_bytes(macho(rng, 150_000))
    (frameworks / "roomy.dylib").write_bytes(macho(rng, 150_000, room=100_000))
    (frameworks / "unsigned.dylib").write_bytes(macho(rng, 50_000, signed=False))
    (frameworks / "fat.dylib").write_bytes(fat([(0, macho(rng, 60_000)), (2, macho(rng, 90_000, subtype=2))]))
    (frameworks / "link.dylib").symlink_to("roomy.dylib")
    # A framework without Info.plist: its binary is a loose file.
    (frameworks / "NoInfo.framework").mkdir()
    (frameworks / "NoInfo.framework" / "NoInfo").write_bytes(macho(rng, 30_000))
    for i in range(6000 if large else 300):
        folder = app / ("en.lproj" if i % 5 == 0 else "Base.lproj" if i % 7 == 0 else f"res{i % 20}")
        folder.mkdir(exist_ok=True)
        (folder / f"file {i} é.dat").write_bytes(rng.randbytes(rng.choice([0, 1, 700, 9000, 40_000])))
    (app / "big.car").write_bytes(rng.randbytes(60 * mb if large else 3 * mb))
    (app / "en.lproj" / "locversion.plist").write_bytes(b"x")
    (app / ".DS_Store").write_bytes(b"x")
    (app / "PkgInfo").write_bytes(b"APPL????")


def make_identity(folder):
    """A throwaway key and certificate. Its issuer only has the name that zsign
    looks for to pick the certificates it adds: nothing trusts it."""
    source = (ROOT / "Zsign/src/openssl.cpp").read_text(encoding="utf-8")
    text = re.search(r"s_szAppleDevCACertG3\s*=(.*?);", source, re.S).group(1)
    pem = "".join(re.findall(r'"([^"]*)"', text)).replace("\\n", "\n").replace("\\\n", "")
    if not pem:
        pem = re.search(r"-----BEGIN.*?END CERTIFICATE-----", text, re.S).group(0)
    (folder / "g3.pem").write_text(pem)

    def openssl(*args):
        return subprocess.run(["openssl", *args], cwd=folder, check=True, capture_output=True, text=True).stdout

    subject = openssl("x509", "-in", "g3.pem", "-noout", "-subject", "-nameopt", "sep_comma_plus,utf8")
    fields = dict(part.split("=", 1) for part in re.split(r",(?=[A-Z]+=)", subject.split("=", 1)[1].strip()))
    name = "".join(f"/{key}={fields[key].strip()}" for key in ("CN", "OU", "O", "C") if key in fields)
    openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "ca.key", "-out", "ca.pem", "-subj", name)
    openssl("req", "-newkey", "rsa:2048", "-nodes", "-keyout", "key.pem", "-out", "leaf.csr",
            "-subj", "/CN=Test Signer/OU=TESTTEAM01")
    openssl("x509", "-req", "-in", "leaf.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-set_serial", "1", "-out", "cert.pem")
    openssl("x509", "-in", "cert.pem", "-outform", "DER", "-out", "cert.der")
    (folder / "profile.plist").write_bytes(plistlib.dumps({
        "TeamIdentifier": ["TESTTEAM01"],
        "DeveloperCertificates": [(folder / "cert.der").read_bytes()],
        "Entitlements": {"application-identifier": "TESTTEAM01.com.example.app", "get-task-allow": True}}))
    openssl("cms", "-sign", "-nodetach", "-binary", "-in", "profile.plist", "-signer", "cert.pem",
            "-inkey", "key.pem", "-outform", "DER", "-out", "test.mobileprovision")


# --- reading the result ---------------------------------------------------

def slices(data):
    if data[:4] == b"\xca\xfe\xba\xbe":
        count, = struct.unpack_from(">I", data, 4)
        for i in range(count):
            offset, size = struct.unpack_from(">II", data, 8 + 20 * i + 8)
            yield data[offset:offset + size]
    elif data[:4] == b"\xcf\xfa\xed\xfe":
        yield data


def signature(data):
    """(bytes before the signature, {slot: blob}) of one slice, or None."""
    ncmds, = struct.unpack_from("<I", data, 16)
    at = 32
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", data, at)
        if cmd == 0x1D:
            offset, length = struct.unpack_from("<II", data, at + 8)
            magic, total, count = struct.unpack_from(">III", data, offset)
            if magic != 0xFADE0CC0 or offset + length != len(data) or total > length:
                return None
            blobs = {}
            for i in range(count):
                slot, start = struct.unpack_from(">II", data, offset + 12 + 8 * i)
                size, = struct.unpack_from(">I", data, offset + start + 4)
                blobs[slot] = data[offset + start:offset + start + size]
            return data[:offset], blobs
        at += size
    return None


def directory(blob):
    fields = struct.unpack_from(">IIIIIIIIIBBBB", blob, 0)
    _, _, _, _, hash_offset, ident, special, count, limit, size, kind, _, _ = fields
    special_slots = {i: blob[hash_offset - i * size:hash_offset - (i - 1) * size] for i in range(1, special + 1)}
    return {
        "hash": hashlib.sha1 if kind == 1 else hashlib.sha256, "limit": limit, "empty": bytes(size),
        "pages": [blob[hash_offset + i * size:hash_offset + (i + 1) * size] for i in range(count)],
        "special": special_slots, "identifier": blob[ident:blob.index(b"\0", ident)].decode(),
        "head": blob[:hash_offset - special * size], "team_and_segments": blob[44:88],
    }


def verify_tree(app, work, sha256_only=False):
    """Recomputes every hash of a signed app."""
    owners = {}
    for info in [*app.rglob("Info.plist")]:
        owners[info.parent / plistlib.loads(info.read_bytes())["CFBundleExecutable"]] = info.parent
    binaries = 0
    for path in sorted(app.rglob("*")):
        if path.is_symlink() or not path.is_file():
            continue
        data = path.read_bytes()
        name = path.relative_to(app)
        for part in slices(data):
            binaries += 1
            found = signature(part)
            check(found, f"{name}: no valid signature")
            if not found:
                continue
            code, blobs = found
            directories = (0,) if sha256_only else (0, 0x1000)
            check({*directories, 2, 5, 0x10000} == set(blobs) - {7}, f"{name}: wrong blobs: {sorted(blobs)}")
            check(directory(blobs[0])["hash"] is (hashlib.sha256 if sha256_only else hashlib.sha1), f"{name}: first directory")
            for slot in directories:
                cd = directory(blobs[slot])
                digest = cd["hash"]
                check(cd["limit"] == len(code), f"{name}: wrong code limit")
                expected = [digest(code[i:i + PAGE]).digest() for i in range(0, len(code), PAGE)]
                check(cd["pages"] == expected, f"{name}: wrong page hashes in slot {slot:#x}")
                bundle_dir = owners.get(path)
                wanted = {2: digest(blobs[2]).digest(), 5: digest(blobs[5]).digest()}
                if 7 in blobs:
                    wanted[7] = digest(blobs[7]).digest()
                if bundle_dir:
                    info = plistlib.loads((bundle_dir / "Info.plist").read_bytes())
                    check(cd["identifier"] == info["CFBundleIdentifier"], f"{name}: identifier {cd['identifier']}")
                    if slot == 0x1000 or True:
                        wanted[1] = digest((bundle_dir / "Info.plist").read_bytes()).digest()
                    wanted[3] = digest((bundle_dir / "_CodeSignature/CodeResources").read_bytes()).digest()
                for index, value in wanted.items():
                    check(cd["special"].get(index) == value, f"{name}: wrong special slot {index} in {slot:#x}")
            # What the CMS signs besides the first directory: the hash of each one.
            cms, last = blobs[0x10000][8:], hashlib.sha256(blobs[directories[-1]]).digest()
            check(bytes.fromhex("302d06096086480165030402010420") + last in cms, f"{name}: CMS: hash of the directory")
            start = cms.find(b"<?xml")
            listed = plistlib.loads(cms[start:cms.index(b"</plist>", start) + 8])["cdhashes"]
            wanted = [last[:20]] if sha256_only else [hashlib.sha1(blobs[0]).digest(), last[:20]]
            check(listed == wanted, f"{name}: CMS: cdhashes")
            (work / "cms").write_bytes(cms)
            (work / "cd").write_bytes(blobs[0])
            done = subprocess.run(["openssl", "cms", "-verify", "-inform", "DER", "-in", work / "cms", "-binary",
                                   "-content", work / "cd", "-noverify", "-out", os.devnull], capture_output=True)
            check(done.returncode == 0, f"{name}: CMS: {done.stderr.decode()[-200:]}")
    for folder in sorted({*owners.values()}):
        resources = plistlib.loads((folder / "_CodeSignature/CodeResources").read_bytes())
        executable = plistlib.loads((folder / "Info.plist").read_bytes())["CFBundleExecutable"]
        files = {str(p.relative_to(folder)): p for p in folder.rglob("*") if p.is_file()}
        files.pop(executable)
        files.pop("_CodeSignature/CodeResources")
        where = folder.relative_to(app)
        omitted1 = {k for k in files if k.endswith(".lproj/locversion.plist")}
        omitted2 = omitted1 | {k for k in files if k.endswith(".DS_Store") or k in ("Info.plist", "PkgInfo")}
        check(set(resources["files"]) == set(files) - omitted1, f"{where}: files listed in CodeResources")
        check(set(resources["files2"]) == set(files) - omitted2, f"{where}: files2 listed in CodeResources")
        for key, path in files.items():
            data = path.read_bytes()
            one, two = hashlib.sha1(data).digest(), hashlib.sha256(data).digest()
            if key in resources["files"]:
                value = resources["files"][key]
                check((value["hash"] if isinstance(value, dict) else value) == one, f"{where}: files hash of {key}")
            if key in resources["files2"]:
                value = resources["files2"][key]
                check(value["hash"] == one and value["hash2"] == two, f"{where}: files2 hash of {key}")
                check(value.get("optional", False) == (".lproj/" in key), f"{where}: optional flag of {key}")
    return binaries


def compare_trees(old, new):
    names = lambda app: sorted(str(p.relative_to(app)) for p in app.rglob("*"))
    check(names(old) == names(new), f"different files: {set(names(old)) ^ set(names(new))}")
    for name in names(old):
        a, b = old / name, new / name
        if a.is_dir() or not b.is_file():
            continue
        before, after = a.read_bytes(), b.read_bytes()
        parts = [*zip(slices(before), slices(after))]
        if parts:
            check(len(before) == len(after), f"{name}: size {len(before)} -> {len(after)}")
            for index, (x, y) in enumerate(parts):
                x, y = signature(x), signature(y)
                check(x and y and x[0] == y[0], f"{name}: different code")
                if not x or not y:
                    continue
                check([*x[1]] == [*y[1]], f"{name}: different blobs")
                for slot in x[1]:
                    if slot == 0x10000:
                        continue
                    if slot in (0, 0x1000):
                        # The CodeResources slot is checked by verify_tree.
                        c, d = directory(x[1][slot]), directory(y[1][slot])
                        c["special"].pop(3, None), d["special"].pop(3, None)
                        if len(parts) > 1:
                            # Upstream gives every slice the __TEXT size of the last one.
                            c["head"] = c["head"][:72] + c["head"][80:]
                            d["head"] = d["head"][:72] + d["head"][80:]
                            c.pop("team_and_segments"), d.pop("team_and_segments")
                        check(c == d, f"{name}: different code directory {slot:#x}")
                    else:
                        check(x[1][slot] == y[1][slot], f"{name}: different blob {slot:#x}")
        elif name.endswith("CodeResources"):
            x, y = plistlib.loads(before), plistlib.loads(after)
            check([*x] == [*y] and x["rules"] == y["rules"] and x["rules2"] == y["rules2"], f"{name}: different rules")
            check([*x["files"]] == [*y["files"]] and [*x["files2"]] == [*y["files2"]], f"{name}: different order")
        else:
            check(before == after, f"{name}: different content")


def check_known_hashes(app_source, tool, work):
    """Signing with hashes made beforehand, then after the app was changed."""
    hashes = work / "hashes.bin"
    sign = [tool, "-H", hashes, "-f", "-k", "key.pem", "-m", "test.mobileprovision", "-b", "com.example.renamed"]
    library = work / "library" / "Test.app"
    shutil.copytree(app_source, library, symlinks=True)
    info = plistlib.loads((library / "Info.plist").read_bytes())

    def run(label, change=None, sha256_only=True):
        app = work / label / "Test.app"
        shutil.copytree(library, app, symlinks=True)  # keeps the times
        if change:
            change(app)
        start = time.time()
        subprocess.run([*sign, app], cwd=work, capture_output=True, check=True)
        seconds = time.time() - start
        count = verify_tree(app, work, sha256_only=sha256_only)
        print(f"known hashes, {label}: signed in {seconds:.2f} s, {count} signatures checked, {len(failures)} problem(s)")

    def edit(path, offset, value, keep_time=False):
        before = path.stat()
        with open(path, "r+b") as file:
            file.seek(offset)
            file.write(value)
        if keep_time:
            os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns))
        check(path.stat().st_size == before.st_size, "test: size changed")

    def changes(app):
        # Same sizes: only the times tell.
        edit(app / "big.car", 1000, b"changed")
        edit(app / "Main", 300_000, b"changed")
        edit(app / "Frameworks/F0.framework/F0", 15_000, b"changed")
        (app / "added.txt").write_bytes(b"new")
        (app / "PkgInfo").unlink()
        # Ksign's tools edit load commands and put the time back.
        for name in ("Frameworks/F1.framework/F1", "Frameworks/roomy.dylib"):
            edit(app / name, 1500, b"changed", keep_time=True)

    run("old iOS", sha256_only=False)
    (library / "Info.plist").write_bytes(plistlib.dumps({**info, "MinimumOSVersion": "15.0"}))
    hashes.unlink()
    subprocess.run([*sign, library.parent / "none.app"], cwd=work, capture_output=True)  # no such app: no file
    check(not hashes.exists(), "hashes of a missing app")
    prepared = work / "prepared" / "Test.app"
    shutil.copytree(library, prepared, symlinks=True)
    subprocess.run([*sign, prepared], cwd=work, capture_output=True, check=True)
    check(hashes.exists(), "hashes not written")
    run("unchanged")
    run("changed", changes)
    good = hashes.read_bytes()
    hashes.write_bytes(good[:len(good) // 2])
    run("cut file")
    hashes.write_bytes(good[:5000] + bytes([good[5000] ^ 1]) + good[5001:])
    run("damaged file")


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    large = "--large" in sys.argv
    if not args:
        sys.exit(__doc__)
    with tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR")) as folder:
        work = pathlib.Path(folder)
        make_identity(work)
        source = work / "Source.app"
        make_app(source, random.Random(7), large)
        signed = []
        for label, tool in zip(("new", "old"), args):
            for attempt in range(3 if large else 1):
                app = work / label / "Test.app"
                shutil.rmtree(app, ignore_errors=True)
                shutil.copytree(source, app, symlinks=True)
                os.sync()
                start = time.time()
                done = subprocess.run([pathlib.Path(tool).resolve(), "-f", "-k", "key.pem", "-m", "test.mobileprovision",
                                       "-b", "com.example.renamed", app], cwd=work, capture_output=True, text=True)
                seconds = time.time() - start
                if done.returncode != 0:
                    print(done.stdout[-1500:], done.stderr[-2000:], "exit code", done.returncode)
                    sys.exit(f"{label}: signing failed")
                if large:
                    print(f"{label}: signed in {seconds:.2f} s")
            count = verify_tree(app, work)
            print(f"{label}: {count} signatures checked, {len(failures)} problem(s)")
            signed.append(app)
        # The same app for iOS 15 and later.
        app = work / "ios15" / "Test.app"
        shutil.copytree(source, app, symlinks=True)
        info = plistlib.loads((app / "Info.plist").read_bytes())
        (app / "Info.plist").write_bytes(plistlib.dumps({**info, "MinimumOSVersion": "15.0"}))
        start = time.time()
        subprocess.run([pathlib.Path(args[0]).resolve(), "-f", "-k", "key.pem", "-m", "test.mobileprovision",
                        "-b", "com.example.renamed", app], cwd=work, capture_output=True, check=True)
        print(f"iOS 15 app: signed in {time.time() - start:.2f} s, "
              f"{verify_tree(app, work, sha256_only=True)} signatures checked, {len(failures)} problem(s)")
        check_known_hashes(app_source=source, tool=pathlib.Path(args[0]).resolve(), work=work)
        if len(signed) == 2:
            compare_trees(signed[1], signed[0])
            print(f"compared with upstream, {len(failures)} problem(s)")
    for failure in failures[:30]:
        print("FAIL", failure)
    if failures:
        sys.exit(1)
    print("PASS")


main()
