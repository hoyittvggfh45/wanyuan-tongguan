#!/bin/sh
# 构建磁力边下边播引擎 arm64 .so 进 jniLibs（整包带）；
# 热补丁 bundle 时把同一 .so 放 native/libhmagnet.so 下发。
set -eu
cd "$(dirname "$0")"
if ! command -v go >/dev/null 2>&1; then
  export PATH="$HOME/workspace/tools/go/bin:$PATH"
fi
export GOPROXY="${GOPROXY:-https://goproxy.cn,direct}"
export GOSUMDB="${GOSUMDB:-off}"
export GOFLAGS="${GOFLAGS:--mod=mod}"
NDK="${ANDROID_NDK_HOME:-$HOME/workspace/tools/android-sdk/ndk/28.2.13676358}"
CC="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android21-clang"
CXX="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android21-clang++"
OUT="../../android/app/src/main/jniLibs/arm64-v8a/libhmagnet.so"
mkdir -p "$(dirname "$OUT")"
CGO_ENABLED=1 GOOS=android GOARCH=arm64 CC="$CC" CXX="$CXX" \
  go build -tags nosqlite -buildmode=c-shared -trimpath \
  -ldflags="-s -w -checklinkname=0" -o "$OUT" .
rm -f "${OUT%.so}.h"
ls -l "$OUT"
