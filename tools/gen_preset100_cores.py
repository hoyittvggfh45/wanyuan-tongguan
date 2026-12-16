#!/usr/bin/env python3
"""生成 assets/auth/core_preset100.bin：机器人预设100签名证书
（2026-12-17 用户令）各自一份鉴权核心密文打包。
壳核心密钥按自身签名指纹派生（lib/auth/auth_gate.dart），
换预设证书重签的包必须带对应指纹的核心才解得开，否则闪退。
格式：ZKP1 + count(u16be) + 每份 len(u16be)+ZKA1 blob。
指纹清单 tools/tg_auth_worker/preset100_fingerprints.json
（公开信息；私钥只在 GitHub Secret 与本地600备份，不入仓）。"""
import hashlib
import hmac
import json
import os
import struct
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from gen_auth_core import SEED, TG_PUB_FP, derive  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FPS = os.path.join(ROOT, "tools/tg_auth_worker/preset100_fingerprints.json")
OUT = os.path.join(ROOT, "assets/auth/core_preset100.bin")


def core_blob(self_sig: str) -> bytes:
    plain = json.dumps(
        {"v": 1,
         "seed": hashlib.sha256(
             (self_sig + TG_PUB_FP + SEED).encode()).hexdigest(),
         "issued": "2026-12-17"},
        separators=(",", ":")).encode()
    pad = 16 - len(plain) % 16
    plain += bytes([pad]) * pad
    iv = os.urandom(16)
    enc, mac = derive(self_sig)
    ct = subprocess.run(
        ["openssl", "enc", "-aes-256-cbc", "-K", enc.hex(),
         "-iv", iv.hex(), "-nosalt"],
        input=plain, capture_output=True, check=True).stdout
    tag = hmac.new(mac, iv + ct, hashlib.sha256).digest()
    return b"ZKA1" + iv + tag + ct


def main() -> int:
    fps = json.load(open(FPS))
    assert len(fps) == 100, len(fps)
    out = bytearray(b"ZKP1" + struct.pack(">H", len(fps)))
    for f in sorted(fps, key=lambda x: x["id"]):
        blob = core_blob(f["sha256"].lower())
        out += struct.pack(">H", len(blob)) + blob
    with open(OUT, "wb") as fh:
        fh.write(out)
    print(f"wrote {OUT} {len(out)} bytes cores={len(fps)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
