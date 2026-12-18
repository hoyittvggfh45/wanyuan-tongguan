#!/usr/bin/env python3
"""Generate per-release notes from the commits in this release.

Root cause of the stale-notes bug (2026-12-15): CI copied the static
RELEASE_NOTES.md (frozen at 2026.12.117) into every new Release, so
v2026.12.135 shipped with 117/103 notes and the bot group notice
repeated them. Notes are now derived from the actual commits between
the previous version tag and this one; the static file is history only
and is never used for a release again.

Usage:
  make_release_notes.py --tag v2026.12.136 --title '鸿蒙视界 v2026.12.136'
                        [--prev v2026.12.135] [--repo owner/name]

Commit subjects in this repo are long Chinese summaries: headline plus
parenthesised detail. The bullet is the headline (text before the first
parenthesis), capped, de-duplicated, newest first.
"""
import argparse
import json
import re
import subprocess
import sys


def run(cmd):
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
    except Exception:
        return None
    return out.stdout if out.returncode == 0 else None


def version_key(tag):
    nums = re.findall(r"\d+", tag or "")
    return tuple(int(n) for n in nums) if nums else (0,)


def previous_tag(current, repo):
    tags = []
    out = run(["git", "tag", "--list", "v*"])
    if out:
        tags += [t.strip() for t in out.splitlines() if t.strip()]
    if repo and len(tags) < 2:
        out = run(["gh", "api", f"repos/{repo}/tags?per_page=100",
                   "--jq", ".[].name"])
        if out:
            tags += [t.strip() for t in out.splitlines() if t.strip()]
    older = [t for t in set(tags)
             if t != current and version_key(t) < version_key(current)]
    return max(older, key=version_key) if older else None


def commit_subjects(prev, current, repo):
    # Local history first (full clone / local run).
    if prev:
        out = run(["git", "log", "--no-merges", "--format=%s",
                   f"{prev}..{current}"])
        if out and out.strip():
            return out.splitlines()
    # CI checkout is shallow: ask GitHub to compare the two tags.
    if prev and repo:
        out = run(["gh", "api", f"repos/{repo}/compare/{prev}...{current}"])
        if out:
            try:
                commits = json.loads(out).get("commits", [])
            except Exception:
                commits = []
            subjects = []
            for c in reversed(commits):  # API is oldest-first
                msg = (c.get("commit") or {}).get("message") or ""
                if msg.strip():
                    subjects.append(msg.splitlines()[0])
            if subjects:
                return subjects
    # No previous tag / no history: at least name this release's commit.
    out = run(["git", "log", "-1", "--format=%s", current])
    return out.splitlines() if out and out.strip() else []


def headline(subject):
    s = subject.strip()
    if not s or s.lower().startswith("merge "):
        return ""
    for sep in ("(", "（"):
        i = s.find(sep)
        if i >= 4:
            s = s[:i]
            break
    s = s.strip().rstrip(":：,，;； ")
    if len(s) > 90:
        s = s[:90].rstrip() + "…"
    return s


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tag", required=True)
    ap.add_argument("--title", required=True)
    ap.add_argument("--prev", default="")
    ap.add_argument("--repo", default="")
    args = ap.parse_args()

    prev = args.prev or previous_tag(args.tag, args.repo)
    bullets, seen = [], set()
    for subject in commit_subjects(prev, args.tag, args.repo):
        h = headline(subject)
        if h and h not in seen:
            seen.add(h)
            bullets.append(h)
        if len(bullets) >= 20:
            break

    lines = [f"## {args.title} 更新", ""]
    if bullets:
        lines += [f"- {b}" for b in bullets]
    else:
        lines.append("- 本版修复与改进（提交明细见仓库）")
    # 2026-12-18 用户令换签名不覆盖安装：149 起单签新钥，
    # 说明必须明示卸载重装；148 及以前仍是 lineage 双签覆盖装。
    def _ver(tag):
        try:
            return tuple(int(x) for x in tag.lstrip("v").split("."))
        except ValueError:
            return (0,)
    if _ver(args.tag) >= (2026, 12, 149):
        install_line = ("**换签名，不能覆盖安装**：须先卸载旧版再装本版，"
                        "直接覆盖会报签名冲突；卸载清数据（书架/历史/收藏/"
                        "已装站点/网盘登录态/鉴权绑定），装前先导出备份"
                        "（MYTV/db）装后导回；装完打开自动注册、ID 自动填，"
                        "须重新绑定（一号一台，旧绑定作废）。")
    else:
        install_line = "**可覆盖安装**：签名 lineage 双签，可直接覆盖安装旧版，数据保留。"
    lines += ["", install_line]
    sys.stdout.write("\n".join(lines) + "\n")


if __name__ == "__main__":
    main()
