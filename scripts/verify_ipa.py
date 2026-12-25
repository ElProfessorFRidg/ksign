import os, plistlib, stat, struct, sys, zipfile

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
METADATA = ["META-INF/", "META-INF/com.apple.ZipMetadata.plist"]
names = set(archive.namelist())
if METADATA[0] in names:
    # Streamable: the metadata comes first and counts every other record, as in
    # Apple's archives, and each local header is complete (iOS does not wait for
    # the central directory).
    infos = sorted(archive.infolist(), key=lambda info: info.header_offset)
    assert [info.filename for info in infos[:2]] == METADATA, "metadata is not first"
    metadata = plistlib.loads(archive.read(METADATA[1]))
    assert metadata["RecordCount"] == len(infos) - 2, metadata
    assert metadata["TotalUncompressedBytes"] == sum(info.file_size for info in infos[2:]), metadata
    assert metadata["Version"] == 2, metadata
    standard = {metadata["StandardDirectoryPerms"] & 0xFFFF, metadata["StandardFilePerms"] & 0xFFFF}
    with open(ipa, "rb") as handle:
        position = 0
        for info in infos:
            assert info.header_offset == position, ("gap before", info.filename)
            handle.seek(position)
            _, _, flags, _, _, _, crc, packed, size, name, extra = struct.unpack("<IHHHHHIIIHH", handle.read(30))
            assert (flags & 8, crc, packed, size) == (0, info.CRC, info.file_size, info.file_size), info.filename
            handle.seek(name, 1)
            field = handle.read(extra)
            mode = info.external_attr >> 16
            assert field == (b"" if mode in standard else struct.pack("<2sHH", b"SZ", 2, mode)), ("mode", info.filename)
            position += 30 + name + extra + size
    names -= set(METADATA)
assert names == expected, ("entries differ", sorted(names ^ expected)[:5])
for info in archive.infolist():
    if info.filename == "Payload/" or info.filename in METADATA:
        continue
    path = os.path.join(parent, info.filename[len("Payload/"):]).rstrip("/")
    mode = os.lstat(path).st_mode
    assert info.external_attr >> 16 == mode, ("mode", info.filename)
    # Only packages compressed on purpose ("level" in the name) may be deflated.
    stored = info.compress_type == zipfile.ZIP_STORED
    assert stored or ("level" in os.path.basename(ipa) and info.compress_type == zipfile.ZIP_DEFLATED), ("method", info.filename)
    if stat.S_ISLNK(mode):
        assert archive.read(info) == os.readlink(path).encode(), ("link", info.filename)
    elif stat.S_ISREG(mode):
        with open(path, "rb") as handle:
            assert archive.read(info) == handle.read(), ("data", info.filename)
print(f"{os.path.basename(ipa)}: {len(names)} entries match the app")
