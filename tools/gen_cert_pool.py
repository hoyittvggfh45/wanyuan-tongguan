#!/usr/bin/env python3
"""Generate an encrypted pool of EC P-256 self-signed signing certificates.

Each certificate is one auth identity: subject/issuer CN=HM-<id>,
serial=<id>, valid 2026-01-01..2036-01-01 UTC. Ids run 1..count.

Shard file format (1000 records per shard by default):
    magic b'HMC1' + nonce(12) + AES-256-GCM ciphertext (tag appended)
Plaintext is concatenated records:
    id u32be + pkcs8len u16be + pkcs8 DER + certlen u16be + cert DER
    + fp 32B (SHA-256 of cert DER)

The AES key comes from env CERT_POOL_KEY (64 hex chars or base64 of
32 bytes). If unset, an existing key file next to the output directory
(<out>/../cert_pool_key.txt, or --key-file) is reused; otherwise a
random key is generated and written there with 0600 permissions.
The key value is never printed. Private keys only ever exist inside
the encrypted shards; manifest.json carries hashes/sizes only.
"""
import argparse
import base64
import hashlib
import json
import os
import site
import struct
import sys
import time
from concurrent.futures import ProcessPoolExecutor
from datetime import datetime, timezone
from pathlib import Path

try:
    import cryptography  # noqa: F401
except ImportError:  # user site-packages may be disabled in this env
    sys.path.insert(0, site.getusersitepackages())

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.x509.oid import NameOID

MAGIC = b"HMC1"
NOT_BEFORE = datetime(2026, 1, 1, tzinfo=timezone.utc)
NOT_AFTER = datetime(2036, 1, 1, tzinfo=timezone.utc)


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
        raise ValueError("CERT_POOL_KEY must decode to 32 bytes")
    return key


def load_or_create_key(key_file):
    env = os.environ.get("CERT_POOL_KEY")
    if env:
        return parse_key(env), "env CERT_POOL_KEY"
    if key_file.exists():
        return parse_key(key_file.read_text()), f"key file {key_file}"
    key = os.urandom(32)
    key_file.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(key_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(key.hex() + "\n")
        f.flush()
        os.fsync(f.fileno())
    os.chmod(key_file, 0o600)
    return key, f"generated key file {key_file}"


def make_record(cert_id):
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, f"HM-{cert_id}")])
    cert = (
        x509.CertificateBuilder()
        .subject_name(name)
        .issuer_name(name)
        .public_key(key.public_key())
        .serial_number(cert_id)
        .not_valid_before(NOT_BEFORE)
        .not_valid_after(NOT_AFTER)
        .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
        .add_extension(
            x509.KeyUsage(
                digital_signature=True,
                content_commitment=False,
                key_encipherment=False,
                data_encipherment=False,
                key_agreement=False,
                key_cert_sign=False,
                crl_sign=False,
                encipher_only=False,
                decipher_only=False,
            ),
            critical=True,
        )
        .sign(key, hashes.SHA256())
    )
    pkcs8 = key.private_bytes(
        serialization.Encoding.DER,
        serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption(),
    )
    cert_der = cert.public_bytes(serialization.Encoding.DER)
    fp = hashlib.sha256(cert_der).digest()
    return (
        struct.pack(">I", cert_id)
        + struct.pack(">H", len(pkcs8)) + pkcs8
        + struct.pack(">H", len(cert_der)) + cert_der
        + fp
    )


def parse_records(plain):
    records = []
    off = 0
    while off < len(plain):
        cert_id, = struct.unpack_from(">I", plain, off)
        off += 4
        pk_len, = struct.unpack_from(">H", plain, off)
        off += 2
        off += pk_len
        cert_len, = struct.unpack_from(">H", plain, off)
        off += 2
        cert_der = plain[off:off + cert_len]
        off += cert_len
        fp = plain[off:off + 32]
        off += 32
        if len(cert_der) != cert_len or len(fp) != 32:
            raise ValueError("truncated record")
        if hashlib.sha256(cert_der).digest() != fp:
            raise ValueError(f"fp mismatch for id {cert_id}")
        records.append(cert_id)
    if off != len(plain):
        raise ValueError("trailing bytes in shard plaintext")
    return records


