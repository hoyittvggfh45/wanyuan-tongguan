#!/usr/bin/env bash
# 本地整包构建（2026-12-18 A 档加固口径，与 CI 同参数）：
#   资产加密 staging（加密后删明文+pubspec 换 .hmenc）→
#   flutter build --obfuscate --split-debug-info=<签名备份私有目录>
#   → 无论成败恢复明文资产与 pubspec（trap），工作树不留 staging。
# 符号表与主密钥只存签名备份目录（600/700），不入仓。
# 用法：scripts/hardening/build_release.sh [auth|test] [额外 flutter 参数...]
# HM_NO_ENCRYPT_ASSETS=1 跳过资产加密（明文双读）；HM_NO_OBFUSCATE=1 跳过混淆。
set -euo pipefail
cd "$(dirname "$0")/../.."

flavor="${1:-auth}"
if [ $# -gt 0 ]; then shift; fi
defines=()
case "$flavor" in
  auth) ;;
  test) defines=(--dart-define=HMYS_TEST=true); export HMYS_TEST=1 ;;
  *) echo "flavor 只认 auth|test" >&2; exit 1 ;;
esac

flutter_bin="${FLUTTER_BIN:-flutter}"
priv="${HM_PRIVATE_DIR:-$HOME/workspace/hongmeng/signing_backup_wanyuan_20261210/hardening}"
stamp="$(date +%Y%m%d%H%M%S)"
symbol_dir="${HM_SYMBOL_DIR:-$priv/symbols/release-$flavor-$stamp}"
mkdir -p "$symbol_dir"
chmod 700 "$priv" "$priv/symbols" 2>/dev/null || true

restore_staging() {
  # 恢复被 staging 删掉的明文资产与 pubspec，删 .hmenc 产物。
  git checkout -- pubspec.yaml assets/ 2>/dev/null || true
  find assets -name '*.hmenc' -delete 2>/dev/null || true
}
if [ "${HM_NO_ENCRYPT_ASSETS:-}" != "1" ]; then
  trap restore_staging EXIT
  node scripts/hardening/hmenc.mjs encrypt-assets --remove-plain
fi

obfuscate_args=()
if [ "${HM_NO_OBFUSCATE:-}" != "1" ]; then
  obfuscate_args=(--obfuscate --split-debug-info="$symbol_dir")
  echo "混淆构建，符号表 -> $symbol_dir（私有，不入仓）"
fi

"$flutter_bin" build apk --release --target-platform android-arm64 \
  "${obfuscate_args[@]}" "${defines[@]}" "$@"
echo "构建完成。符号表在 $symbol_dir，崩溃栈靠它还原，勿删勿入仓。"
