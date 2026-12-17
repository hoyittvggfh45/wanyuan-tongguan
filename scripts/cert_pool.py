#!/usr/bin/env python3
"""Extract / verify certificates from an encrypted cert pool shard.

Shard format (see tools/gen_cert_pool.py):
    magic b'HMC1' + nonce(12) + AES-256-GCM ciphertext (tag appended)
Plaintext records:
    id u32be + pkcs8len u16be + pkcs8 DER + certlen u16be + cert DER
    + fp 32B (SHA-256 of cert DER)

Key lookup order: env CERT_POOL_KEY (64 hex or base64 of 32 bytes),
env CERT_POOL_KEY_FILE, <shard_dir>/../cert_pool_key.txt,
<shard_dir>/cert_pool_key.txt. The key value is never printed.

Usage:
    cert_pool.py extract <shard.enc> <cert_id> <outdir>
        writes <outdir>/key.pem (PKCS8 PEM, 0600), key.pk8 (PKCS8 DER,
        0600, apksigner --key 只认 DER) and <outdir>/cert.pem,
        prints cert_id and fingerprint hex
    cert_pool.py verify-shard <shard.enc>
        decrypts and checks every record (ids contiguous, fp matches,
        serial == id, CN == HM-<id>, private key matches certificate)
"""
import argparse
import base64
import hashlib
import os
import site
import struct
import sys
from pathlib import Path

try:
    import cryptography  # noqa: F401
except ImportError:  # user site-packages may be disabled in this env
    sys.path.insert(0, site.getusersitepackages())

from cryptography import x509
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.x509.oid import NameOID

MAGIC = b"HMC1"


def parse_key(text):
    text = "".join(text.split())
    if len(text) == 64:
        try:
            key = bytes.fromhex(text)
            if len(key) == 32:
                return key
        except ValueError:
            pass
    key = base64.b64decode(text, validate=True)
    if len(key) != 32:
        raise ValueError("key must decode to 32 bytes")
    return key


def load_key(shard_path):
    env = os.environ.get("CERT_POOL_KEY")
    if env:
        return parse_key(env)
    candidates = []
    if os.environ.get("CERT_POOL_KEY_FILE"):
        candidates.append(Path(os.environ["CERT_POOL_KEY_FILE"]))
    shard_dir = Path(shard_path).resolve().parent
    candidates += [shard_dir.parent / "cert_pool_key.txt",
                   shard_dir / "cert_pool_key.txt"]
    for cand in candidates:
        if cand.exists():
            return parse_key(cand.read_text())
    raise SystemExit("no key: set CERT_POOL_KEY or CERT_POOL_KEY_FILE")


def decrypt_shard(shard_path):
    data = Path(shard_path).read_bytes()
    if data[:4] != MAGIC:
        raise SystemExit(f"{shard_path}: bad magic, not an HMC1 shard")
    if len(data) < 4 + 12 + 16:
        raise SystemExit(f"{shard_path}: truncated shard")
    key = load_key(shard_path)
    try:
        return AESGCM(key).decrypt(data[4:16], data[16:], None)
    except Exception:
        raise SystemExit(f"{shard_path}: decrypt failed (wrong key or corrupt shard)")


def parse_records(plain):
    records = []
    off = 0
    while off < len(plain):
        start = off
        try:
            cert_id, = struct.unpack_from(">I", plain, off)
            off += 4
            pk_len, = struct.unpack_from(">H", plain, off)
            off += 2
            pkcs8 = plain[off:off + pk_len]
            off += pk_len
            cert_len, = struct.unpack_from(">H", plain, off)
            off += 2
            cert_der = plain[off:off + cert_len]
            off += cert_len
            fp = plain[off:off + 32]
            off += 32
        except struct.error:
            raise SystemExit(f"corrupt record at offset {start}")
        if len(pkcs8) != pk_len or len(cert_der) != cert_len or len(fp) != 32:
            raise SystemExit(f"truncated record for id {cert_id}")
        if hashlib.sha256(cert_der).digest() != fp:
            raise SystemExit(f"fp mismatch for id {cert_id}")
        records.append((cert_id, pkcs8, cert_der, fp))
    return records


def check_record(cert_id, pkcs8, cert_der):
    cert = x509.load_der_x509_certificate(cert_der)
    if cert.serial_number != cert_id:
        raise SystemExit(f"id {cert_id}: serial {cert.serial_number} != id")
    cn = cert.subject.get_attributes_for_oid(NameOID.COMMON_NAME)
    if not cn or cn[0].value != f"HM-{cert_id}":
        raise SystemExit(f"id {cert_id}: subject CN mismatch")
    private = serialization.load_der_private_key(pkcs8, password=None)
    if private.public_key().public_numbers() != cert.public_key().public_numbers():
        raise SystemExit(f"id {cert_id}: private key does not match certificate")
    return cert, private


def cmd_extract(args):
    records = parse_records(decrypt_shard(args.shard))
    for cert_id, pkcs8, cert_der, fp in records:
        if cert_id == args.cert_id:
            cert, private = check_record(cert_id, pkcs8, cert_der)
            out = Path(args.outdir)
            out.mkdir(parents=True, exist_ok=True)
            key_pem = private.private_bytes(
                serialization.Encoding.PEM,
                serialization.PrivateFormat.PKCS8,
                serialization.NoEncryption(),
            )
            cert_pem = cert.public_bytes(serialization.Encoding.PEM)
            key_path = out / "key.pem"
            fd = os.open(key_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "wb") as f:
                f.write(key_pem)
            os.chmod(key_path, 0o600)
            # apksigner --key 只加载 PKCS#8 DER，PEM 直接喂报
            # InvalidKeySpecException（本地真签定根）。
            key_der = private.private_bytes(
                serialization.Encoding.DER,
                serialization.PrivateFormat.PKCS8,
                serialization.NoEncryption(),
            )
            pk8_path = out / "key.pk8"
            fd = os.open(pk8_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC,
                         0o600)
            with os.fdopen(fd, "wb") as f:
                f.write(key_der)
            os.chmod(pk8_path, 0o600)
            (out / "cert.pem").write_bytes(cert_pem)
            print(f"cert_id={cert_id} fp={fp.hex()}")
            return
    raise SystemExit(f"cert_id {args.cert_id} not in {args.shard} "
                     f"(ids {records[0][0]}..{records[-1][0]})" if records
                     else "empty shard")


def cmd_verify_shard(args):
    records = parse_records(decrypt_shard(args.shard))
    if not records:
        raise SystemExit(f"{args.shard}: no records")
    ids = [r[0] for r in records]
    if ids != list(range(ids[0], ids[-1] + 1)):
        raise SystemExit(f"{args.shard}: ids not contiguous")
    for cert_id, pkcs8, cert_der, _fp in records:
        check_record(cert_id, pkcs8, cert_der)
    print(f"ok {args.shard} records={len(records)} ids={ids[0]}..{ids[-1]}")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("extract")
    p.add_argument("shard")
    p.add_argument("cert_id", type=int)
    p.add_argument("outdir")
    p.set_defaults(fn=cmd_extract)
    p = sub.add_parser("verify-shard")
    p.add_argument("shard")
    p.set_defaults(fn=cmd_verify_shard)
    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