def shard_ids(index, count, per_shard):
    first = index * per_shard + 1
    last = min(first + per_shard - 1, count)
    return first, last


def validate_existing(path, key, first, last):
    try:
        data = path.read_bytes()
        if data[:4] != MAGIC or len(data) < 4 + 12 + 16:
            return False
        plain = AESGCM(key).decrypt(data[4:16], data[16:], None)
        return parse_records(plain) == list(range(first, last + 1))
    except Exception:
        return False


_KEY = None


def _init_worker(key):
    global _KEY
    _KEY = key


def build_shard(job):
    index, count, per_shard, out_dir = job
    first, last = shard_ids(index, count, per_shard)
    plain = b"".join(make_record(i) for i in range(first, last + 1))
    nonce = os.urandom(12)
    blob = MAGIC + nonce + AESGCM(_KEY).encrypt(nonce, plain, None)
    path = Path(out_dir) / f"shard-{index:03d}.enc"
    tmp = path.with_suffix(f".enc.tmp{os.getpid()}")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(blob)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    os.chmod(path, 0o600)
    return index


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--count", type=int, default=300000)
    ap.add_argument("--out", required=True)
    ap.add_argument("--per-shard", type=int, default=10000)
    ap.add_argument("--workers", type=int, default=os.cpu_count() or 1)
    ap.add_argument("--key-file", default=None,
                    help="default: <out>/../cert_pool_key.txt")
    ap.add_argument("--resume", action="store_true",
                    help="skip existing shards that decrypt and validate")
    args = ap.parse_args()
    if args.count < 1 or args.per_shard < 1:
        ap.error("--count and --per-shard must be positive")

    out = Path(args.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    key_file = Path(args.key_file).resolve() if args.key_file else out.parent / "cert_pool_key.txt"
    key, key_src = load_or_create_key(key_file)
    print(f"key source: {key_src} (value not shown)")

    shard_count = (args.count + args.per_shard - 1) // args.per_shard
    todo, skipped = [], 0
    for index in range(shard_count):
        first, last = shard_ids(index, args.count, args.per_shard)
        path = out / f"shard-{index:03d}.enc"
        if args.resume and path.exists() and validate_existing(path, key, first, last):
            skipped += 1
        else:
            todo.append((index, args.count, args.per_shard, str(out)))
    print(f"count={args.count} per_shard={args.per_shard} shards={shard_count} "
          f"todo={len(todo)} skipped={skipped} workers={args.workers}")

    start = time.time()
    done = 0
    if todo:
        with ProcessPoolExecutor(max_workers=max(1, args.workers),
                                 initializer=_init_worker, initargs=(key,)) as pool:
            for _ in pool.map(build_shard, todo):
                done += 1
                if done % 25 == 0 or done == len(todo):
                    elapsed = time.time() - start
                    print(f"  shards {done}/{len(todo)} elapsed={elapsed:.1f}s", flush=True)
    elapsed = time.time() - start

    shards_meta = []
    total_size = 0
    for index in range(shard_count):
        first, last = shard_ids(index, args.count, args.per_shard)
        path = out / f"shard-{index:03d}.enc"
        data = path.read_bytes()
        total_size += len(data)
        shards_meta.append({
            "file": path.name,
            "first_id": first,
            "last_id": last,
            "records": last - first + 1,
            "size": len(data),
            "sha256": hashlib.sha256(data).hexdigest(),
        })
    manifest = {
        "format": "HMC1",
        "curve": "EC P-256",
        "subject": "CN=HM-<id>",
        "serial": "id",
        "validity": ["2026-01-01T00:00:00Z", "2036-01-01T00:00:00Z"],
        "count": args.count,
        "id_start": 1,
        "per_shard": args.per_shard,
        "shard_count": shard_count,
        "total_size": total_size,
        "created_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "shards": shards_meta,
    }
    manifest_path = out / "manifest.json"
    tmp = manifest_path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(manifest, indent=2) + "\n")
    os.replace(tmp, manifest_path)
    print(f"done: {args.count} certs, {shard_count} shards, total {total_size} bytes, "
          f"generation {elapsed:.1f}s, manifest {manifest_path}")


if __name__ == "__main__":
    main()
