import os, stat, sys, zipfile

# Every file of the app must be in the IPA, byte for byte, with its mode.
ipa, app = sys.argv[1], sys.argv[2]
archive = zipfile.ZipFile(ipa)
assert archive.testzip() is None, "CRC mismatch"
parent = os.path.dirname(app)
expected = {"Payload/"}
for folder, dirs, files in os.walk(app):
    relative = os.path.relpath(folder, parent)
    expected.add("Payload/" + relative + "/")
    for name in files + [d for d in dirs if os.path.islink(os.path.join(folder, d))]:
        expected.add("Payload/" + relative + "/" + name)
names = set(archive.namelist())
assert names == expected, ("entries differ", sorted(names ^ expected)[:5])
for info in archive.infolist():
    if info.filename == "Payload/":
        continue
    path = os.path.join(parent, info.filename[len("Payload/"):]).rstrip("/")
    mode = os.lstat(path).st_mode
    assert info.external_attr >> 16 == mode, ("mode", info.filename)
    assert info.compress_type == zipfile.ZIP_STORED, ("method", info.filename)
    if stat.S_ISLNK(mode):
        assert archive.read(info) == os.readlink(path).encode(), ("link", info.filename)
    elif stat.S_ISREG(mode):
        with open(path, "rb") as handle:
            assert archive.read(info) == handle.read(), ("data", info.filename)
print(f"{os.path.basename(ipa)}: {len(names)} entries match the app")
