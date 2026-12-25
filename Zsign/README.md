# Zsign

From [khcrysalis/Zsign-Package](https://github.com/khcrysalis/Zsign-Package) at `c4ba9da`
(MIT, see `LICENSE`), itself based on [zhlynn/zsign](https://github.com/zhlynn/zsign).

It was a submodule. Ksign now keeps its own copy, because faster signing needs
changes here. The build files for other systems and the test packages are left out.

What differs from upstream:

- hashing uses CommonCrypto on Apple systems (the OpenSSL package is built
  without assembly, so it never uses the SHA instructions of the chip);
- pages are hashed two at a time on ARM (`src/common/sha256x2.cpp`);
- apps that need iOS 11 or later only get SHA-256 code directories, as with
  Apple's codesign, and the CMS then lists the hash of that directory;
- CMS signatures can be made from several threads;
- page hashes, files to list in `CodeResources` and independent binaries are
  handled on all cores (`src/common/parallel.cpp`);
- the executable of a nested bundle is signed once, not once as a file and
  again as a bundle;
- the biggest files and binaries start first, a signed executable is hashed
  right away, and unchanged files are hashed while nested bundles are signed;
- `ZMachO` unmaps its file (`Free` cleared the pointer first, so every
  injected, listed or edited binary stayed mapped), and the CMS and
  certificate readers free what they allocate;
- the hashes of an app can be made before signing (`src/hashes.cpp`, `-H`): they do
  not depend on the certificate. For binaries, the hash is also stopped just before
  the signature, so that only the new signature is read afterwards;
- a missing signature space is seen before hashing, and made by growing the
  file in place instead of copying it.

`scripts/zsign_checks.py` compares the result with an upstream build.
