#!/usr/bin/env bash
# 仓库热更新打包（2026-12-15 用户令「从仓库热更新」，不用
# Shorebird 账号）：补丁 = 新代码构建出的 libapp.so，清单与
# 补丁文件放公开仓库 fanren-apk-plugins（hotpatch/manifest.json
# + Release 资产），壳从仓库拉取验 SHA-256 后落盘，重启生效
# 不用重装。
#
# 全版本+补丁包（2026-12-19 用户令所有版本支持热更新、
# 不能热更新的也要热更新）：环境变量 HOTPATCH_MIN_BASE /
# HOTPATCH_MAX_BASE / HOTPATCH_TARGET_VERSION /
# HOTPATCH_TARGET_CODE / HOTPATCH_NOTES / HOTPATCH_PERMISSIONS
# 给条目带适用范围与目标版，旧基线直接热更到目标版；
# pack-bundle 把 libapp+native/assets/python/dex/exec 打成
# 补丁包 zip，原生库/资产/Python/dex 一并热更。逐基线条目
# 生成见 scripts/hotpatch_all_bases.mjs。唯一硬边界是
# AndroidManifest 新权限/组件（安装期声明），条目带
# permissions 时壳核对明示，缺的仍须整包。
#
# 用法：
#   scripts/hot_update.sh pack <基线versionCode> <补丁号> [auth|test]
#   scripts/hot_update.sh pack-bundle <暂存目录> <基线versionCode> <补丁号> [auth|test]
# 例：scripts/hot_update.sh pack 202612133 1 auth
# 暂存目录结构：libapp.so、native/*.so、assets/**、
#   python/**、dex/*.dex、exec/*（任一可缺，至少一件）
#
# 产物：build/hotpatch/<flavor>-<基线>-<补丁号>/libapp.so +
# manifest-entry.json。发布两步（用现有 GitHub 令牌，与在线库/
# 市场同路，不新增账号）：
#   1. fanren-apk-plugins 建 Release
#      hotpatch-<flavor>-<基线>-<补丁号>，上传 libapp.so；
#   2. 把 manifest-entry.json 并入该仓 hotpatch/manifest.json
#      的 patches 数组后提交，jsDelivr purge 清单地址。
# 壳侧清单地址与校验口径见 lib/services/hot_update.dart。
set -euo pipefail
cd "$(dirname "$0")/.."

cmd="${1:-}"
bundle_dir=""
if [ "$cmd" = "pack-bundle" ]; then
  if [ $# -lt 4 ]; then
    echo "用法: $0 pack-bundle <暂存目录> <基线versionCode> <补丁号> [auth|test]" >&2
    exit 1
  fi
  bundle_dir="$2"
  base_code="$3"
  patch="$4"
  flavor="${5:-auth}"
elif [ "$cmd" = "pack" ] && [ $# -ge 3 ]; then
  base_code="$2"
  patch="$3"
  flavor="${4:-auth}"
else
  echo "用法: $0 pack <基线versionCode> <补丁号> [auth|test]" >&2
  echo "      $0 pack-bundle <暂存目录> <基线versionCode> <补丁号> [auth|test]" >&2
  exit 1
fi
case "$flavor" in
  auth) defines=() ;;
  test) defines=(--dart-define=HMYS_TEST=true); export HMYS_TEST=1 ;;
  *) echo "flavor 只认 auth|test" >&2; exit 1 ;;
esac

flutter_bin="${FLUTTER_BIN:-flutter}"
flutter_version="$("$flutter_bin" --version --machine 2>/dev/null \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["frameworkVersion"])' \
  || echo "${FLUTTER_VERSION:-3.50.0}")"
echo "基线 versionCode=$base_code 补丁$patch flavor=$flavor Flutter $flutter_version"

