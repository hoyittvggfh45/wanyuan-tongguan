#!/usr/bin/env python3
"""预设频道基础包存取（2026-12-17 用户令改频道取包注入）。

包构建完发预设频道 https://t.me/hmsjjq，用户领取时机器人从频道
取已构建成功的包注入鉴权 ID 私发，不走云构建排队。频道是公开
频道，基础包明文发进去任何人能下载重签绕鉴权（不能漏），故发
频道的是 AES-256-CTR 加密件（密钥只在仓库 Secret BASE_PKG_KEY，
IV 随机前置），公开下载只是密文；领取时云端取密文解密、SHA-256
验明文、注入个人标识、机器人私发文件本体。

用法（env: BASE_PKG_KEY 64 位 hex；TG_API_ID/TG_API_HASH/
TG_BOT_TOKEN；TG_BASE_CHANNEL 默认 -1006056135762）：
  base_channel.py pack <apk> <out.enc>
  base_channel.py unpack <in.enc> <apk> <sha256>
  base_channel.py post <enc> <caption_file>   # 打印 message_id
  base_channel.py fetch <message_id> <out.enc>
  base_channel.py fetch-draft <repo> <tag> <apk_name> <out.apk>
"""
import asyncio
import hashlib
import os
import subprocess
import sys

CHANNEL = int(os.environ.get("TG_BASE_CHANNEL", "-1006056135762"))


def key_hex():
    k = os.environ.get("BASE_PKG_KEY", "").strip()
    assert len(k) == 64 and all(c in "0123456789abcdef" for c in k.lower()), \
        "BASE_PKG_KEY 须 64 位 hex（仓库 Secret）"
    return k.lower()


def pack(apk, out):
    iv = os.urandom(16)
    with open(out, "wb") as f:
        f.write(iv)
        f.flush()
        subprocess.run(
            ["openssl", "enc", "-aes-256-ctr", "-nosalt", "-K", key_hex(),
             "-iv", iv.hex(), "-in", apk],
            stdout=f, check=True)
    print(f"加密件 {out} {os.path.getsize(out)} B")


