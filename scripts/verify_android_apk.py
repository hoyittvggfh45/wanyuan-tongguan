#!/usr/bin/env python3
r"""Verify a packaged APK and retain reproducible inspection artifacts.

Usage:
    python scripts/verify_android_apk.py --apk app-release.apk \
        --build-tools /opt/android-sdk/build-tools/36.0.0 \
        --report-dir build/ci-artifacts/verification

Only the APK's own native libraries are inspected. This does not run Gradle,
sign or modify the APK, or read a signing keystore. Node.js and Java must be
available; all Python dependencies are from the standard library.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile
import zlib


REQUIRED_LIBRARIES_BY_ABI = {
    "arm64-v8a": {
        "lib/arm64-v8a/libfqapi_core.so",
        "lib/arm64-v8a/libshortplay_crypto.so",
        "lib/arm64-v8a/libflutter.so",
        "lib/arm64-v8a/libapp.so",
    },
    "armeabi-v7a": {
        "lib/armeabi-v7a/libfqapi_core.so",
        "lib/armeabi-v7a/libshortplay_crypto.so",
        "lib/armeabi-v7a/libflutter.so",
        "lib/armeabi-v7a/libapp.so",
    },
}
# The ARM64 set, kept for callers that predate the --abi option.
REQUIRED_LIBRARIES = REQUIRED_LIBRARIES_BY_ABI["arm64-v8a"]
MAX_ZIP_ENTRIES = 100_000
MAX_NATIVE_LIBRARIES = 256
MAX_LIBRARY_BYTES = 256 * 1024 * 1024
MAX_TOTAL_LIBRARY_BYTES = 512 * 1024 * 1024
COPY_CHUNK_BYTES = 1024 * 1024
COMMAND_TIMEOUT_SECONDS = 180


class VerificationError(Exception):
    """An APK or verification prerequisite did not satisfy the contract."""


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(COPY_CHUNK_BYTES), b""):
            digest.update(block)
    return digest.hexdigest()


def inside_directory(path: Path, directory: Path) -> bool:
    try:
        path.relative_to(directory)
        return True
    except ValueError:
        return False


def output_path(directory: Path, relative: str) -> Path:
    """Create controlled parents without following a symlink out of the report."""
    parts = relative.split("/")
    if not parts or any(part in ("", ".", "..") or "\\" in part or ":" in part
                        for part in parts):
        raise VerificationError(f"Unsafe report path: {relative!r}")
    parent = directory
    for part in parts[:-1]:
        parent = parent / part
        if parent.is_symlink():
            raise VerificationError(f"Report subdirectory is a symlink: {parent}")
        parent.mkdir(exist_ok=True)
        if not parent.is_dir() or not inside_directory(parent.resolve(), directory):
            raise VerificationError(f"Report path escapes its directory: {parent}")
    destination = parent / parts[-1]
    if destination.is_symlink() or not inside_directory(destination.resolve(), directory):
        raise VerificationError(f"Unsafe existing report file: {destination}")
    if destination.exists() and not destination.is_file():
        raise VerificationError(f"Report output is not a regular file: {destination}")
    return destination


def write_text(directory: Path, relative: str, content: str) -> None:
    destination = output_path(directory, relative)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", newline="\n",
                                         dir=destination.parent, prefix=".apk-verify-",
                                         delete=False) as output:
            temporary = Path(output.name)
            output.write(content)
        # Replacing the directory entry also avoids overwriting an existing
        # hard link's target outside the report directory.
        os.replace(temporary, destination)
        temporary = None
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def abi_list(value: str) -> list[str]:
    """Parse ``--abi`` as a comma/space separated list of known ABIs."""
    names = [part for part in value.replace(",", " ").split() if part]
    unknown = [name for name in names if name not in REQUIRED_LIBRARIES_BY_ABI]
    if not names or unknown:
        raise argparse.ArgumentTypeError(
            "unknown ABI(s): " + (", ".join(unknown) or "(none given)")
            + "; known: " + ", ".join(sorted(REQUIRED_LIBRARIES_BY_ABI)))
    return sorted(dict.fromkeys(names))


def inspect_archive(archive: zipfile.ZipFile, abis: list[str]) -> list[zipfile.ZipInfo]:
    abi_set = set(abis)
    entries = archive.infolist()
    if len(entries) > MAX_ZIP_ENTRIES:
        raise VerificationError("APK has too many ZIP entries")
    seen = set()
    native_names = set()
    native_entries = []
    total_native_size = 0
    for entry in entries:
        name = entry.orig_filename
        if name != entry.filename or "\x00" in name or "\\" in name:
            raise VerificationError(f"Unsafe ZIP entry name: {name!r}")
        canonical = name[:-1] if entry.is_dir() else name
        parts = canonical.split("/")
        if any(part in ("", ".", "..") or ":" in part for part in parts):
            raise VerificationError(f"Unsafe ZIP entry path: {name!r}")
        if canonical in seen:
            raise VerificationError(f"Duplicate ZIP entry: {name!r}")
        seen.add(canonical)
        mode = entry.external_attr >> 16
        if stat.S_ISLNK(mode):
            raise VerificationError(f"ZIP symlinks are not allowed: {name!r}")
        if entry.flag_bits & 1:
            raise VerificationError(f"Encrypted ZIP entries are not allowed: {name!r}")
        if parts[0] == "lib" and len(parts) >= 2 and parts[1] not in abi_set:
            raise VerificationError(
                f"Unexpected APK ABI: {parts[1]!r} (expected one of {sorted(abi_set)})")
        if not name.lower().endswith(".so"):
            continue
        # Chaquopy loads its native code from its own assets directory at
        # runtime (extracted to the app's private directory, never dlopen'd
        # from the APK), so its files are not subject to the lib/<abi>/
        # location rule that governs linker-loaded libraries.
        if parts[0] == "assets" and len(parts) >= 2 and parts[1] == "chaquopy":
            continue
        if (entry.is_dir() or len(parts) != 3 or parts[0] != "lib"
                or parts[1] not in abi_set
                or re.fullmatch(r"lib[A-Za-z0-9_.+\-]+\.so", parts[2]) is None):
            raise VerificationError(f"Native library has an unsupported APK location: {name!r}")
        # The same report remains safe to generate on a case-insensitive host.
        if name.casefold() in native_names:
            raise VerificationError(f"Native ZIP paths collide by case: {name!r}")
        native_names.add(name.casefold())
        if stat.S_IFMT(mode) not in (0, stat.S_IFREG):
            raise VerificationError(f"Native library is not a regular ZIP file: {name!r}")
        if entry.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
            raise VerificationError(f"Unsupported native ZIP compression: {name!r}")
        if entry.file_size <= 0 or entry.file_size > MAX_LIBRARY_BYTES:
            raise VerificationError(f"Native library size exceeds the allowed range: {name!r}")
        total_native_size += entry.file_size
        native_entries.append(entry)
        if len(native_entries) > MAX_NATIVE_LIBRARIES or total_native_size > MAX_TOTAL_LIBRARY_BYTES:
            raise VerificationError("APK native libraries exceed extraction limits")
    packaged = {entry.filename for entry in native_entries}
    for abi in abis:
        missing = REQUIRED_LIBRARIES_BY_ABI[abi].difference(packaged)
        if missing:
            raise VerificationError(
                f"APK is missing required {abi} libraries: " + ", ".join(sorted(missing)))
    return sorted(native_entries, key=lambda entry: entry.filename)


def extract_library(archive: zipfile.ZipFile, entry: zipfile.ZipInfo,
                    report_dir: Path) -> tuple[Path, dict]:
    destination = output_path(report_dir, "native-libraries/" + entry.filename)
    digest = hashlib.sha256()
    written = 0
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode="wb", dir=destination.parent,
                                         prefix=".apk-verify-", delete=False) as output:
            temporary = Path(output.name)
            with archive.open(entry, "r") as source:
                for block in iter(lambda: source.read(COPY_CHUNK_BYTES), b""):
                    written += len(block)
                    if written > entry.file_size or written > MAX_LIBRARY_BYTES:
                        raise VerificationError(f"Native ZIP entry exceeds its declared size: {entry.filename}")
                    output.write(block)
                    digest.update(block)
        if written != entry.file_size:
            raise VerificationError(f"Truncated native ZIP entry: {entry.filename}")
        os.replace(temporary, destination)
        temporary = None
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)
    return destination, {
        "path": entry.filename,
        "size_bytes": written,
        "sha256": digest.hexdigest(),
        "compression": "stored" if entry.compress_type == zipfile.ZIP_STORED else "deflated",
    }


def executable(name: str, directory: Path | None = None) -> str:
    if directory is None:
        resolved = shutil.which(name)
        if resolved:
            return resolved
    else:
        candidates = [directory / name]
        if os.name == "nt":
            candidates.insert(0, directory / (name + ".exe"))
        for candidate in candidates:
            if candidate.is_file():
                return str(candidate)
    raise VerificationError(f"Required executable was not found: {name}")


def run_logged(command: list[str], report_dir: Path, log_name: str,
               allowed_returncodes: tuple[int, ...] = ()) -> str:
    print(f"Checking {log_name.removesuffix('.log')}...", flush=True)
    try:
        result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                text=True, encoding="utf-8", errors="replace", shell=False,
                                check=False, timeout=COMMAND_TIMEOUT_SECONDS)
    except subprocess.TimeoutExpired as error:
        captured = error.stdout or b""
        if isinstance(captured, bytes):
            captured = captured.decode("utf-8", errors="replace")
        write_text(report_dir, log_name, captured + "\nVerification command timed out.\n")
        raise VerificationError(f"Verification command timed out; see {log_name}") from error
    except OSError as error:
        write_text(report_dir, log_name, str(error) + "\n")
        raise VerificationError(f"Cannot run verification command; see {log_name}") from error
    write_text(report_dir, log_name, result.stdout)
    # A tolerated exit code is recorded in the log rather than hidden, so the
    # report still shows what the tool actually said about the package. The
    # output is returned even for a tolerated code: callers that distinguish
    # "unsigned" from "tool failed" need the actual output, not an empty
    # string that erases the difference.
    if result.returncode != 0:
        if result.returncode in allowed_returncodes:
            write_text(report_dir, log_name,
                       result.stdout + f"\nAllowed exit code {result.returncode}.\n")
            return result.stdout
        raise VerificationError(f"Verification command exited with {result.returncode}; see {log_name}")
    return result.stdout


def application_metadata(badging: str) -> dict:
    package_line = next((line for line in badging.splitlines() if line.startswith("package: ")), "")
    fields = dict(re.findall(r"(\w+)='([^']*)'", package_line))
    if not all(field in fields for field in ("name", "versionCode", "versionName")):
        raise VerificationError("aapt did not return a complete package/version description")
    if not fields["versionCode"].isdigit():
        raise VerificationError("aapt returned an invalid application version code")
    result = {
        "package_name": fields["name"],
        "version_code": int(fields["versionCode"]),
        "version_name": fields["versionName"],
    }
    for label, key in (("sdkVersion", "min_sdk"), ("targetSdkVersion", "target_sdk")):
        match = re.search(r"^" + label + r":'([^']*)'", badging, re.MULTILINE)
        if match:
            result[key] = match.group(1)
    return result


def certificate_digests(output: str) -> list[str]:
    # apksigner prints single-signer v2 packages as "Signer #1 ...", and
    # rotation (v3/v3.1) packages as "Signer (minSdkVersion=.., ...) ..."
    # one line per SDK-range signer. Both forms carry the same digest.
    values = re.findall(r"^Signer (?:#\d+|\([^)]*\)) certificate SHA-256 digest:\s*([0-9a-fA-F:]+)\s*$",
                        output, re.MULTILINE)
    digests = sorted({value.replace(":", "").lower() for value in values})
    if not digests or any(re.fullmatch(r"[0-9a-f]{64}", value) is None for value in digests):
        raise VerificationError("apksigner did not return a valid signer certificate SHA-256 digest")
    return digests


# Phrases apksigner prints for a package with no signature at all. An
# unsigned-tolerant check must see one of these (and no signer certificate)
# before reporting "unsigned": apksigner also exits 1 for a broken signature
# and for tool failures, and none of those may be mistaken for "unsigned".
UNSIGNED_SIGNATURE_MARKERS = (
    "number of signers: 0",
    "not signed",
    "no signature",
)


def has_signature_material(apk: Path) -> bool:
    """Retain broken-signature rejection when apksigner finds no signer."""
    with zipfile.ZipFile(apk) as archive:
        if any(name.upper().startswith("META-INF/") and
               name.upper().endswith((".SF", ".RSA", ".DSA", ".EC"))
               for name in archive.namelist()):
            return True
        central_directory = archive.start_dir
    # APK v2/v3 signing blocks end immediately before the ZIP central directory.
    # A block with bad sizes/signatures still counts as material, not absence.
    if central_directory >= 16:
        with apk.open("rb") as stream:
            stream.seek(central_directory - 16)
            return stream.read(16) == b"APK Sig Block 42"
    return False


def sha256_argument(value: str) -> str:
    digest = value.strip().replace(":", "").lower()
    if re.fullmatch(r"[0-9a-f]{64}", digest) is None:
        raise argparse.ArgumentTypeError("Expected a 64-digit SHA-256 certificate digest")
    return digest


def sha256_list_argument(value: str) -> list[str]:
    parts = [part for part in value.split(",") if part.strip()]
    if len(parts) < 2:
        raise argparse.ArgumentTypeError(
            "--expected-signers-sha256 needs at least two digests (old + new)")
    return [sha256_argument(part) for part in parts]


def version_name_argument(value: str) -> str:
    version = value.strip()
    if re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) is None:
        raise argparse.ArgumentTypeError(
            "Expected a semver triple such as 1.2.3 (the APK versionName, without a build number)")
    return version


def verify(args: argparse.Namespace, report_dir: Path, report: dict) -> None:
    apk = Path(args.apk).expanduser().resolve(strict=True)
    build_tools = Path(args.build_tools).expanduser().resolve(strict=True)
    if not apk.is_file():
        raise VerificationError(f"APK is not a regular file: {apk}")
    if not build_tools.is_dir():
        raise VerificationError(f"Build-tools path is not a directory: {build_tools}")
    checker = Path(__file__).resolve().parent / "check_native_alignment.cjs"
    signer = build_tools / "lib" / "apksigner.jar"
    if not checker.is_file() or not signer.is_file():
        raise VerificationError("ELF checker or build-tools/lib/apksigner.jar is missing")
    node = executable("node")
    java = executable("java")
    zipalign = executable("zipalign", build_tools)
    aapt = executable("aapt", build_tools)

    size = apk.stat().st_size
    digest = sha256_file(apk)
    report["apk"] = {"name": apk.name, "size_bytes": size, "sha256": digest}
    write_text(report_dir, apk.name + ".sha256", f"{digest}  {apk.name}\n")

    libraries = []
    report["native_libraries"] = []
    abis = getattr(args, "abi", ["arm64-v8a"])
    # argparse normalises --abi into a list, but the unit tests build their
    # namespace by hand and hand over a bare string; normalise here so both
    # callers mean the same thing instead of iterating over characters.
    if isinstance(abis, str):
        abis = abi_list(abis)
    report["abi"] = ",".join(abis)
    with zipfile.ZipFile(apk, "r") as archive:
        entries = inspect_archive(archive, abis)
        report["checks"]["zip_entries"] = "passed"
        for entry in entries:
            path, details = extract_library(archive, entry, report_dir)
            libraries.append(path)
            report["native_libraries"].append(details)
    report["checks"]["native_libraries"] = "passed"

    # 16 KiB ELF layout is an Android 15+ requirement, and every Android 15+
    # device is arm64. The armeabi-v7a slice targets 4 KiB-page devices and its
    # third-party prebuilt libraries (ffmpeg / mdk / fvp) were linked with a
    # 4 KiB p_align, so holding them to the arm64 rule would reject a package
    # that is correct on the hardware it ships to. The strict check therefore
    # covers the arm64 slice, and the skipped v7a libraries are recorded in the
    # report instead of being dropped silently.
    strict_libraries = [path for path in libraries if "lib/arm64-v8a/" in path.as_posix()]
    if "arm64-v8a" in abis and not strict_libraries:
        raise VerificationError("No arm64-v8a libraries to run the 16 KiB ELF check on")
    if strict_libraries:
        run_logged([node, str(checker), *(str(path) for path in strict_libraries)],
                   report_dir, "elf-alignment.log")
        report["checks"]["elf_16kb_alignment"] = "passed"
    else:
        # A v7a-only package (the per-ABI split case the unit tests cover) has
        # no arm64 slice to hold to the rule.
        report["checks"]["elf_16kb_alignment"] = "skipped (no arm64-v8a slice)"
    exempt = [path for path in libraries if path not in strict_libraries]
    if exempt:
        write_text(
            report_dir,
            "elf-alignment-v7a-exempt.txt",
            "armeabi-v7a libraries are not held to the 16 KiB rule (4 KiB-page "
            "devices; third-party prebuilts are linked at 4 KiB):\n"
            + "\n".join(str(path) for path in exempt)
            + "\n",
        )
        report["checks"]["elf_16kb_alignment_armeabi_v7a"] = "exempt"
    run_logged([zipalign, "-c", "-P", "16", "-v", "4", str(apk)],
               report_dir, "zipalign.log")
    report["checks"]["zip_16kb_alignment"] = "passed"
    # A build made without the release keystore is unsigned, and apksigner
    # exits non-zero on such a package. That is an expected outcome rather than
    # a defect when the caller asks for an unsigned-tolerant verification, so
    # the signature block is reported as absent instead of aborting the run.
    # But apksigner also exits non-zero for a broken signature and for tool
    # failures (empty output, unparseable output), and those must not be
    # mistaken for "unsigned": the output must positively establish that the
    # package has no signature.
    if args.allow_unsigned:
        signature = run_logged([java, "-jar", str(signer), "verify", "--verbose",
                                "--print-certs", str(apk)], report_dir, "apksigner.log",
                               allowed_returncodes=(1,))
        if not signature.strip():
            raise VerificationError(
                "apksigner produced no output for an unsigned-tolerant check; "
                "cannot distinguish an unsigned APK from a tool failure (see apksigner.log)")
        try:
            signer_digests = certificate_digests(signature)
        except VerificationError:
            signer_digests = []
        lowered = signature.lower()
        if signer_digests and "does not verify" in lowered:
            raise VerificationError(
                "APK carries a signing certificate but apksigner did not verify it; "
                "the signature is broken, not absent (see apksigner.log)")
        # Build-tools 36 reports an ordinary Gradle unsigned APK this way,
        # without printing the other explicit "not signed" markers. Accept
        # that exact diagnostic only with independent absence of v1/v2/v3 data.
        missing_manifest_only = [line.strip() for line in signature.splitlines() if line.strip()] == [
            "DOES NOT VERIFY", "ERROR: Missing META-INF/MANIFEST.MF",
        ]
        unsigned_diagnostic = missing_manifest_only or any(
            marker in lowered for marker in UNSIGNED_SIGNATURE_MARKERS)
        if not signer_digests and (not unsigned_diagnostic or has_signature_material(apk)):
            raise VerificationError(
                "apksigner output establishes neither a signature nor an unsigned "
                "package; refusing to treat it as unsigned (see apksigner.log)")
    else:
        # --min-sdk-version 21 forces apksigner to actually check the v1
        # (JAR) signature: with the package minSdk >= 24 it reports v1
        # false even when present, and MT-manager-class tools judge the
        # package by the v1 entries (2026-12-18 user report). Signed
        # packages must verify v1+v2+v3 all true, no exceptions.
        signature = run_logged([java, "-jar", str(signer), "verify", "--verbose",
                                "--min-sdk-version", "21",
                                "--print-certs", str(apk)], report_dir, "apksigner.log")
        signer_digests = certificate_digests(signature)
        schemes = {}
        for scheme in ("v1", "v2", "v3"):
            match = re.search(r"Verified using " + scheme + r" scheme[^:]*:\s*(true|false)",
                              signature)
            schemes[scheme] = bool(match and match.group(1) == "true")
        report.setdefault("signature", {})["schemes"] = schemes
        if not all(schemes.values()):
            raise VerificationError(
                f"APK signature schemes incomplete (need v1+v2+v3 all true): {schemes}")
    report["signature"] = {
        **report.get("signature", {}),
        "certificate_sha256": signer_digests,
        "signed": bool(signer_digests),
    }
    report["checks"]["signature"] = "passed" if signer_digests else "unsigned"
    if args.expected_signer_sha256 is not None:
        report["signature"]["expected_certificate_sha256"] = args.expected_signer_sha256
        if signer_digests != [args.expected_signer_sha256]:
            raise VerificationError("APK is not signed exclusively by the expected certificate")
        report["checks"]["expected_signer"] = "passed"
    elif args.expected_signers_sha256 is not None:
        # Signing rotation: the package carries the old (first) and the new
        # signer, one per SDK range in v3/v3.1, plus the lineage attesting
        # old -> new. Require exactly that set, nothing more, nothing less.
        report["signature"]["expected_certificate_sha256"] = args.expected_signers_sha256
        if sorted(signer_digests) != sorted(args.expected_signers_sha256):
            raise VerificationError(
                "APK signers do not match the expected rotation set "
                f"(got {signer_digests}, want {sorted(args.expected_signers_sha256)})")
        report["checks"]["expected_signer"] = "passed"
    elif not signer_digests:
        print("APK carries no signature; verified as an unsigned inspection build.",
              flush=True)
    badging = run_logged([aapt, "dump", "badging", str(apk)], report_dir, "aapt-badging.log")
    report["application"] = application_metadata(badging)
    report["checks"]["application_metadata"] = "passed"
    if args.expected_version_name is not None:
        report["application"]["expected_version_name"] = args.expected_version_name
        if report["application"]["version_name"] != args.expected_version_name:
            raise VerificationError(
                f"APK versionName {report['application']['version_name']!r} does not match "
                f"the expected version {args.expected_version_name!r}; the tag and pubspec disagree")
        report["checks"]["expected_version_name"] = "passed"
    # 包名/versionCode 硬门（2026-12-17 核查：验签门只验
    # versionName，测试版包名/旧 versionCode 的包混进正式
    # Release 也能过门直下给用户）。调用方按 flavor 传期望值。
    expected_package = getattr(args, "expected_package", None)
    if expected_package is not None:
        report["application"]["expected_package"] = expected_package
        if report["application"]["package_name"] != expected_package:
            raise VerificationError(
                f"APK package {report['application']['package_name']!r} "
                f"does not match expected {expected_package!r}")
        report["checks"]["expected_package"] = "passed"
    expected_code = getattr(args, "expected_version_code", None)
    if expected_code is not None:
        report["application"]["expected_version_code"] = expected_code
        if report["application"]["version_code"] != expected_code:
            raise VerificationError(
                f"APK versionCode {report['application']['version_code']} "
                f"does not match expected {expected_code}")
        report["checks"]["expected_version_code"] = "passed"

    if apk.stat().st_size != size or sha256_file(apk) != digest:
        raise VerificationError("APK changed during verification; results cannot be trusted")
    report["checks"]["apk_unchanged"] = "passed"
    report["status"] = "passed"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--apk", required=True, help="Built APK to verify without modifying it")
    parser.add_argument("--abi", type=abi_list, default=["arm64-v8a"],
                        help="Native ABI(s) the APK must contain, comma or space separated "
                             "(default: arm64-v8a). Every listed ABI must carry its required "
                             "libraries, and no other lib/<abi>/ directory may appear. "
                             "A split-per-ABI build is verified once per APK with its own ABI.")
    parser.add_argument("--build-tools", required=True, help="Android SDK build-tools version directory")
    parser.add_argument("--report-dir", required=True, help="Directory for verification logs, JSON, and extracted libraries")
    parser.add_argument("--expected-signer-sha256", type=sha256_argument,
                        help="Require the APK's sole signing certificate to have this SHA-256 digest")
    parser.add_argument("--expected-signers-sha256", type=sha256_list_argument,
                        help="Comma-separated SHA-256 digests for a signing rotation: "
                             "require the APK to carry exactly this set of signing "
                             "certificates (old first signer + new signer, with lineage). "
                             "Mutually exclusive with --expected-signer-sha256.")
    parser.add_argument("--expected-version-name", type=version_name_argument,
                        help=("Require the APK versionName to equal this semver triple, e.g. 1.2.3. "
                              "Tag builds pass the tag name with the leading v stripped; "
                              "branch and PR builds omit it and skip the assertion."))
    parser.add_argument("--expected-package",
                        help="Require the APK package name to equal this "
                             "applicationId (auth com.hongmeng.shijie / "
                             "test com.hongmeng.yingshi).")
    parser.add_argument("--expected-version-code", type=int,
                        help="Require the APK versionCode to equal this "
                             "integer (pubspec build number).")
    parser.add_argument("--allow-unsigned", action="store_true",
                        help=("Accept a package with no signature and report it as unsigned. "
                              "Every other check still runs. Use only where the release keystore "
                              "is unavailable, such as a fork or a local inspection build; an "
                              "unsigned package cannot be installed over a signed one."))
    args = parser.parse_args()
    if args.allow_unsigned and args.expected_signer_sha256 is not None:
        parser.error("--allow-unsigned contradicts --expected-signer-sha256: "
                     "a pinned certificate requires a signature")
    if args.allow_unsigned and args.expected_signers_sha256 is not None:
        parser.error("--allow-unsigned contradicts --expected-signers-sha256: "
                     "a pinned rotation set requires a signature")
    if (args.expected_signer_sha256 is not None
            and args.expected_signers_sha256 is not None):
        parser.error("--expected-signer-sha256 contradicts "
                     "--expected-signers-sha256: pass one or the other")
    report_dir = Path(args.report_dir).expanduser().resolve()
    # An arbitrary input name could otherwise collide with a log/report name.
    # Keeping the original APK outside the output tree makes that impossible.
    if inside_directory(Path(args.apk).expanduser().resolve(), report_dir):
        print("APK must be outside the report directory so it cannot be overwritten", file=sys.stderr)
        return 1
    report = {"schema_version": 1, "status": "failed", "checks": {}}
    try:
        report_dir.mkdir(parents=True, exist_ok=True)
        if not report_dir.is_dir():
            raise VerificationError("Report path is not a directory")
        verify(args, report_dir, report)
    except (VerificationError, OSError, ValueError, zipfile.BadZipFile,
            RuntimeError, EOFError, zlib.error) as error:
        report["error"] = str(error)
        print(f"APK verification failed: {error}", file=sys.stderr)
    try:
        write_text(report_dir, "report.json", json.dumps(report, ensure_ascii=False, indent=2) + "\n")
    except (VerificationError, OSError) as error:
        print(f"Cannot save verification report: {error}", file=sys.stderr)
        return 1
    if report["status"] != "passed":
        return 1
    print(f"Verified {report['apk']['name']}: {report['apk']['sha256']}")
    print(f"Report: {report_dir / 'report.json'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