if [ "$cmd" = "pack-bundle" ]; then
  out="build/hotpatch/$flavor-$base_code-$patch"
  mkdir -p "$out"
  # dex 热更新与原热更新合并（2026-12-23 用户令）：暂存目录没带
  # dex 时现编入口 dex 并入同一 bundle（dex/classes.dex），
  # 原生通道件随补丁走不再等整包。HOTPATCH_NO_DEX=1 逃生
  # （给 dex 加载机制之前的旧基线发包时用）。
  if [ "${HOTPATCH_NO_DEX:-}" != "1" ] \
      && ! ls "$bundle_dir"/dex/*.dex >/dev/null 2>&1; then
    mkdir -p "$bundle_dir/dex"
    scripts/build_hotpatch_dex.sh "$bundle_dir/dex/classes.dex"
  fi
  python3 - "$bundle_dir" "$out" "$flavor" "$base_code" "$patch" "$flutter_version" <<'PYEOF'
import hashlib, json, os, sys, zipfile
src, out, flavor, base, patch, flutter = sys.argv[1:7]
allowed = []
for root, _dirs, names in os.walk(src):
    for name in names:
        rel = os.path.relpath(os.path.join(root, name), src).replace(os.sep, '/')
        parts = rel.split('/')
        ok = (
            rel == 'libapp.so'
            or (len(parts) == 2 and parts[0] == 'native' and rel.endswith('.so'))
            or (len(parts) >= 2 and parts[0] in ('assets', 'python'))
            or (len(parts) == 2 and parts[0] == 'dex' and rel.endswith('.dex'))
            or (len(parts) == 2 and parts[0] == 'exec')
        )
        if not ok:
            sys.exit(f'补丁包不认的路径: {rel}（只认 libapp.so/native/*.so/assets/**/'
                     'python/**/dex/*.dex/exec/*）')
        allowed.append(rel)
if not allowed:
    sys.exit('补丁包暂存目录为空')
# 原生库加载顺序：libflutter 最前，其余按路径；libapp 次之。
def order_key(rel):
    if rel == 'native/libflutter.so':
        return (0, rel)
    if rel.startswith('native/'):
        return (1, rel)
    if rel == 'libapp.so':
        return (2, rel)
    return (3, rel)
allowed.sort(key=order_key)
files = []
zip_path = os.path.join(out, 'bundle.zip')
with zipfile.ZipFile(zip_path, 'w', zipfile.ZIP_DEFLATED) as z:
    for rel in allowed:
        data = open(os.path.join(src, rel), 'rb').read()
        files.append({
            'path': rel,
            'sha256': hashlib.sha256(data).hexdigest(),
            'size': len(data),
        })
        z.writestr(rel, data)
data = open(zip_path, 'rb').read()
tag = f'hotpatch-{flavor}-{base}-{patch}'
url = (f'https://github.com/hoyittvggfh45/fanren-apk-plugins'
       f'/releases/download/{tag}/bundle.zip')
entry = {
    'flavor': flavor,
    'baseVersionCode': int(base),
    'patch': int(patch),
    'flutter': flutter,
    'url': url,
    'mirrors': [f'https://gh-proxy.playdreamer.cn/{url}',
                f'https://gh-proxy.com/{url}',
                f'https://gh-proxy.org/{url}'],
    'sha256': hashlib.sha256(data).hexdigest(),
    'size': len(data),
    'kind': 'bundle',
    'files': files,
}
for env, key, cast in [
    ('HOTPATCH_MIN_BASE', 'minBaseVersionCode', int),
    ('HOTPATCH_MAX_BASE', 'maxBaseVersionCode', int),
    ('HOTPATCH_TARGET_CODE', 'targetVersionCode', int),
    ('HOTPATCH_TARGET_VERSION', 'targetVersion', str),
    ('HOTPATCH_NOTES', 'notes', str),
]:
    value = os.environ.get(env, '')
    if value:
        entry[key] = cast(value)
