#!/usr/bin/env bash
# 热补丁 dex 编译（2026-12-23 用户令「添加这样的热更新和原来的
# 热更新合并」）：把 android/hotpatch-dex 的 Java 入口编成
# dex/classes.dex，随原 bundle 热补丁同包下发（libapp/native/
# exec/dex 并列，清单逐文件哈希签名照旧），151 起基线
# HotPatchStore DexClassLoader 加载 com.hongmeng.hotpatch.Entry。
#
# 用法：scripts/build_hotpatch_dex.sh [输出dex路径]
# 默认输出 build/hotpatch-dex/classes.dex。CI 在 android-apk.yml
# 里调本脚本，产物进 fqapp-arm64 artifact 的 hotpatch-dex/，
# 发布补丁时并入 bundle.zip 的 dex/classes.dex。
#
# 依赖定位（环境变量可覆盖）：JAVA_HOME/JAVAC、ANDROID_HOME/
# ANDROID_SDK_ROOT（platforms/android-*/android.jar 与
# build-tools/*/d8）、FLUTTER_ROOT/FLUTTER_BIN（flutter.jar）。
set -euo pipefail
cd "$(dirname "$0")/.."

out="${1:-build/hotpatch-dex/classes.dex}"
src_dir="android/hotpatch-dex/src"
[ -f "$src_dir/com/hongmeng/hotpatch/Entry.java" ] || {
  echo "缺 dex 入口源码: $src_dir/com/hongmeng/hotpatch/Entry.java" >&2
  exit 1
}

javac_bin="${JAVAC:-}"
if [ -z "$javac_bin" ] && [ -n "${JAVA_HOME:-}" ]; then
  javac_bin="$JAVA_HOME/bin/javac"
fi
if [ -z "$javac_bin" ]; then
  javac_bin="$(command -v javac || true)"
fi
if [ -z "$javac_bin" ]; then
  for cand in "$HOME"/workspace/tools/jdk/*/bin/javac; do
    [ -x "$cand" ] && javac_bin="$cand" && break
  done
fi
[ -n "$javac_bin" ] && [ -x "$javac_bin" ] || {
  echo "找不到 javac（设 JAVA_HOME 或 JAVAC）" >&2; exit 1; }
# d8 启动脚本靠 PATH 找 java，与 javac 同目录。
export PATH="$(dirname "$javac_bin"):$PATH"

sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [ -z "$sdk" ]; then
  for cand in "$HOME/workspace/tools/android-sdk" \
      /usr/local/lib/android/sdk "$HOME/Android/Sdk"; do
    [ -d "$cand/platforms" ] && sdk="$cand" && break
  done
fi
[ -n "$sdk" ] && [ -d "$sdk" ] || {
  echo "找不到 Android SDK（设 ANDROID_HOME）" >&2; exit 1; }

android_jar="$(ls -d "$sdk"/platforms/android-*/android.jar 2>/dev/null \
  | sort -V | tail -1 || true)"
[ -n "$android_jar" ] || { echo "SDK 里没有 platforms/android-*/android.jar" >&2; exit 1; }
d8_bin="$(ls -d "$sdk"/build-tools/*/d8 2>/dev/null | sort -V | tail -1 || true)"
[ -n "$d8_bin" ] && [ -x "$d8_bin" ] || {
  echo "SDK 里没有 build-tools/*/d8" >&2; exit 1; }

flutter_jar="${FLUTTER_JAR:-}"
if [ -z "$flutter_jar" ]; then
  roots=()
  [ -n "${FLUTTER_ROOT:-}" ] && roots+=("$FLUTTER_ROOT")
  if [ -n "${FLUTTER_BIN:-}" ]; then
    roots+=("$(cd "$(dirname "$FLUTTER_BIN")/.." && pwd)")
  fi
  if command -v flutter >/dev/null 2>&1; then
    roots+=("$(cd "$(dirname "$(command -v flutter)")/.." && pwd)")
  fi
  roots+=("$HOME/workspace/tools/flutter-3.50.0")
  for root in "${roots[@]}"; do
    cand="$root/bin/cache/artifacts/engine/android-arm64-release/flutter.jar"
    [ -f "$cand" ] && flutter_jar="$cand" && break
  done
