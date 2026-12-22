#!/bin/bash
# Read-only dependency preflight. Never installs tools, signs, starts a service or logs in.
set -euo pipefail
[[ $(uname -s) == Darwin ]] || { echo 'BLOCKED: full macOS/Xcode build host required'; exit 2; }
for tool in xcrun xcodebuild cmake gperf; do
  command -v "$tool" >/dev/null || { echo "BLOCKED: missing build tool $tool"; exit 2; }
done
sdk=$(xcrun --sdk appletvos --show-sdk-path)
[[ -d "$sdk" ]] || { echo 'BLOCKED: missing AppleTVOS SDK'; exit 2; }
xcrun --sdk appletvos clang --version | head -n 1
xcodebuild -version
cmake --version | head -n 1
gperf --version | head -n 1
if [[ $# -ne 1 ]]; then
  echo 'BLOCKED: supply the prepared tvOS OpenSSL prefix to verify native library dependencies'; exit 2
fi
prefix=$1
for archive in libcrypto.a libssl.a; do
  file="$prefix/lib/$archive"
  [[ -f "$file" ]] || { echo "BLOCKED: missing $archive"; exit 2; }
  xcrun lipo "$file" -verify_arch arm64
  # Fail if a host macOS/iOS archive was accidentally supplied with the same CPU architecture.
  xcrun otool -l "$file" 2>/dev/null | awk '
    /LC_VERSION_MIN_TVOS/ { seen=1 }
    /platform/ { seen=1; if ($2 != "TVOS" && $2 != "3") wrong=1 }
    END { exit (!seen || wrong) }
  ' || { echo "BLOCKED: tvOS platform metadata not verified for $archive"; exit 2; }
done
[[ -f "$prefix/include/openssl/ssl.h" ]] || { echo 'BLOCKED: missing OpenSSL headers'; exit 2; }
echo 'PASS: build tools and tvOS OpenSSL prerequisites verified; TDLib build/link still required'