perms = os.environ.get('HOTPATCH_PERMISSIONS', '')
if perms:
    entry['permissions'] = [p.strip() for p in perms.split(',') if p.strip()]
with open(os.path.join(out, 'manifest-entry.json'), 'w') as f:
    json.dump(entry, f, ensure_ascii=False, indent=2)
print(json.dumps(entry, ensure_ascii=False, indent=2))
print(f'发布: fanren-apk-plugins 建 Release {tag} 上传 {zip_path}，'
      '再把 manifest-entry.json 并入 hotpatch/manifest.json 提交')
PYEOF
  # 补丁包加密传输（HM_HOTPATCH_ENC=1）：bundle.zip 加密成
  # bundle.zip.hmenc 上传，壳验签后解密再解包逐文件验。
  if [ "${HM_HOTPATCH_ENC:-}" = "1" ]; then
    node scripts/hardening/hmenc.mjs encrypt \
      "$out/bundle.zip" "$out/bundle.zip.hmenc" hotpatch-libapp
    python3 - "$out" <<'PYEOF'
import hashlib, json, os, sys
out = sys.argv[1]
entry = json.load(open(os.path.join(out, 'manifest-entry.json')))
enc = open(os.path.join(out, 'bundle.zip.hmenc'), 'rb').read()
entry['plainSha256'] = entry['sha256']
entry['plainSize'] = entry['size']
entry['sha256'] = hashlib.sha256(enc).hexdigest()
entry['size'] = len(enc)
entry['enc'] = 'hmenc1'
entry['url'] = entry['url'].replace('/bundle.zip', '/bundle.zip.hmenc')
entry['mirrors'] = [m.replace('/bundle.zip', '/bundle.zip.hmenc')
                    for m in entry['mirrors']]
json.dump(entry, open(os.path.join(out, 'manifest-entry.json'), 'w'),
          ensure_ascii=False, indent=2)
print('补丁包已加密: 上传 bundle.zip.hmenc，不要上传明文 bundle.zip')
PYEOF
  fi
  node scripts/sign_hotpatch_entry.mjs "$out/manifest-entry.json"
  exit 0
fi

# 与整包同口径构建（arm64 单架构、同 define），只取 libapp.so。
# --no-pub：依赖已解析时别再 pub get（本机出口代理会让 pub 挂死）。
# 混淆（2026-12-18 A 档）：--obfuscate 断类名/方法名恢复，
# 符号映射表只存签名备份目录（600），不入仓不进包；
# HM_SYMBOL_DIR 可覆盖，HM_NO_OBFUSCATE=1 逃生（旧基线补丁）。
symbol_dir="${HM_SYMBOL_DIR:-$HOME/workspace/hongmeng/signing_backup_wanyuan_20261210/hardening/symbols/hotpatch-$flavor-$base_code-$patch}"
obfuscate_args=()
if [ "${HM_NO_OBFUSCATE:-}" != "1" ]; then
  mkdir -p "$symbol_dir"
  chmod 700 "$(dirname "$symbol_dir")" 2>/dev/null || true
  obfuscate_args=(--obfuscate --split-debug-info="$symbol_dir")
  echo "混淆构建，符号表 -> $symbol_dir（私有，不入仓）"
fi
"$flutter_bin" build apk --release --no-pub --target-platform android-arm64 "${obfuscate_args[@]}" "${defines[@]}"
apk="build/app/outputs/flutter-apk/app-arm64-v8a-release.apk"
[ -f "$apk" ] || apk="build/app/outputs/flutter-apk/app-release.apk"
[ -f "$apk" ] || { echo "没找到构建产物 APK" >&2; exit 1; }

out="build/hotpatch/$flavor-$base_code-$patch"
mkdir -p "$out"
python3 - "$apk" "$out/libapp.so" <<'PY'
import sys, zipfile
apk, dest = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(apk) as z:
    names = [n for n in z.namelist() if n.endswith('lib/arm64-v8a/libapp.so')]
    if not names:
        sys.exit('APK 里没有 lib/arm64-v8a/libapp.so')
    data = z.read(names[0])
