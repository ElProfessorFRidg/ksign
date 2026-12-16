#!/bin/bash
set -euo pipefail
CHECK_DIR=$(mktemp -d)
trap 'rm -rf "$CHECK_DIR"' EXIT

# The app's packer and CRC code, compiled as in the app (C through a bridging header).
xcrun clang -O2 -c Ksign/Utilities/Packaging/KSCRC32.c -o "$CHECK_DIR/KSCRC32.o"
xcrun swiftc -O -swift-version 5 -parse-as-library \
  -import-objc-header Ksign/Utilities/Packaging/KSCRC32.h \
  Ksign/Utilities/Packaging/IPAPacker.swift \
  scripts/PackagingChecks.swift \
  "$CHECK_DIR/KSCRC32.o" -lz \
  -o "$CHECK_DIR/packaging-checks"
"$CHECK_DIR/packaging-checks" "$CHECK_DIR/work"

APP="$CHECK_DIR/work/Check App.app"
for IPA in plain zip64; do
  unzip -tq "$CHECK_DIR/work/$IPA.ipa"
  python3 scripts/verify_ipa.py "$CHECK_DIR/work/$IPA.ipa" "$APP"
done
# The same archive through ditto, the unzip macOS uses for app bundles.
ditto -x -k "$CHECK_DIR/work/plain.ipa" "$CHECK_DIR/extracted"
diff -r "$CHECK_DIR/extracted/Payload/Check App.app" "$APP"
echo "Packaging: unzip, zipfile and ditto agree with the app folder."
