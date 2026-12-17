#!/usr/bin/env python3
"""按本人证书指纹生成鉴权核心 blob（2026-12-17 用户令鉴权签名
30 万：鉴权 ID 换成签名证书，机器人一人一证书绑 TG，领取用本人
证书签名未签名基础包）。30 万份核心没法预置进包，领取时云端按
本人证书 SHA-256 指纹现生成一份 ZKA1 blob 注入签名块 payload.core，
壳 AuthGate 本人证书路 decryptCore(blob, 自身签名) 解开认本人。
派生与 lib/auth/auth_gate.dart deriveKeys、tools/gen_auth_core.py
逐字一致（种子分片拼合见 auth_seed*.dart）。
用法：personal_core.py <cert_fp_hex64>  → stdout 输出 core base64
"""
import base64
import hashlib
import hmac
import json
import os
import subprocess
import sys

SEED_A = "q7K2mV9z"
SEED_B = "Lp4Xr8Tb"
SEED_C = "Ws3Ny6HdPq5"
SEED = SEED_B[4:] + SEED_A[:4] + SEED_C[8:] + SEED_B[:4] + SEED_C[:8] + SEED_A[4:]
TG_PUB_JWK = (
    '{"kty":"EC","crv":"P-256",'
    '"x":"wtk-gK4fGSAxLnilRllOZw4uVZpmZMroY51zYHr-8QI",'
    '"y":"ve1Tr8jNVkWCE06yfCYPkvegU27oqORHf5EKWkcrSUc"}'
)
TG_PUB_FP = hashlib.sha256(TG_PUB_JWK.encode()).hexdigest()


def derive(self_sig: str):
    material = hashlib.sha256(
        f"{self_sig}|{TG_PUB_FP}|{SEED}".encode()).digest()
    enc = hashlib.sha256(material + b"|enc").digest()
    mac = hashlib.sha256(material + b"|mac").digest()
    return enc, mac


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
    if len(sys.argv) != 2 or len(sys.argv[1]) != 64:
        print("usage: personal_core.py <cert_fp_hex64>", file=sys.stderr)
        return 2
    print(base64.b64encode(core_blob(sys.argv[1].lower())).decode())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
