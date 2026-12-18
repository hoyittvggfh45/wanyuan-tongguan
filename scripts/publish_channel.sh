#!/usr/bin/env bash
# 构建成功上传频道（2026-12-16 用户令：每次构建成功把软件上传到
# 频道 https://t.me/hmsjjq）。鉴权版 tag 构建、Release 发布后调用。
#
# APK 约 90MB，超过 Bot API 云端 sendDocument 50MB 上限：
# - 配了 TG_API_ID/TG_API_HASH 时起本地 telegram-bot-api 服务
#   （--local 模式上限 2GB）把 APK 文件本体发进频道；
# - 只配 TG_CHANNEL_BOT_TOKEN 时先发版本消息+Release 下载链接，
#   并在日志明示文件本体待配 api_id/api_hash；
# - 令牌都没配时只警告跳过，不把已成功的构建打失败。
# 机器人必须是频道管理员（鉴权机器人已在频道发置顶，令牌同值
# 复制到仓库 Secret TG_CHANNEL_BOT_TOKEN 即可，值不进仓）。
set -uo pipefail

channel="${TG_CHANNEL:-@hmsjjq}"
tag="${GITHUB_REF_NAME:-}"
release_dir="${RUNNER_TEMP:-/tmp}/release-assets"
apk_name="hmfq-${tag}-arm64.apk"
apk_path="$release_dir/$apk_name"
notes_file="${RUNNER_TEMP:-/tmp}/release-notes.md"

if [ -z "${TG_CHANNEL_BOT_TOKEN:-}" ]; then
  echo "::warning::TG_CHANNEL_BOT_TOKEN 未配，跳过上传频道 $channel（构建本身已成功，Release 已发布）"
  exit 0
fi
if [ ! -f "$apk_path" ]; then
  echo "::warning::找不到 $apk_path，跳过上传频道"
  exit 0
fi

sha="$(sha256sum "$apk_path" | cut -d ' ' -f 1)"
notes=""
if [ -f "$notes_file" ]; then
  notes="$(head -c 700 "$notes_file")"
fi
caption="鸿蒙视界 ${tag} · 手机版 · arm64-v8a
构建成功，正式签名（149 起换签名单签，须卸载旧版重装，装前导出备份）。
SHA-256：${sha}
个人版下载：私聊鉴权机器人点「软件下载」，注入鉴权免输入。
${notes}"
# Telegram caption 上限 1024 字。
caption="$(printf '%s' "$caption" | head -c 1000)"

send_message() {
  curl -sS -X POST "https://api.telegram.org/bot${TG_CHANNEL_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${channel}" \
    --data-urlencode "text=$1" \
    --data-urlencode "disable_web_page_preview=true"
}

if [ -n "${TG_API_ID:-}" ] && [ -n "${TG_API_HASH:-}" ]; then
  # 本地 Bot API 服务发文件本体（>50MB 唯一官方路）。
  workdir="$(mktemp -d)"
  cp "$apk_path" "$workdir/$apk_name"
  docker rm -f tg-bot-api >/dev/null 2>&1 || true
  docker run -d --name tg-bot-api -p 8081:8081 \
    -e TELEGRAM_API_ID="$TG_API_ID" \
    -e TELEGRAM_API_HASH="$TG_API_HASH" \
    -v "$workdir:/data" \
    aiogram/telegram-bot-api:latest \
    --local --http-port=8081 --dir=/data >/dev/null
  for _ in $(seq 1 30); do
    if curl -sS "http://localhost:8081/bot${TG_CHANNEL_BOT_TOKEN}/getMe" \
        | grep -q '"ok":true'; then
      break
    fi
    sleep 2
  done
  resp="$(curl -sS -X POST \
    "http://localhost:8081/bot${TG_CHANNEL_BOT_TOKEN}/sendDocument" \
    --data-urlencode "chat_id=${channel}" \
    --data-urlencode "document=file:///data/${apk_name}" \
    --data-urlencode "caption=${caption}")"
  docker rm -f tg-bot-api >/dev/null 2>&1 || true
  echo "频道文件上传回执：$(printf '%s' "$resp" | head -c 300)"
  if printf '%s' "$resp" | grep -q '"ok":true'; then
    echo "已上传 $apk_name 到频道 $channel"
    exit 0
  fi
  echo "::warning::本地 Bot API 发文件失败，退回发版本消息+链接"
fi

release_url="https://github.com/${GITHUB_REPOSITORY:-hoyittvggfh45/wanyuan-tongguan}/releases/tag/${tag}"
resp="$(send_message "${caption}
下载：${release_url}
（APK 约 90MB 超 Bot API 50MB 上限，文件本体待配 TG_API_ID/TG_API_HASH 走本地 Bot API 上传）")"
echo "频道消息回执：$(printf '%s' "$resp" | head -c 300)"
if printf '%s' "$resp" | grep -q '"ok":true'; then
  echo "已发版本消息到频道 $channel"
else
  echo "::warning::频道消息发送失败（机器人是否频道管理员/令牌是否对），构建与 Release 不受影响"
fi