def unpack(enc, apk, sha256):
    with open(enc, "rb") as f:
        iv = f.read(16)
        assert len(iv) == 16, "加密件太短"
        rest = f.read()
    tmp = enc + ".body"
    with open(tmp, "wb") as f:
        f.write(rest)
    try:
        subprocess.run(
            ["openssl", "enc", "-d", "-aes-256-ctr", "-nosalt", "-K", key_hex(),
             "-iv", iv.hex(), "-in", tmp, "-out", apk], check=True)
    finally:
        os.unlink(tmp)
    h = hashlib.sha256()
    with open(apk, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    assert h.hexdigest() == sha256, \
        f"解密后 SHA-256 不一致 {h.hexdigest()} != {sha256}，不吐包"
    with open(apk, "rb") as f:
        assert f.read(2) == b"PK", "解密后不是 APK/ZIP"
    print(f"解密验过 {apk} {os.path.getsize(apk)} B sha256 一致")


async def _client():
    # 每单空会话登录机器人会触发 ImportBotAuthorization FloodWait
    # （2026-12-17 任务 9d893542 取包步等 688 秒全单失败定根）：
    # 会话落盘复用（取包与发文件共用一次登录），限流等满重试。
    from telethon import TelegramClient
    from telethon.errors import FloodWaitError
    from telethon.sessions import StringSession
    sess_file = os.environ.get("TG_BOT_SESSION_FILE", ".bot_session")
    saved = ""
    if os.path.exists(sess_file):
        saved = open(sess_file, encoding="utf-8").read().strip()
    last = None
    for attempt in range(1, 5):
        client = TelegramClient(
            StringSession(saved) if saved else StringSession(),
            int(os.environ["TG_API_ID"]), os.environ["TG_API_HASH"])
        try:
            await client.start(bot_token=os.environ["TG_BOT_TOKEN"])
            break
        except FloodWaitError as e:
            last = e
            print(f"机器人登录限流等 {e.seconds + 15} 秒重试"
                  f"（尝试 {attempt}）", flush=True)
            # 保留本次会话 auth key 再重试：每试新空会话等于重新
            # ImportBotAuthorization，限流越撞越久（2026-12-17
            # 任务 2342fde0 预设001 单 09:52 派发 30 分钟包没到，
            # 同批 6 单同秒登录互撞 FloodWait 定根）。
            try:
                saved = client.session.save() or saved
            except Exception:
                pass
            try:
                await client.disconnect()
            except Exception:
                pass
            await asyncio.sleep(e.seconds + 15)
    else:
        raise last
    try:
        with open(sess_file, "w", encoding="utf-8") as f:
            f.write(client.session.save())
        os.chmod(sess_file, 0o600)
    except Exception:
        pass
    return client


async def post(enc, caption_file):
    caption = open(caption_file, encoding="utf-8").read()[:1000]
    client = await _client()
    try:
        msg = await client.send_file(
            CHANNEL, enc, caption=caption, force_document=True)
        print(f"MESSAGE_ID={msg.id}")
        return msg.id
    finally:
        await client.disconnect()


async def fetch(message_id, out):
    # 并行分块下载：telethon download_media 单连接 90MB 实测
    # 3 分钟，比草稿取包还慢；8 路 GetFile 并行拉同一文件。
    from telethon.tl import functions, types
    client = await _client()
    try:
        msg = await client.get_messages(CHANNEL, ids=int(message_id))
        assert msg and msg.media, f"频道消息 {message_id} 无文件"
        doc = msg.media.document
        location = types.InputDocumentFileLocation(
            id=doc.id, access_hash=doc.access_hash,
            file_reference=doc.file_reference, thumb_size="")
        size = doc.size
        part = 512 * 1024  # GetFile limit 须 512KB 档，尾块也给满档
        offsets = list(range(0, size, part))
        chunks = [None] * len(offsets)
        sem = asyncio.Semaphore(8)

        async def grab(i, offset):
            async with sem:
                for attempt in range(4):
                    try:
                        res = await client(functions.upload.GetFileRequest(
                            location=location, offset=offset,
                            limit=part))
                        chunks[i] = res.bytes
                        return
                    except Exception:
                        if attempt == 3:
                            raise
                        await asyncio.sleep(2 * (attempt + 1))

        await asyncio.gather(*(grab(i, o) for i, o in enumerate(offsets)))
        with open(out, "wb") as f:
            for c in chunks:
                f.write(c)
        assert os.path.getsize(out) == size, "频道取包大小不一致"
        print(f"频道取包 {message_id} -> {out} {size} B（8 路并行）")
    finally:
        await client.disconnect()


def fetch_draft(repo, tag, apk, out):
    """草稿 Release 取基础包（按 tag 接口对草稿恒 404，列 releases
    按 draft+tag 找 asset 再走 asset API 下载）。"""
    import json
    import urllib.request
    token = os.environ["GH_TOKEN"]
    found = None
    for page in range(1, 6):
        req = urllib.request.Request(
            f"https://api.github.com/repos/{repo}/releases"
            f"?per_page=100&page={page}",
            headers={"Authorization": f"Bearer {token}",
                     "Accept": "application/vnd.github+json",
                     "X-GitHub-Api-Version": "2022-11-28"})
        rels = json.load(urllib.request.urlopen(req, timeout=60))
        if not rels:
            break
        for rel in rels:
            if rel.get("tag_name") != tag:
                continue
            for asset in rel.get("assets", []):
                if asset["name"] == apk and (
                        found is None or rel.get("draft")):
                    found = (asset["id"], asset["size"],
                             bool(rel.get("draft")))
        if found and found[2]:
            break
    assert found, f"同 tag Release 找不到基础包 {tag}/{apk}"
    req = urllib.request.Request(
        f"https://api.github.com/repos/{repo}/releases/assets/{found[0]}",
        headers={"Authorization": f"Bearer {token}",
                 "Accept": "application/octet-stream"})
    with urllib.request.urlopen(req, timeout=300) as r, open(out, "wb") as f:
        while True:
            chunk = r.read(1 << 20)
            if not chunk:
                break
            f.write(chunk)
    assert os.path.getsize(out) == found[1], "基础包大小不一致"
    print(f"草稿取包 {tag}/{apk} draft={found[2]} {found[1]} B")


def main(argv):
    cmd = argv[1] if len(argv) > 1 else ""
    if cmd == "pack":
        pack(argv[2], argv[3])
    elif cmd == "unpack":
        unpack(argv[2], argv[3], argv[4])
    elif cmd == "post":
        asyncio.run(post(argv[2], argv[3]))
    elif cmd == "fetch":
        asyncio.run(fetch(argv[2], argv[3]))
    elif cmd == "fetch-draft":
        fetch_draft(argv[2], argv[3], argv[4], argv[5])
    else:
        print(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
