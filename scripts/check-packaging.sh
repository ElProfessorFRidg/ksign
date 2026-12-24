#!/bin/bash
set -euo pipefail
CHECK_DIR=$(mktemp -d)
trap 'rm -rf "$CHECK_DIR"' EXIT

# The app's packer and C code, compiled as in the app (through a bridging header).
P="$PWD/Ksign/Utilities/Packaging"
(cd "$CHECK_DIR" && xcrun clang -O3 -w -c "$P"/libdeflate/lib/*.c && xcrun clang -O3 -w -c "$P"/libdeflate/lib/arm/cpu_features.c -o arm.o \
  && xcrun clang -O3 -w -c "$P"/libdeflate/lib/x86/cpu_features.c -o x86.o && xcrun clang -O3 -c "$P"/KSCRC32.c "$P"/KSDeflate.c)
printf '#include "%s/KSCRC32.h"\n#include "%s/KSDeflate.h"\n' "$P" "$P" > "$CHECK_DIR/bridge.h"
xcrun swiftc -O -swift-version 5 -parse-as-library \
  -import-objc-header "$CHECK_DIR/bridge.h" \
  Ksign/Utilities/Packaging/IPAPacker.swift \
  Ksign/Utilities/Packaging/StoredPackage.swift \
  scripts/PackagingChecks.swift \
  "$CHECK_DIR"/*.o -lz \
  -o "$CHECK_DIR/packaging-checks"
"$CHECK_DIR/packaging-checks" "$CHECK_DIR/work"

APP="$CHECK_DIR/work/Check App.app"
for IPA in plain streamable zip64 level1 level6 level9 zip64-level6; do
  unzip -tq "$CHECK_DIR/work/$IPA.ipa"
  python3 scripts/verify_ipa.py "$CHECK_DIR/work/$IPA.ipa" "$APP"
done
# The same archive through ditto, the unzip macOS uses for app bundles.
ditto -x -k "$CHECK_DIR/work/plain.ipa" "$CHECK_DIR/extracted"
diff -r "$CHECK_DIR/extracted/Payload/Check App.app" "$APP"
echo "Packaging: unzip, zipfile and ditto agree with the app folder."

# iOS receives an app through SZExtractor: it must extract the streamable package
# as it arrives, files, modes and symlinks included. The plain package is only
# there to compare: its line says what iOS did with Ksign's packages before.
xcrun clang -fobjc-arc -Wall -framework Foundation scripts/streaming_zip_check.m -o "$CHECK_DIR/streaming-check"
"$CHECK_DIR/streaming-check" "$CHECK_DIR/work/plain.ipa" "$CHECK_DIR/plain" || true
"$CHECK_DIR/streaming-check" "$CHECK_DIR/work/streamable.ipa" "$CHECK_DIR/streamed" stream
diff -r "$CHECK_DIR/streamed/Payload/Check App.app" "$APP"
modes() { (cd "$1" && find . -exec stat -f '%Sp %N' {} + | sort -k 2); }
diff <(modes "$CHECK_DIR/streamed/Payload/Check App.app") <(modes "$APP")
echo "Streaming: Apple's extractor rebuilt the app from the stream."
