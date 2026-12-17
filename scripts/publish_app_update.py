#!/usr/bin/env python3
"""整包自动更新清单发布（双版同口径）。

定根：测试仓 hongmeng-yingshi 是私有仓，壳内未登录调 GitHub
Releases API 恒 404，测试版软件更新页查不到新版。整包 APK 与
清单改放公开仓 fanren-apk-plugins（app-update/manifest.json +
Release 资产 app-update-<flavor>-<versionCode>），壳内
AppUpdateChecker 先查本版发布仓、失败走清单兜底。鉴权版也
同路发布，API 限流时照样查得到。

用法（令牌只经环境变量临时用，不落盘不打印）：
  GH_TOKEN=... python3 scripts/publish_app_update.py \
      --flavor test --version 2026.12.139 --version-code 202612139 \
      --apk path/to/hmys-test-v2026.12.139-arm64.apk \
      --notes-file release-notes.md
  --dry-run 只算清单条目不上传。

注意：APK 进公开仓后任何人可下载。测试版已转私有
（用户 2026-12-16 令），本脚本只许发鉴权版，测试版整包
私发、热更新走鉴权版通道。
"""
import argparse
import base64
import hashlib
import json
import os
import sys
import urllib.error
import urllib.request
from datetime import datetime, timezone

REPO = "hoyittvggfh45/fanren-apk-plugins"
MANIFEST_PATH = "app-update/manifest.json"


def api(token, method, url, data=None, ctype="application/json"):
    req = urllib.request.Request(url, method=method)
    req.add_header("Authorization", f"Bearer {token}")
    req.add_header("Accept", "application/vnd.github+json")
    req.add_header("User-Agent", "hongmeng-app-update")
    body = None
    if data is not None:
        body = data if isinstance(data, bytes) else json.dumps(data).encode()
        req.add_header("Content-Type", ctype)
    try:
        with urllib.request.urlopen(req, body, timeout=180) as resp:
            raw = resp.read()
            return resp.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as err:
        raw = err.read()
        try:
            return err.code, json.loads(raw) if raw else {}
        except Exception:
            return err.code, {"raw": raw[:200].decode(errors="ignore")}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    # 测试版已转私有(用户2026-12-16令):公开仓只许发鉴权版
    parser.add_argument("--flavor", choices=["auth"], required=True)
    parser.add_argument("--version", required=True, help="如 2026.12.139")
    parser.add_argument("--version-code", type=int, required=True)
    parser.add_argument("--apk", required=True)
    parser.add_argument("--notes", default="")
    parser.add_argument("--notes-file", default="")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    notes = args.notes
    if args.notes_file:
        notes = open(args.notes_file, encoding="utf-8").read()
    data = open(args.apk, "rb").read()
    apk_name = os.path.basename(args.apk)
    entry = {
        "flavor": args.flavor,
        "version": args.version,
        "versionCode": args.version_code,
        "tag": f"v{args.version}",
        "name": f"{'鸿蒙影视' if args.flavor == 'test' else '鸿蒙视界'} {args.version}",
        "notes": notes,
        "apkName": apk_name,
        "apkSize": len(data),
        "apkSha256": hashlib.sha256(data).hexdigest(),
        "publishedAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    if args.dry_run:
        print(json.dumps(entry, ensure_ascii=False, indent=2))
        return

    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if not token:
        sys.exit("缺 GH_TOKEN/GITHUB_TOKEN 环境变量（令牌不落盘）")

    tag = f"app-update-{args.flavor}-{args.version_code}"
    status, rel = api(token, "GET",
                      f"https://api.github.com/repos/{REPO}/releases/tags/{tag}")
    if status == 404:
        status, rel = api(token, "POST",
                          f"https://api.github.com/repos/{REPO}/releases", {
                              "tag_name": tag,
                              "name": entry["name"],
                              "body": notes or entry["name"],
                              "draft": False,
                              "prerelease": False,
                          })
    assert status in (200, 201), f"release: {status} {rel.get('message')}"
    # 重跑残留清理：同名覆盖外，异名旧资产一并删，不留公开
    # 可下的残留包（2026-12-17 核查）。
    for asset in rel.get("assets", []):
        api(token, "DELETE",
            f"https://api.github.com/repos/{REPO}/releases/assets/{asset['id']}")
    upload = rel["upload_url"].split("{")[0] + f"?name={apk_name}"
    status, asset = api(token, "POST", upload, data, "application/octet-stream")
    assert status == 201, f"upload: {status} {asset.get('message')}"
    entry["apkUrl"] = asset["browser_download_url"]
    entry["htmlUrl"] = rel["html_url"]
    print(f"{args.flavor} {tag} asset {asset['size']}B {entry['apkUrl']}")

    url = f"https://api.github.com/repos/{REPO}/contents/{MANIFEST_PATH}"
    status, cur = api(token, "GET", url + "?ref=main")
    manifest = {"version": 1, "releases": []}
    sha = None
    if status == 200:
        sha = cur["sha"]
        manifest = json.loads(base64.b64decode(cur["content"]))
    releases = [r for r in manifest.get("releases", [])
                if not (r.get("flavor") == args.flavor
                        and r.get("versionCode") == args.version_code)]
    releases.append(entry)
    manifest = {"version": 1, "releases": releases}
    body = {
        "message": f"app-update: {args.flavor} {args.version} 整包自动更新清单",
        "content": base64.b64encode(
            json.dumps(manifest, ensure_ascii=False, indent=2).encode()
        ).decode(),
        "branch": "main",
    }
    if sha:
        body["sha"] = sha
    status, res = api(token, "PUT", url, body)
    assert status in (200, 201), f"manifest put: {status} {res.get('message')}"
    print(f"manifest committed {res['commit']['sha'][:9]} releases={len(releases)}")
    try:
        urllib.request.urlopen(
            f"https://purge.jsdelivr.net/gh/{REPO}@main/{MANIFEST_PATH}",
            timeout=30).read()
        print("jsdelivr purge ok")
    except Exception as err:
        print(f"jsdelivr purge failed (non-fatal): {err}")


if __name__ == "__main__":
    main()
