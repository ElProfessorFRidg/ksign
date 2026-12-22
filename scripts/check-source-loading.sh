#!/bin/bash
set -euo pipefail
CHECK_DIR=$(mktemp -d)
trap 'rm -rf "$CHECK_DIR"' EXIT

# Compile the actual networking service under its package's Swift 6 language mode.
xcrun swiftc -swift-version 6 -parse-as-library -emit-module -module-name NimbleJSON \
  NimbleKit/Sources/NimbleJSON/NBFetchService.swift \
  -o "$CHECK_DIR/NimbleJSON.swiftmodule"

# Exercise repository decoding and networking together on the macOS runner.
xcrun swiftc -O -swift-version 5 -parse-as-library \
  AltSourceKit/Sources/AltSourceKit/Models/ASRepository.swift \
  AltSourceKit/Sources/AltSourceKit/Models/ASRepository+FastDecode.swift \
  NimbleKit/Sources/NimbleJSON/NBFetchService.swift \
  scripts/SourceLoadingChecks.swift \
  -o "$CHECK_DIR/source-checks"
"$CHECK_DIR/source-checks"

# The app list and its search, including the crash after adding a source.
xcrun clang -O2 -Wall -Wextra -Werror -std=gnu11 -c Ksign/Utilities/Search/KSFind.c -o "$CHECK_DIR/KSFind.o"
xcrun swiftc -O -swift-version 5 -parse-as-library \
  -import-objc-header Ksign/Utilities/Search/KSFind.h "$CHECK_DIR/KSFind.o" \
  AltSourceKit/Sources/AltSourceKit/Models/ASRepository.swift \
  AltSourceKit/Sources/AltSourceKit/Extensions/Array/Array+safe.swift \
  Ksign/Views/Sources/Apps/SourceAppsIndex.swift \
  scripts/SourceSearchChecks.swift \
  -o "$CHECK_DIR/search-checks"
"$CHECK_DIR/search-checks"
