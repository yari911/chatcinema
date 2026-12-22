#!/bin/bash
# Prepared source only. Run on an explicitly approved ephemeral macOS build host.
set -euo pipefail
[[ $(uname -s) == Darwin ]] || { echo 'BLOCKED: requires macOS/full Xcode'; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
exec > >(tee "$here/native-build.log") 2>&1
for tool in git cmake gperf grealpath xcrun xcodebuild swift; do
  command -v "$tool" >/dev/null || { echo "BLOCKED: missing $tool"; exit 2; }
done
sdk=$(xcrun --sdk appletvos --show-sdk-path)
work="$here/native-work"
[[ ! -e "$work" ]] || { echo 'BLOCKED: prior build exists; inspect it before retry'; exit 2; }
[[ "$work" != *' '* ]] || { echo 'BLOCKED: OpenSSL builder requires a path without spaces'; exit 2; }
mkdir "$work"
# Isolated logic tests use synthetic fixtures, no native transport or credentials.
swift test --package-path "$root" --scratch-path "$work/core-tests"
git clone --no-checkout --filter=blob:none https://github.com/tdlib/td.git "$work/td"
git -C "$work/td" checkout --detach 4c6377aa7386c39217878a9a56d581922ad37ca4
[[ $(git -C "$work/td" rev-parse HEAD) == 4c6377aa7386c39217878a9a56d581922ad37ca4 ]]
git clone --no-checkout --filter=blob:none https://github.com/beeware/Python-Apple-support.git "$work/openssl-builder"
git -C "$work/openssl-builder" checkout --detach 6f43aba0ddd5a9f52f39775d0141bd4363614020
[[ $(git -C "$work/openssl-builder" rev-parse HEAD) == 6f43aba0ddd5a9f52f39775d0141bd4363614020 ]]
git -C "$work/openssl-builder" apply --check "$work/td/example/ios/Python-Apple-support.patch"
git -C "$work/openssl-builder" apply "$work/td/example/ios/Python-Apple-support.patch"
mkdir -p "$work/openssl-builder/downloads"
archive="$work/openssl-builder/downloads/openssl-3.5.9.tar.gz"
curl --fail --location --proto '=https' --tlsv1.2 --max-time 180 \
  https://github.com/openssl/openssl/releases/download/openssl-3.5.9/openssl-3.5.9.tar.gz -o "$archive"
printf '%s  %s\n' 603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a "$archive" | shasum -a 256 -c -
# Command-line override prevents using the old 3.1.5 selected by the reference patch.
make -C "$work/openssl-builder" OPENSSL_VERSION=3.5.9 TARGETS-tvOS=appletvos.arm64 OpenSSL-tvOS
ssl="$work/openssl-builder/merge/tvOS/openssl"
bash "$here/preflight-native.sh" "$ssl"
cmake -S "$work/td" -B "$work/generate" -DTD_GENERATE_SOURCE_FILES=ON -DCMAKE_BUILD_TYPE=Release
cmake --build "$work/generate" --parallel 3
cmake -S "$work/td" -B "$work/tvos" -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_TOOLCHAIN_FILE="$work/td/CMake/iOS.cmake" -DIOS_PLATFORM=TVOS \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 \
  -DOPENSSL_FOUND=1 -DOPENSSL_INCLUDE_DIR="$ssl/include" \
  -DOPENSSL_CRYPTO_LIBRARY="$ssl/lib/libcrypto.a" -DOPENSSL_SSL_LIBRARY="$ssl/lib/libssl.a" \
  -DOPENSSL_LIBRARIES="$ssl/lib/libcrypto.a;$ssl/lib/libssl.a" \
  -DTD_ENABLE_JNI=OFF -DTD_ENABLE_DOTNET=OFF
cmake --build "$work/tvos" --target tdjson --parallel 3
lib="$work/tvos/libtdjson.dylib"
[[ -f "$lib" ]] || { echo 'BLOCKED: expected native TDLib library missing'; exit 2; }
xcrun lipo "$lib" -verify_arch arm64
xcrun otool -l "$lib" > "$work/tdjson-load-commands.txt"
awk '/LC_VERSION_MIN_TVOS/ {seen=1} /platform/ {seen=1; if ($2 != "TVOS" && $2 != "3") wrong=1} END {exit(!seen || wrong)}' "$work/tdjson-load-commands.txt"
xcrun nm -gU "$lib" > "$work/tdjson-symbols.txt"
for symbol in td_json_client_create td_json_client_send td_json_client_receive td_json_client_execute td_json_client_destroy; do
  grep -q "_$symbol$" "$work/tdjson-symbols.txt" || { echo "BLOCKED: missing C ABI $symbol"; exit 2; }
done
xcrun install_name_tool -id @rpath/libtdjson.dylib "$lib"
# Real native linker check, not just a declaration-only typecheck.
xcrun swiftc -emit-library -sdk "$sdk" -target arm64-apple-tvos17.0 \
  -I "$root/CTDJSON" -L "$work/tvos" -ltdjson \
  "$root/TelegramSession.swift" "$root/NativeVideoCatalog.swift" "$root/TDLibTransport.swift" \
  "$root/NativeRangeReader.swift" "$root/NativeHTTPRange.swift" \
  -o "$work/ChatCinemaNativeAdapter.dylib"
shasum -a 256 "$lib" "$work/ChatCinemaNativeAdapter.dylib" > "$work/native-sha256.txt"
echo 'PASS: native dependency and adapter link; app UI, account login and real media still unverified'

bash "$here/build-oss-app.sh"
