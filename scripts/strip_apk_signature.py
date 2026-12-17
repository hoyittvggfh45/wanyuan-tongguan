#!/usr/bin/env python3
"""把已签名 APK 剥成未签名基础包（2026-12-17 用户令：不预设签名，
构建未签名包，改为鉴权签名——机器人分发 30 万签名证书一人一证书
绑 TG，领取时用本人证书签名注入）。

剥法：逐条目拷贝 ZIP，丢 v1 签名文件（META-INF/*.SF|*.RSA|*.EC|
*.DSA 与签名清单 MANIFEST.MF 中的签名段由 apksigner 重签时重建，
整份丢弃）；APK Signing Block（v2/v3）不在 ZIP 条目区，拷贝条目
天然不带。条目压缩方式与顺序原样保留；.so 对齐由调用方 zipalign
-f 16 恢复（未签名包只作领取签名底包，不直接安装）。
用法：strip_apk_signature.py <in.apk> <out.apk>
"""
import re
import sys
import zipfile

SIG_FILE = re.compile(r"^META-INF/[^/]+\.(SF|RSA|EC|DSA)$", re.I)


def strip(src: str, dst: str) -> int:
    dropped = 0
    with zipfile.ZipFile(src) as zin, zipfile.ZipFile(
            dst, "w", zipfile.ZIP_DEFLATED) as zout:
        for info in zin.infolist():
            if SIG_FILE.match(info.filename) or \
                    info.filename == "META-INF/MANIFEST.MF":
                dropped += 1
                continue
            data = zin.read(info.filename)
            out = zipfile.ZipInfo(info.filename, info.date_time)
            out.compress_type = info.compress_type
            out.external_attr = info.external_attr
            zout.writestr(out, data)
    return dropped


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: strip_apk_signature.py <in.apk> <out.apk>")
        return 2
    dropped = strip(sys.argv[1], sys.argv[2])
    print(f"unsigned base written {sys.argv[2]} dropped_sig_files={dropped}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