with open(dest, 'wb') as f:
    f.write(data)
print(f'libapp.so {len(data)} B')
PY

# 补丁本体加密传输（2026-12-18 A 档）：默认加密成
# libapp.so.hmenc 上传，公开仓不再明文送样；壳下载验签后
# 解密（双读旧明文补丁过渡）。HM_HOTPATCH_PLAIN=1 逃生：
# 给还没吃到解密代码的旧基线发补丁时必须用明文。
enc_file=""
if [ "${HM_HOTPATCH_PLAIN:-}" != "1" ]; then
  node scripts/hardening/hmenc.mjs encrypt \
    "$out/libapp.so" "$out/libapp.so.hmenc" hotpatch-libapp
  enc_file="$out/libapp.so.hmenc"
  echo "补丁已加密: $enc_file（上传这个，不要上传明文 libapp.so）"
else
  echo "警告: HM_HOTPATCH_PLAIN=1，明文补丁（仅旧基线过渡）"
fi

python3 - "$out" "$flavor" "$base_code" "$patch" "$flutter_version" "$enc_file" <<'PY'
import hashlib, json, os, sys
out, flavor, base, patch, flutter, enc_file = sys.argv[1:7]
path = os.path.join(out, 'libapp.so')
data = open(path, 'rb').read()
tag = f'hotpatch-{flavor}-{base}-{patch}'
asset = 'libapp.so.hmenc' if enc_file else 'libapp.so'
url = (f'https://github.com/hoyittvggfh45/fanren-apk-plugins'
       f'/releases/download/{tag}/{asset}')
entry = {
    'flavor': flavor,
    'baseVersionCode': int(base),
    'patch': int(patch),
    'flutter': flutter,
    'url': url,
    'mirrors': [f'https://gh-proxy.playdreamer.cn/{url}',
                f'https://gh-proxy.com/{url}',
                f'https://gh-proxy.org/{url}'],
    'sha256': hashlib.sha256(data).hexdigest(),
    'size': len(data),
}
for env, key, cast in [
    ('HOTPATCH_MIN_BASE', 'minBaseVersionCode', int),
    ('HOTPATCH_MAX_BASE', 'maxBaseVersionCode', int),
    ('HOTPATCH_TARGET_CODE', 'targetVersionCode', int),
    ('HOTPATCH_TARGET_VERSION', 'targetVersion', str),
    ('HOTPATCH_NOTES', 'notes', str),
]:
    value = os.environ.get(env, '')
    if value:
        entry[key] = cast(value)
perms = os.environ.get('HOTPATCH_PERMISSIONS', '')
if perms:
    entry['permissions'] = [p.strip() for p in perms.split(',') if p.strip()]
if enc_file:
    enc = open(enc_file, 'rb').read()
    entry['plainSha256'] = entry['sha256']
    entry['plainSize'] = entry['size']
    entry['sha256'] = hashlib.sha256(enc).hexdigest()
    entry['size'] = len(enc)
    entry['enc'] = 'hmenc1'
with open(os.path.join(out, 'manifest-entry.json'), 'w') as f:
    json.dump(entry, f, ensure_ascii=False, indent=2)
print(json.dumps(entry, ensure_ascii=False, indent=2))
print(f'发布: fanren-apk-plugins 建 Release {tag} 上传 {os.path.join(out, asset)}，'
      f'再把 manifest-entry.json 并入 hotpatch/manifest.json 提交')
PY
# 清单条目签名（壳验签，镜像只作传输）：私钥在签名备份目录，
# HOTPATCH_SIGN_KEY 可覆盖路径。签不了直接失败，不许发无签名
# 条目（148补丁4过渡豁免外新壳一律拒无签名补丁）。
node scripts/sign_hotpatch_entry.mjs "$out/manifest-entry.json"
