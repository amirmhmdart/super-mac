#!/bin/zsh
# Compiles the app's sources with the tests and runs them. Exits non-zero if any test fails.
set -e
cd "$(dirname "$0")/.."
SDK=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk 2>/dev/null | sort -V | tail -1)
[[ -n "$SDK" ]] || SDK=$(xcrun --sdk macosx --show-sdk-path)
mkdir -p build
swiftc -parse-as-library -swift-version 5 -sdk "$SDK" -D TESTING Sources/*.swift tests/*.swift -o build/supermac-tests
build/supermac-tests