fi
[ -n "$flutter_jar" ] && [ -f "$flutter_jar" ] || {
  echo "找不到 flutter.jar（设 FLUTTER_ROOT 或 FLUTTER_JAR）" >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/classes" "$work/dex" "$(dirname "$out")"

# CrawlerEngine 引用 catvod Spider 基类：必须真打进 dex。
# 2026-12-23 真机 MusicK 打开失败定根：151-154 整包里 Spider
# 没保名、被 R8 改名，模块 dex 按原名解析 create() 返回类型
# 失败（Failed to resolve return type ...Spider）。补丁 dex 带
# 一份原名 Spider 后，旧基线由补丁 loader 提供；今后整包已
# 加 proguard 保名，parent-first 会先用包内那份，不双份分脑。
spider_src="android/app/src/main/java/com/github/catvod/crawler/Spider.java"
[ -f "$spider_src" ] || { echo "缺 Spider 基类源码: $spider_src" >&2; exit 1; }
"$javac_bin" --release 8 -encoding UTF-8 \
  -cp "$android_jar" -d "$work/classes" "$spider_src"

# Java 8 字节码：旧基线 ART 直接认，不带 invokedynamic 字符串拼接
# 之外的现代特性依赖（lambda 走 d8 desugar，min-api 24 与 minSdk 同）。
# Entry.okhttpFetch 引 okhttp3（surrit 取字节通道）：通用
# 运行时 jar 须进 javac classpath，d8 时本就整包打入。
runtime_cp="$(ls android/hotpatch-dex/libs/*.jar | paste -sd: -)"
"$javac_bin" --release 8 -encoding UTF-8 \
  -cp "$android_jar:$flutter_jar:$work/classes:$runtime_cp" \
  -d "$work/classes" \
  $(find "$src_dir" -name '*.java' | sort)

# d8 只把入口类打进 dex；android.jar/flutter.jar 作 --lib 引用不打包，
# 运行时由基线类加载器（parent）提供。
# vpm 通用运行时（2027-01-01 用户真机三引擎打开失败
# Failed resolution of Lkotlin/jvm/internal/Intrinsics;，令适配
# 所有 vpm 通用）：Kotlin 写的 vpm 只带自身 dex、默认宿主提供
# kotlin-stdlib/协程/okhttp/okio/gson，整包 R8 后这些类不在
# APK 可见面、补丁 dex 也不带，模块入口类解析即失败。把通用
# 运行时 jar 一并 d8 进补丁 dex，vpm loader 父链经补丁 loader
# 即可解析，所有 vpm 通用不只某几个包。
runtime_jars=(android/hotpatch-dex/libs/*.jar)
[ -f "${runtime_jars[0]}" ] || {
  echo "缺 vpm 通用运行时 jar: android/hotpatch-dex/libs/" >&2; exit 1; }
"$d8_bin" --release --min-api 24 \
  --lib "$android_jar" --lib "$flutter_jar" \
  --output "$work/dex" \
  $(find "$work/classes" -name '*.class' | sort) \
  "${runtime_jars[@]}"

[ -f "$work/dex/classes.dex" ] || { echo "d8 没产出 classes.dex" >&2; exit 1; }
cp "$work/dex/classes.dex" "$out"

python3 - "$out" <<'PY'
import hashlib, sys
path = sys.argv[1]
data = open(path, 'rb').read()
assert data[:4] == b'dex\n', '不是 dex 魔数'
assert b'com/hongmeng/hotpatch/Entry' in data, 'dex 里没有入口类'
assert b'fqapp/hotpatch_dex' in data, 'dex 里没有 ping 通道'
# VPM 音乐模块宿主（2026-12-23）：宿主类 + 模块契约接口 + 通道
# 与 viewType 必须同 dex 下发，缺一模块在 151-154 打不开。
assert b'com/hongmeng/hotpatch/VpmModuleHost' in data, 'dex 里没有 VPM 宿主类'
assert b'com/fongmi/vodplus/module/ModuleEntry' in data, 'dex 里没有模块接口'
assert b'com/fongmi/vodplus/module/PageHost' in data, 'dex 里没有 PageHost 接口'
assert b'fqapp/vpm_module' in data, 'dex 里没有 vpm 通道'
assert b'fqapp/vpm_module_page' in data, 'dex 里没有 vpm viewType'
assert b'vpm_module' in data, 'dex ping features 没有 vpm_module'
# MusicK sdk11 契约（2026-12-23）：缺一模块加载即 NoClassDefFound。
for cls in (b'com/fongmi/vodplus/module/HostServices',
            b'com/fongmi/vodplus/module/ModuleSource',
            b'com/fongmi/vodplus/module/CrawlerEngine',
            b'com/fongmi/vodplus/module/SourceRequest',
            b'com/fongmi/vodplus/module/media/MediaResolver',
            b'com/fongmi/vodplus/module/media/ModuleMedia',
            b'com/fongmi/vodplus/module/media/ModuleLine',
            b'com/fongmi/vodplus/module/media/ModuleEpisode',
            b'com/github/catvod/crawler/Spider',
            # dr引擎 v1.7.15 proxyUrl 兜底调 Proxy.getPort。
            b'com/github/catvod/Proxy'):
    assert cls in data, 'dex 里没有 ' + cls.decode()
# MuseTV 市场适配批（2026-12-24）：新契约类与 apk/引擎通道
# 缺一对应模块装完打开黑屏或假记账。
for cls in (b'com/fongmi/vodplus/module/NativeLibraries',
            b'com/fongmi/vodplus/module/ModuleUi',
            b'com/fongmi/vodplus/module/PageWidgets',
            b'com/fongmi/vodplus/module/ProxyHost',
            b'com/fongmi/vodplus/module/VpnControl',
            b'com/fongmi/vodplus/module/VpnHost',
            b'packageInstalled', b'launchPackage',
            b'uninstallPackage', b'engineCall', b'loadModule'):
    assert cls in data, 'dex 里没有 ' + cls.decode()
# vpm 通用运行时必须真定义在 dex 里（2027-01-01 三引擎
# Intrinsics 解析失败）：缺一对应 Kotlin vpm 打开即失败。
for cls in (b'kotlin/jvm/internal/Intrinsics',
            b'kotlin/Unit', b'kotlinx/coroutines/BuildersKt',
            b'okhttp3/OkHttpClient', b'okio/Buffer', b'okhttpFetch',
            b'okhttp_fetch',
            b'com/google/gson/Gson'):
    assert cls in data, 'dex 里没有 vpm 运行时 ' + cls.decode()
print(f'hotpatch dex {path} {len(data)} B '
      f'sha256 {hashlib.sha256(data).hexdigest()}')
PY
