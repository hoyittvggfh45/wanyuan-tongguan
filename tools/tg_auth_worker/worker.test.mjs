// Worker 逻辑单测：node --test worker.test.mjs（KV/TG/GitHub 全 mock）。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { assignCert, deviceSecretHash, handleRequest, pickOfficialApk, injectPackageAuth, injectPackageAuthStream, isInChat, latestRelease, mpCron, PANEL_HTML, parseApkSigningBlock, releaseNotesExcerpt, verifyInitData, verifyInitDataDetailed, applyWatchReport, watchRankView, watchRankAppView, ZAKA_CHECKIN_URL, dbFilePathAllowed } from './worker.js';

function makeKv() {
  const map = new Map();
  return {
    map,
    async get(k) { return map.get(k) ?? null; },
    async put(k, v) { map.set(k, v); },
    async delete(k) { map.delete(k); },
  };
}

async function makeEnv() {
  const pair = await crypto.subtle.generateKey(
    { name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']);
  const jwk = await crypto.subtle.exportKey('jwk', pair.privateKey);
  const pubJwk = await crypto.subtle.exportKey('jwk', pair.publicKey);
  const kv = makeKv();
  kv.map.set('config:chat_id', '-1004456248152');
  return {
    env: {
      TG_AUTH: kv,
      BOT_TOKEN: 'test-bot-token',
      SOURCE_KEY: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
      SIGNING_KEY_JWK: JSON.stringify(jwk),
      CREDENTIAL_PUBLIC_KEYS_JWK: JSON.stringify([pubJwk]),
      WEBHOOK_SECRET: 'hook-secret',
      CHAT_ID: '-1004456248152',
    },
    publicKey: pair.publicKey,
  };
}

const req = (path, body, headers = {}) => new Request(`https://x${path}`, {
  method: 'POST',
  headers: { 'content-type': 'application/json', ...headers },
  body: JSON.stringify(body),
});
const get = (path) => new Request(`https://x${path}`, { method: 'GET' });
const hook = (body) => req('/bot', body, { 'x-telegram-bot-api-secret-token': 'hook-secret' });

// fetch mock：getChatMember 按 memberStatus 回，sendMessage 记录，
// GitHub release 回固定最新版。
function makeFetch({ memberStatus = 'member', sent = [], rel142 = false } = {}) {
  let nextMessageId = 1000;
  return async (url, init = {}) => {
    if (url.includes('actions/workflows/personal-package.yml/dispatches')) {
      sent.push({ url, payload: JSON.parse(init.body) });
      return { status: 204, json: async () => ({}) };
    }
    if (url.includes('api.github.com')) {
      if (url.includes('per_page')) {
        const rel = (tag, assets) => ({
          tag_name: tag, name: `鸿蒙视界 ${tag.slice(1)}`,
          published_at: '2026-12-12T00:00:00Z',
          html_url: `https://github.com/hoyittvggfh45/wanyuan-tongguan/releases/tag/${tag}`,
          body: '更新要点测试',
          assets,
        });
        return { status: 200, json: async () => [
          ...(rel142 ? [rel('v2026.12.142', [{
            name: 'hmfq-v2026.12.142-arm64.apk',
            browser_download_url: 'https://github.com/hoyittvggfh45/wanyuan-tongguan/releases/download/v2026.12.142/app.apk',
            size: 104857600,
          }])] : []),
          rel('v2026.12.96', [{
            name: 'hongmeng-2026.12.96-arm64.apk',
            browser_download_url: 'https://github.com/hoyittvggfh45/wanyuan-tongguan/releases/download/v2026.12.96/app.apk',
            size: 104857600, digest: 'sha256:abc123',
          }]),
          rel('v2026.12.95', [{
            name: 'hongmeng-2026.12.95-tv-arm64.apk',
            browser_download_url: 'https://github.com/hoyittvggfh45/wanyuan-tongguan/releases/download/v2026.12.95/app-tv.apk',
            size: 104857600,
          }]),
        ] };
      }
      return {
        status: 200,
        json: async () => ({
          tag_name: 'v2026.12.96',
          name: '鸿蒙视界 2026.12.96',
          published_at: '2026-12-12T00:00:00Z',
          html_url: 'https://github.com/hoyittvggfh45/wanyuan-tongguan/releases/tag/v2026.12.96',
          assets: [
            {
              name: 'hongmeng-2026.12.96.apk',
              browser_download_url: 'https://github.com/hoyittvggfh45/wanyuan-tongguan/releases/download/v2026.12.96/app.apk',
              size: 104857600,
              digest: 'sha256:abc123',
            },
            {
              name: 'hongmeng-2026.12.96.apk.sha256',
              browser_download_url: 'https://example.com/app.apk.sha256',
            },
          ],
        }),
      };
    }
    const payload = JSON.parse(init.body);
    sent.push({ url, payload });
    if (url.endsWith('/getChatMember')) {
      return { json: async () => ({ ok: true, result: { status: memberStatus, user: { id: 42, first_name: '张三', username: 'zhangsan' } } }) };
    }
    return { json: async () => ({ ok: true,
      result: { message_id: ++nextMessageId } }) };
  };
}

async function makeInitData(botToken, user, authDate) {
  const params = new URLSearchParams({
    auth_date: String(authDate),
    query_id: 'AAEtest',
    user: JSON.stringify(user),
  });
  const pairs = [...params.entries()].map(([k, v]) => `${k}=${v}`).sort();
  const hmac = async (key, text) => {
    const k = await crypto.subtle.importKey('raw', key,
      { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
    return new Uint8Array(await crypto.subtle.sign(
      'HMAC', k, new TextEncoder().encode(text)));
  };
  const secret = await hmac(new TextEncoder().encode('WebAppData'), botToken);
  const hash = [...await hmac(secret, pairs.join('\n'))]
    .map((b) => b.toString(16).padStart(2, '0')).join('');
  params.set('hash', hash);
  return params.toString();
}

test('isInChat 群/在群状态口径', () => {
  assert.equal(isInChat({ status: 'member' }), true);
  assert.equal(isInChat({ status: 'administrator' }), true);
  assert.equal(isInChat({ status: 'creator' }), true);
  assert.equal(isInChat({ status: 'restricted', is_member: true }), true);
  assert.equal(isInChat({ status: 'restricted', is_member: false }), false);
  assert.equal(isInChat({ status: 'left' }), false);
  assert.equal(isInChat({ status: 'kicked' }), false);
  assert.equal(isInChat(null), false);
});

test('注册 ID 全链：私聊要 ID→软件 claim 绑定→凭证验签带 key_fp', async () => {
  const { env, publicKey } = await makeEnv();
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => 1_700_000_000 };
  const device = 'device-1234567890abcdef';

  // 伪造 webhook（无密钥头）被拒。
  const forged = await handleRequest(req('/bot', {
    message: { text: 'hi', from: { id: 42 }, chat: { id: 42, type: 'private' } },
  }), env, deps);
  assert.equal(forged.status, 403);

  // 私聊任意消息 → 查在群 → 发注册 ID。
  const res = await handleRequest(hook({
    message: { text: '你好', from: { id: 42 }, chat: { id: 42, type: 'private' } },
  }), env, deps);
  assert.equal(res.status, 200);
  const replyText = sent.at(-1).payload.text;
  const regId = replyText.match(/注册 ID：([A-Z2-9]{10})/)[1];
  assert.ok(sent.at(-1).payload.reply_markup.keyboard);

  // 填错 ID 不绑。
  const bad = await (await handleRequest(
    req('/bind/claim', { device_id: device, reg_id: 'ZZZZZZZZZZ' }), env, deps)).json();
  assert.equal(bad.reason, 'invalid_reg');

  // 填对 ID（小写也认）→ 绑定+凭证+密钥。
  const claim = await (await handleRequest(
    req('/bind/claim', { device_id: device, reg_id: regId.toLowerCase() }), env, deps)).json();
  assert.equal(claim.in_group, true);
  assert.equal(claim.source_key, env.SOURCE_KEY);
  const [bodyB64, sigB64] = claim.credential.split('.');
  const payload = JSON.parse(Buffer.from(bodyB64, 'base64url').toString());
  assert.equal(payload.tg_id, 42);
  assert.equal(payload.device_id, device);
  assert.match(payload.key_fp, /^[0-9a-f]{16}$/);
  const ok = await crypto.subtle.verify(
    { name: 'ECDSA', hash: 'SHA-256' }, publicKey,
    Buffer.from(sigB64, 'base64url'),
    new TextEncoder().encode(bodyB64));
  assert.equal(ok, true);

  // 激活码持码激活（2026-12-18 用户令手动旧ID必须能绑定）：
  // 设备标识变了持同一 ID 激活本机顶旧记录，一号一设备不变。
  const replay = await (await handleRequest(req('/bind/claim',
    { device_id: 'device-9999999999999999', reg_id: regId }), env, deps)).json();
  assert.equal(replay.in_group, true);
  // 两槽共存：旧设备记录保留。
  assert.notEqual(await env.TG_AUTH.get(`device:${device}`), null);
  assert.equal(claim.activation_id, regId);

  // 同设备超时重试幂等补发（响应丢失不报无效）。
  const again = await (await handleRequest(req('/bind/claim',
    { device_id: device, reg_id: regId }), env, deps)).json();
  assert.equal(again.in_group, true);

  // 格式错与不存在细分。
  const fmt = await (await handleRequest(req('/bind/claim',
    { device_id: device, reg_id: 'abc' }), env, deps)).json();
  assert.equal(fmt.reason, 'bad_format');

  // /check 续期。
  const check = await (await handleRequest(
    req('/check', { device_id: device }), env, deps)).json();
  assert.equal(check.in_group, true);
});

test('不在群：不发注册 ID，claim 不消费 ID；退群 check 不发密钥', async () => {
  const { env } = await makeEnv();
  const sent = [];
  const leftDeps = { fetch: makeFetch({ memberStatus: 'left', sent }), now: () => 1_700_000_000 };
  await handleRequest(hook({
    message: { text: '/reg', from: { id: 42 }, chat: { id: 42, type: 'private' } },
  }), env, leftDeps);
  // 群外一律不回：一条 sendMessage 都不发。
  assert.equal(sent.filter((s) => s.url.endsWith('/sendMessage')).length, 0);
  assert.equal(await env.TG_AUTH.get('regof:42'), null);

  // 已有注册 ID 但 claim 时不在群：回 not_member 且 ID 不消费。
  await env.TG_AUTH.put('reg:ABCDEFGHJK',
    JSON.stringify({ tg_id: 42, exp: 1_700_000_600 }));
  const claim = await (await handleRequest(req('/bind/claim',
    { device_id: 'device-1234567890abcdef', reg_id: 'ABCDEFGHJK' }), env, leftDeps)).json();
  assert.equal(claim.reason, 'not_member');
  assert.notEqual(await env.TG_AUTH.get('reg:ABCDEFGHJK'), null);

  await env.TG_AUTH.put('device:device-1234567890abcdef',
    JSON.stringify({ tg_id: 42 }));
  const check = await (await handleRequest(req('/check',
    { device_id: 'device-1234567890abcdef' }), env, leftDeps)).json();
  assert.equal(check.in_group, false);
  assert.equal(check.source_key, undefined);

  const unbound = await (await handleRequest(req('/check',
    { device_id: 'device-0000000000000000' }), env, leftDeps)).json();
  assert.equal(unbound.reason, 'unbound');
});

test('底部按键：/start 私聊直接发注册 ID+按键键盘，callback 查状态/说明', async () => {
  const { env } = await makeEnv();
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => 1_700_000_000 };
  await handleRequest(hook({
    message: { text: '/start', from: { id: 42 }, chat: { id: 42, type: 'private' } },
  }), env, deps);
  const kb = sent.at(-1).payload.reply_markup.keyboard.flat();
  assert.ok(kb.some((b) => b.text === '📝 注册'));
  assert.ok(kb.some((b) => b.text === '📅 每日签到'));
  assert.ok(kb.some((b) => b.web_app?.url.endsWith('/panel')));
  // 备选路：/start 不依赖面板身份，在群直接发注册 ID。
  assert.match(sent.at(-1).payload.text, /注册 ID：[A-Z2-9]{10}/);

  await handleRequest(hook({
    callback_query: {
      id: 'cb1', data: 'status',
      from: { id: 42 }, message: { chat: { id: 42, type: 'private' } },
    },
  }), env, deps);
  assert.ok(sent.some((s) => s.url.endsWith('/answerCallbackQuery')));
  assert.match(sent.filter((x) => x.url.endsWith('/sendMessage')).at(-1).payload.text, /鸿蒙群状态：在鸿蒙群内/);
});

test('/start panel 深链：回 web_app 面板按钮带身份（群按钮走此路）', async () => {
  const { env } = await makeEnv();
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => 1_700_000_000 };
  await handleRequest(hook({
    message: { text: '/start panel', from: { id: 42 }, chat: { id: 42, type: 'private' } },
  }), env, deps);
  const kb = sent.at(-1).payload.reply_markup.inline_keyboard.flat();
  assert.ok(kb.some((b) => b.web_app?.url.endsWith('/panel')));
  assert.ok(!kb.some((b) => (b.url || '').includes('startapp')));
  // 面板没身份也能注册：同一条私聊附注册 ID。
  assert.match(sent.at(-1).payload.text, /注册 ID：[A-Z2-9]{10}/);
});

test('一号最多两槽：新旧共用，第三个踢最旧', async () => {
  const { env } = await makeEnv();
  const deps = { fetch: makeFetch(), now: () => 1_700_000_000 };
  const claimAs = async (device, code = 'ABCDEFGHJK') => {
    await env.TG_AUTH.put(`reg:${code}`,
      JSON.stringify({ tg_id: 42, exp: 1_700_000_600 }));
    return (await handleRequest(req('/bind/claim',
      { device_id: device, reg_id: code }), env, deps)).json();
  };
  await claimAs('device-aaaaaaaaaaaaaaaa');
  // 同一激活码持码激活新设备标识（卸载重装同机标识变了）：
  // 激活本机顶旧记录，一号一设备不变（2026-12-18 用户令
  // 手动复制卸载前旧ID必须能绑定，取代 already_bound 拒绝）。
  const second = await claimAs('device-bbbbbbbbbbbbbbbb');
  assert.equal(second.in_group, true);
  // 两槽共存：旧版设备记录保留，新旧版本同一 ID 都能用。
  assert.notEqual(await env.TG_AUTH.get('device:device-aaaaaaaaaaaaaaaa'), null);
  const tgRec = JSON.parse(await env.TG_AUTH.get('tg:42'));
  assert.equal(tgRec.devices.length, 2);
  // 第三个绑定踢最旧槽，上限仍是 2。
  const third = await claimAs('device-cccccccccccccccc', 'CDEFGHJKMN');
  assert.equal(third.in_group, true);
  assert.equal(await env.TG_AUTH.get('device:device-aaaaaaaaaaaaaaaa'), null);
  assert.notEqual(await env.TG_AUTH.get('device:device-bbbbbbbbbbbbbbbb'), null);
  assert.equal(JSON.parse(await env.TG_AUTH.get('tg:42')).devices.length, 2);
  await claimAs('device-bbbbbbbbbbbbbbbb', 'BCDEFGHJKM');
  assert.notEqual(await env.TG_AUTH.get('device:device-bbbbbbbbbbbbbbbb'), null);
  // 同设备重装填同一激活码不限次激活。
  const again = await (await handleRequest(req('/bind/claim',
    { device_id: 'device-bbbbbbbbbbbbbbbb', reg_id: 'BCDEFGHJKM' }),
    env, deps)).json();
  assert.equal(again.in_group, true);
  assert.equal(again.activation_id, 'BCDEFGHJKM');
});

test('旧发码接口下线', async () => {
  const { env } = await makeEnv();
  const deps = { fetch: makeFetch(), now: () => 1_700_000_000 };
  assert.equal((await handleRequest(
    req('/bind/start', { device_id: 'device-1234567890abcdef' }), env, deps)).status, 404);
  assert.equal((await handleRequest(
    req('/bind/poll', { device_id: 'device-1234567890abcdef' }), env, deps)).status, 404);
});

test('Mini App：/panel 页面路由四页签', async () => {
  const { env } = await makeEnv();
  const res = await handleRequest(get('/panel'), env, {});
  assert.equal(res.status, 200);
  assert.match(res.headers.get('content-type'), /text\/html/);
  const html = await res.text();
  for (const tab of ['订阅中心', '观看排行', '软件下载', '个人中心', '鸿蒙视界 · 鉴权助手']) {
    assert.ok(html.includes(tab), tab);
  }
  // 皇帝频道入口卡（订阅中心）：文案+频道链接齐。
  assert.ok(html.includes('皇帝频道 · 写源成品推送'));
  assert.ok(html.includes('https://t.me/+Id3ju1lRw14xMDA1'));
  // 面板点下载最新版弹窗给链接（不私发、不走公开直链口）；
  // 网页版入口在下面。
  assert.ok(html.includes('下载最新版'));
  assert.ok(html.includes('dl-modal'));
  assert.ok(!html.includes('/dl/latest'));
  assert.ok(!html.includes('私发失败'));
  assert.ok(html.indexOf('下载最新版') < html.indexOf('网页版'));
  assert.ok(html.includes('openWebPanel'));
  const ping = await (await handleRequest(get('/api/ping'), env,
    { now: () => 123 })).json();
  assert.deepEqual(ping, { ok: true, ts: 123 });
});

test('面板内联脚本必须能解析（转义语法错误曾整段没跑：页签点不动+检测卡死）', async () => {
  const { env } = await makeEnv();
  const html = await (await handleRequest(get('/panel'), env, {})).text();
  const scripts = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)]
    .map((m) => m[1]);
  assert.ok(scripts.length >= 2, '页签小脚本+主脚本');
  for (const s of scripts) assert.doesNotThrow(() => new Function(s));
  // 页签切换在独立小脚本先行定义，主脚本报错也不堵页签。
  assert.match(scripts[0], /function show\(/);
  assert.match(html, /自动检测超时/);
});

test('initData 验签：真签名过、伪造/过期拒', async () => {
  const now = 1_700_000_000;
  const user = { id: 42, first_name: '测', username: 'tester' };
  const good = await makeInitData('test-bot-token', user, now);
  assert.equal((await verifyInitData(good, 'test-bot-token', now))?.id, 42);
  const forged = await makeInitData('wrong-token', user, now);
  assert.equal(await verifyInitData(forged, 'test-bot-token', now), null);
  const stale = await makeInitData('test-bot-token', user, now - 90000);
  assert.equal(await verifyInitData(stale, 'test-bot-token', now), null);
  assert.equal(await verifyInitData('', 'test-bot-token', now), null);
  assert.equal(await verifyInitData('hash=deadbeef', 'test-bot-token', now), null);
  // 新版客户端带 Ed25519 signature 字段：data-check-string 须排除，
  // 否则验签恒失败、面板恒显没身份。
  const withSig = good + '&signature=ed25519sigvalue';
  assert.equal((await verifyInitData(withSig, 'test-bot-token', now))?.id, 42);
  // 诊断细分：空/伪造/过期分得清。
  assert.equal((await verifyInitDataDetailed('', 'test-bot-token', now)).reason, 'empty');
  assert.equal((await verifyInitDataDetailed(forged, 'test-bot-token', now)).reason, 'bad_signature');
  assert.equal((await verifyInitDataDetailed(stale, 'test-bot-token', now)).reason, 'expired');
  // hash 多一层编码（真机 bad_signature 形态）：再解一层兜底验通。
  const doubleEncoded = encodeURIComponent(withSig);
  assert.equal((await verifyInitData(doubleEncoded, 'test-bot-token', now))?.id, 42);
  // 伪造多编码一层仍拒。
  assert.equal(await verifyInitData(encodeURIComponent(forged), 'test-bot-token', now), null);
});

test('/api/panel：验签后回绑定/站点/动态最新 Release 并缓存', async () => {
  const { env } = await makeEnv();
  const now = 1_700_000_000;
  let githubCalls = 0;
  const baseFetch = makeFetch();
  const countingFetch = async (url, init) => {
    if (url.includes('api.github.com')) githubCalls++;
    return baseFetch(url, init);
  };
  const deps = { fetch: countingFetch, now: () => now };
  const initData = await makeInitData('test-bot-token',
    { id: 42, first_name: '测' }, now);

  const bad = await handleRequest(req('/api/panel', { initData: 'x' }), env, deps);
  assert.equal(bad.status, 403);

  const data = await (await handleRequest(
    req('/api/panel', { initData }), env, deps)).json();
  assert.equal(data.ok, true);
  assert.equal(data.user.id, 42);
  assert.equal(data.channel.in_channel, true);
  assert.equal(data.bound, false);
  assert.ok(data.sites.length >= 3);
  assert.equal(data.release.tag, 'v2026.12.96');
  // 面板载荷不带下载链接：链接只在点下载时弹窗给出。
  assert.equal(data.release.apk.name, 'hongmeng-2026.12.96.apk');
  assert.equal(data.release.apk.url, undefined);
  assert.equal(data.release.page_url, undefined);
  assert.ok(!JSON.stringify(data.release).includes('releases/download'));
  assert.equal(data.release.sha256, 'abc123');
  assert.equal(data.release.dynamic, true);

  // 第二次走 KV 缓存，不再打 GitHub（防限流）。
  await handleRequest(req('/api/panel', { initData }), env, deps);
  assert.equal(githubCalls, 1);

  // 面板内要注册 ID。
  const reg = await (await handleRequest(
    req('/api/reg', { initData }), env, deps)).json();
  assert.equal(reg.ok, true);
  assert.match(reg.reg_id, /^[A-Z2-9]{10}$/);
});

test('命令菜单：/mydev /status /download /panel /help', async () => {
  const { env } = await makeEnv();
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => 1_700_000_000 };
  const cmd = async (text) => {
    await handleRequest(hook({
      message: { text, from: { id: 42 }, chat: { id: 42, type: 'private' } },
    }), env, deps);
    return sent.at(-1).payload;
  };

  assert.match((await cmd('/mydev')).text, /还没绑定/);
  await env.TG_AUTH.put('tg:42', JSON.stringify(
    { device_id: 'device-1234567890abcdef', bound_at: 1_700_000_000 }));
  const mydev = await cmd('/mydev');
  assert.match(mydev.text, /绑定时间/);
  assert.match(mydev.text, /最近验证/);
  assert.match(mydev.text, /abcdef/);

  assert.match((await cmd('/status')).text, /在鸿蒙群内/);
  const dl = await cmd('/download');
  // 机器人私聊不发下载链接，只引导打开面板弹窗拿链接。
  assert.match(dl.text, /最新版 v2026\.12\.96/);
  assert.match(dl.text, /下载链接只在机器人网页面板里弹出/);
  assert.ok(!dl.text.includes('v2026.12.95'));
  assert.ok(!JSON.stringify(dl).includes('releases/download'));
  const dlBtns = dl.reply_markup.inline_keyboard.flat();
  assert.ok(dlBtns.some((b) => b.web_app?.url.endsWith('/panel')));
  assert.ok(!dlBtns.some((b) => String(b.callback_data ?? '').startsWith('dl_')));
  const panel = await cmd('/panel');
  assert.ok(panel.reply_markup.keyboard.flat()
    .some((b) => b.web_app?.url.endsWith('/panel')));
  assert.match((await cmd('/help')).text, /使用说明/);
});

test('一次性注册：已绑定不发码，换设备重绑二次确认后发码且旧凭证作废', async () => {
  const { env } = await makeEnv();
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => 1_700_000_000 };
  const initData = await makeInitData('test-bot-token', { id: 42 }, 1_700_000_000);
  // 先绑一台（带设备名上报）。
  await env.TG_AUTH.put('reg:ABCDEFGHJK',
    JSON.stringify({ tg_id: 42, exp: 1_700_000_600 }));
  const claim = await (await handleRequest(req('/bind/claim', {
    device_id: 'device-aaaaaaaaaaaaaaaa', reg_id: 'ABCDEFGHJK',
    device_name: 'HUAWEI ALN-AL00',
  }), env, deps)).json();
  assert.equal(claim.in_group, true);

  // 面板数据带绑定设备信息。
  const panel = await (await handleRequest(
    req('/api/panel', { initData }), env, deps)).json();
  assert.equal(panel.bound, true);
  assert.equal(panel.auto_reg, null);
  assert.equal(panel.device.name, 'HUAWEI ALN-AL00');
  // 手机 UID 开头结尾显示中间打码，完整串码不下发；已绑定
  // 鉴权 ID 回显供复制（claim 的注册 ID 即激活码）。
  assert.equal(panel.device.uid_masked, 'device****aaaaaa');
  assert.equal(panel.device.activation_id, 'ABCDEFGHJK');
  assert.ok(!JSON.stringify(panel).includes('device-aaaaaaaaaaaaaaaa'));
  assert.equal(panel.device.bound_at, 1_700_000_000);
  assert.equal(panel.device.last_seen, 1_700_000_000);

  // 已绑一槽可再要码绑第二版（两槽口径）。
  const reg = await (await handleRequest(
    req('/api/reg', { initData }), env, deps)).json();
  assert.equal(reg.ok, true);
  await handleRequest(hook({
    message: { text: '注册', from: { id: 42 }, chat: { id: 42, type: 'private' } },
  }), env, deps);
  // 已绑一槽：机器人发码绑第二版。
  assert.match(sent.at(-1).payload.text, /你的注册 ID/);
  assert.notEqual(await env.TG_AUTH.get('regof:42'), null);

  // /check 最近验证节流落盘（省 KV 写）：12 小时内不写，
  // 过 12 小时才刷新 last_seen，绑定时间不动。
  const deps2 = { fetch: makeFetch({ sent }), now: () => 1_700_003_600 };
  await handleRequest(req('/check', {
    device_id: 'device-aaaaaaaaaaaaaaaa', device_name: 'HUAWEI ALN-AL00',
  }), env, deps2);
  const panel2 = await (await handleRequest(
    req('/api/panel', { initData }), env, deps2)).json();
  assert.equal(panel2.device.last_seen, 1_700_000_000);
  assert.equal(panel2.device.bound_at, 1_700_000_000);
  const depsSeen = { fetch: makeFetch({ sent }),
    now: () => 1_700_000_000 + 12 * 3600 };
  await handleRequest(req('/check', {
    device_id: 'device-aaaaaaaaaaaaaaaa', device_name: 'HUAWEI ALN-AL00',
  }), env, depsSeen);
  const panelSeen = await (await handleRequest(
    req('/api/panel', { initData }), env, depsSeen)).json();
  assert.equal(panelSeen.device.last_seen, 1_700_000_000 + 12 * 3600);

  // 二次确认重绑：发新码，旧绑定立即作废，旧设备 /check 回 unbound。
  const re = await (await handleRequest(
    req('/api/reg', { initData, rebind: true }), env, deps2)).json();
  assert.equal(re.ok, true);
  assert.equal(re.rebound, true);
  const oldCheck = await (await handleRequest(req('/check',
    { device_id: 'device-aaaaaaaaaaaaaaaa' }), env, deps2)).json();
  assert.equal(oldCheck.reason, 'unbound');
  const panel3 = await (await handleRequest(
    req('/api/panel', { initData }), env, deps2)).json();
  assert.equal(panel3.bound, false);
  assert.equal(panel3.device, null);

  // 新设备 claim 重绑码全链通（换设备不能注册回归）。
  const claim2 = await (await handleRequest(req('/bind/claim', {
    device_id: 'device-bbbbbbbbbbbbbbbb', reg_id: re.reg_id,
  }), env, deps2)).json();
  assert.equal(claim2.in_group, true);
  const check2 = await (await handleRequest(req('/check',
    { device_id: 'device-bbbbbbbbbbbbbbbb' }), env, deps2)).json();
  assert.equal(check2.in_group, true);
});

test('按钮注册流：面板按钮一键领取+自动复制，机器人按钮发码', async () => {
  const { env } = await makeEnv();
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => 1_700_000_000 };
  const html = await (await handleRequest(get('/panel'), env, {})).text();
  assert.ok(html.includes('id="claim-btn"'));
  assert.ok(html.includes('claimReg(false)'));
  assert.ok(html.includes('copyReg(true)'));
  assert.ok(html.includes('自动检测中'));
  assert.ok(html.includes('d.auto_reg'));
  // 机器人内联按钮 callback reg（未绑定）直接发码，不靠打命令。
  await handleRequest(hook({
    callback_query: { id: 'cb2', data: 'reg',
      from: { id: 42 }, message: { chat: { id: 42, type: 'private' } } },
  }), env, deps);
  assert.match(sent.filter((x) => x.url.endsWith('/sendMessage')).at(-1).payload.text, /你的注册 ID：[A-Z2-9]{10}/);
  // 群里点「直接注册」：码私发本人，群里只提示去私聊看、不带码防抢用。
  const sent2 = [];
  const deps2 = { fetch: makeFetch({ sent: sent2 }), now: () => 1_700_000_100 };
  await handleRequest(hook({
    callback_query: { id: 'cb3', data: 'reg',
      from: { id: 43 }, message: { chat: { id: -1003922090397, type: 'supergroup' } } },
  }), env, deps2);
  const priv = sent2.find((s) => s.payload.chat_id === 43);
  const grp = sent2.find((s) => s.payload.chat_id === -1003922090397);
  assert.match(priv.payload.text, /你的注册 ID：[A-Z2-9]{10}/);
  assert.ok(grp && !/[A-Z2-9]{10}/.test(grp.payload.text.replace('minsaav_bot', '')));
});

test('鸿蒙群号自动识别：my_chat_member 存 KV；未识别 fail-closed', async () => {
  const { env } = await makeEnv();
  env.TG_AUTH.map.delete('config:chat_id');
  delete env.CHAT_ID;
  const now = () => 1700000000;
  // 未识别：fail-closed 回 lookup_failed，不放行不删绑定
  // （旧口径全放行，群外人也能注册绑定）。
  env.TG_AUTH.map.set('device:dev-undiscovered-1',
    JSON.stringify({ tg_id: 42, bound_at: now(), last_seen: now() }));
  let res = await handleRequest(
    req('/check', { device_id: 'dev-undiscovered-1' }), env,
    { fetch: makeFetch({ memberStatus: 'member' }), now });
  const denied = await res.json();
  assert.equal(denied.in_group, false);
  assert.equal(denied.reason, 'lookup_failed');
  assert.ok(env.TG_AUTH.map.has('device:dev-undiscovered-1'));
  // 机器人进鸿蒙群：webhook 自动识别群号存 KV。
  res = await handleRequest(hook({
    my_chat_member: { chat: { id: -100999888777, type: 'supergroup' } },
  }), env, { fetch: makeFetch(), now });
  assert.equal(res.status, 200);
  assert.equal(env.TG_AUTH.map.get('config:chat_id'), '-100999888777');
});

test('面板自动注册：点开自动检测，在群未绑定自动发码复用，不在群不发', async () => {
  const { env } = await makeEnv();
  const deps = { fetch: makeFetch(), now: () => 1_700_000_000 };
  const initData = await makeInitData('test-bot-token', { id: 42 }, 1_700_000_000);
  const p1 = await (await handleRequest(
    req('/api/panel', { initData }), env, deps)).json();
  assert.equal(p1.bound, false);
  assert.equal(p1.auto_reg.ok, true);
  assert.match(p1.auto_reg.reg_id, /^[A-Z2-9]{10}$/);
  // 重开面板复用同一串，不作废正在填的码。
  const p2 = await (await handleRequest(
    req('/api/panel', { initData }), env, deps)).json();
  assert.equal(p2.auto_reg.reg_id, p1.auto_reg.reg_id);
  // 自动发的码能 claim 绑定。
  const claim = await (await handleRequest(req('/bind/claim', {
    device_id: 'device-cccccccccccccccc', reg_id: p1.auto_reg.reg_id,
  }), env, deps)).json();
  assert.equal(claim.in_group, true);
  // 已绑定再开面板不发码。
  const p3 = await (await handleRequest(
    req('/api/panel', { initData }), env, deps)).json();
  assert.equal(p3.bound, true);
  assert.equal(p3.auto_reg, null);
  // 不在群：不发码，提示进群。
  const { env: env2 } = await makeEnv();
  const depsOut = { fetch: makeFetch({ memberStatus: 'left' }),
    now: () => 1_700_000_000 };
  const p4 = await (await handleRequest(
    req('/api/panel', { initData }), env2, depsOut)).json();
  assert.deepEqual(p4.auto_reg, { ok: false, reason: 'not_member' });
  assert.equal(await env2.TG_AUTH.get('regof:42'), null);
});

test('退群立即失效：chat_member/left 事件删绑定，check 不在群删绑定', async () => {
  const { env } = await makeEnv();
  const deps = { fetch: makeFetch(), now: () => 1_700_000_000 };
  const bind = async (tg, dev) => {
    await env.TG_AUTH.put(`tg:${tg}`, JSON.stringify({ device_id: dev }));
    await env.TG_AUTH.put(`device:${dev}`, JSON.stringify({ tg_id: tg }));
  };
  // chat_member 退群事件（群号与 config 一致）立即删绑定。
  await bind(42, 'device-dddddddddddddddd');
  await handleRequest(hook({ chat_member: {
    chat: { id: -1004456248152 },
    new_chat_member: { user: { id: 42 }, status: 'left' },
  } }), env, deps);
  assert.equal(await env.TG_AUTH.get('tg:42'), null);
  assert.equal(await env.TG_AUTH.get('device:device-dddddddddddddddd'), null);
  const chk = await (await handleRequest(req('/check',
    { device_id: 'device-dddddddddddddddd' }), env, deps)).json();
  assert.equal(chk.reason, 'unbound');
  // 其他群退群不误伤。
  await bind(43, 'device-eeeeeeeeeeeeeeee');
  await handleRequest(hook({ chat_member: {
    chat: { id: -1009999999999 },
    new_chat_member: { user: { id: 43 }, status: 'left' },
  } }), env, deps);
  assert.ok(await env.TG_AUTH.get('tg:43'));
  // left_chat_member 群消息同样立即失效。
  await handleRequest(hook({ message: {
    chat: { id: -1004456248152, type: 'supergroup' },
    left_chat_member: { id: 43 },
  } }), env, deps);
  assert.equal(await env.TG_AUTH.get('tg:43'), null);
  // /check 实时查群不在群：删绑定，不缓存放行。
  await bind(44, 'device-ffffffffffffffff');
  const depsOut = { fetch: makeFetch({ memberStatus: 'left' }),
    now: () => 1_700_000_000 };
  const chk2 = await (await handleRequest(req('/check',
    { device_id: 'device-ffffffffffffffff' }), env, depsOut)).json();
  assert.equal(chk2.reason, 'not_member');
  assert.equal(await env.TG_AUTH.get('tg:44'), null);
  assert.equal(await env.TG_AUTH.get('device:device-ffffffffffffffff'), null);
});


test('省额度：群消息不写群号、check 不写 KV、写满不锁已绑定', async () => {
  const { env } = await makeEnv();
  const deps = { fetch: makeFetch(), now: () => 1_700_000_000 };
  let puts = 0;
  const origPut = env.TG_AUTH.put.bind(env.TG_AUTH);
  env.TG_AUTH.put = async (k, v, o) => { puts++; return origPut(k, v, o); };
  // 群里普通消息：群号没变零 KV 写（此前每条消息写一次爆额度）。
  await handleRequest(hook({ message: {
    text: 'hi', from: { id: 7 },
    chat: { id: -1004456248152, type: 'supergroup' },
  } }), env, deps);
  assert.equal(puts, 0);
  // 已绑定 check：12 小时内零 KV 写，照常下发凭证。
  env.TG_AUTH.map.set('device:device-qqqqqqqqqqqqqqqq',
    JSON.stringify({ tg_id: 42, bound_at: 1_700_000_000,
      last_seen: 1_700_000_000, device_name: 'HUAWEI X' }));
  env.TG_AUTH.map.set('tg:42',
    JSON.stringify({ device_id: 'device-qqqqqqqqqqqqqqqq',
      bound_at: 1_700_000_000, last_seen: 1_700_000_000,
      device_name: 'HUAWEI X' }));
  const chk = await (await handleRequest(req('/check', {
    device_id: 'device-qqqqqqqqqqqqqqqq', device_name: 'HUAWEI X',
  }), env, deps)).json();
  assert.equal(chk.in_group, true);
  // /check 带最新版摘要+发版群通知+首次补激活码两写，
  // 紧接着第二次零写。旧 ID 随 /check 下发壳自动写入。
  assert.ok(puts <= 4);
  assert.match(chk.activation_id, /^[A-Z2-9]{10}$/);
  assert.equal(chk.latest.tag, 'v2026.12.96');
  puts = 0;
  const chkAgain = await (await handleRequest(req('/check', {
    device_id: 'device-qqqqqqqqqqqqqqqq', device_name: 'HUAWEI X',
  }), env, deps)).json();
  assert.equal(chkAgain.in_group, true);
  assert.equal(puts, 0);
  // KV 写额度满（put 抛错）：check 仍解锁不锁人；
  // claim 回 200 quota_exceeded 止壳重试风暴，不抛 500。
  env.TG_AUTH.put = async () => { throw new Error('KV put limit exceeded'); };
  const depsLater = { fetch: makeFetch(),
    now: () => 1_700_000_000 + 13 * 3600 };
  const chk2 = await (await handleRequest(req('/check', {
    device_id: 'device-qqqqqqqqqqqqqqqq', device_name: 'HUAWEI X',
  }), env, depsLater)).json();
  assert.equal(chk2.in_group, true);
  env.TG_AUTH.map.set('reg:ABCDEFGHJK',
    JSON.stringify({ tg_id: 43, exp: 1_700_000_600 }));
  const claimRes = await handleRequest(req('/bind/claim', {
    device_id: 'device-rrrrrrrrrrrrrrrr', reg_id: 'ABCDEFGHJK',
  }), env, deps);
  assert.equal(claimRes.status, 200);
  assert.equal((await claimRes.json()).reason, 'quota_exceeded');
});

test('一键自动注册：面板带 device_id 直接绑定，软件 /check 立刻解锁', async () => {
  const { env } = await makeEnv();
  const deps = { fetch: makeFetch(), now: () => 1_700_000_000 };
  const initData = await makeInitData(env.BOT_TOKEN,
    { id: 77, first_name: 'Yi' }, 1_700_000_000);
  const deviceId = 'devabcdefghijklmnop1234';
  const panel = await (await handleRequest(req('/api/panel',
    { initData, device_id: deviceId }), env, deps)).json();
  assert.equal(panel.ok, true);
  assert.equal(panel.auto_bound, true);
  assert.equal(panel.bound, true);
  assert.equal(panel.auto_reg, null, '已直接绑定就不再发注册 ID');
  assert.ok(await env.TG_AUTH.get(`device:${deviceId}`));
  const chk = await (await handleRequest(req('/check',
    { device_id: deviceId }), env, deps)).json();
  assert.equal(chk.in_group, true);
  assert.ok(chk.credential, '绑定后软件 /check 直接拿到凭证');
  // 第二个版本/设备带本人身份来：绑第二槽，原绑定不被顶掉。
  const other = await (await handleRequest(req('/api/panel',
    { initData, device_id: 'devzzzzzzzzzzzzzzzz9999' }), env, deps)).json();
  assert.equal(other.auto_bound, true);
  assert.ok(await env.TG_AUTH.get(`device:${deviceId}`), '原绑定不被顶掉');
  // 第三个未确认重绑被拒（最多两槽）。
  const third = await (await handleRequest(req('/api/panel',
    { initData, device_id: 'devyyyyyyyyyyyyyyyy8888' }), env, deps)).json();
  assert.equal(third.auto_bound, false);
  assert.equal(third.auto_reason, 'already_bound');
});

test('半写自愈：面板已绑定但 device 记录缺失，进面板补齐壳 /check 解锁', async () => {
  const { env } = await makeEnv();
  const deps = { fetch: makeFetch(), now: () => 1_700_000_000 };
  const deviceId = 'devabcdefghijklmnop1234';
  // 半写现场：tg: 在（面板显已绑定），device: 没写成（壳恒 unbound）。
  env.TG_AUTH.map.set('tg:77', JSON.stringify({
    device_id: deviceId, bound_at: 1_700_000_000,
    last_seen: 1_700_000_000, device_name: 'HUAWEI X',
  }));
  const before = await (await handleRequest(req('/check',
    { device_id: deviceId }), env, deps)).json();
  assert.equal(before.reason, 'unbound');
  const initData = await makeInitData(env.BOT_TOKEN,
    { id: 77, first_name: 'Yi' }, 1_700_000_000);
  const panel = await (await handleRequest(req('/api/panel',
    { initData, device_id: deviceId }), env, deps)).json();
  assert.equal(panel.bound, true);
  assert.ok(await env.TG_AUTH.get(`device:${deviceId}`), 'device 记录已补齐');
  const chk = await (await handleRequest(req('/check',
    { device_id: deviceId }), env, deps)).json();
  assert.equal(chk.in_group, true);
  assert.ok(chk.credential);
});

test('半写自愈：device 在 tg 缺失，/check 补齐；换绑残留旧设备不放行', async () => {
  const { env } = await makeEnv();
  const deps = { fetch: makeFetch(), now: () => 1_700_000_000 };
  env.TG_AUTH.map.set('device:device-aaaaaaaaaaaaaaaa', JSON.stringify({
    tg_id: 42, bound_at: 1_700_000_000, last_seen: 1_700_000_000,
    device_name: 'HUAWEI X',
  }));
  const chk = await (await handleRequest(req('/check',
    { device_id: 'device-aaaaaaaaaaaaaaaa' }), env, deps)).json();
  assert.equal(chk.in_group, true);
  assert.ok(await env.TG_AUTH.get('tg:42'), 'tg 记录已补齐');
  // 已换绑到别的设备：残留旧 device 记录删掉回 unbound。
  env.TG_AUTH.map.set('tg:42', JSON.stringify({
    device_id: 'device-bbbbbbbbbbbbbbbb', bound_at: 1_700_000_000,
    last_seen: 1_700_000_000, device_name: 'HUAWEI Y',
  }));
  const stale = await (await handleRequest(req('/check',
    { device_id: 'device-aaaaaaaaaaaaaaaa' }), env, deps)).json();
  assert.equal(stale.reason, 'unbound');
  assert.equal(await env.TG_AUTH.get('device:device-aaaaaaaaaaaaaaaa'), null);
});

test('备选路：/start 不在群不发码、已绑定不重复发、额度满明示', async () => {
  const now = () => 1_700_000_000;
  const start = (env, deps, id = 42) => handleRequest(hook({
    message: { text: '/start', from: { id }, chat: { id, type: 'private' } },
  }), env, deps);

  { // 不在群：一律不回信息，不发码不提示。
    const { env } = await makeEnv();
    const sent = [];
    await start(env, { fetch: makeFetch({ memberStatus: 'left', sent }), now });
    assert.equal(sent.filter((s) => s.url.endsWith('/sendMessage')).length, 0);
  }
  { // 已绑定：显设备+换设备确认，不重复发码。
    const { env } = await makeEnv();
    const sent = [];
    env.TG_AUTH.map.set('tg:42', JSON.stringify({
      device_id: 'device-aaaaaaaaaaaaaaaa', bound_at: 1_700_000_000,
      last_seen: 1_700_000_000, device_name: 'HUAWEI ALN-AL00',
    }));
    await start(env, { fetch: makeFetch({ sent }), now });
    // 已绑一槽：发码绑第二版，不再拒。
    assert.match(sent.at(-1).payload.text, /你的注册 ID/);
  }
  { // KV 写额度满：明示明早 8 点，不静默不假装忙。
    const { env } = await makeEnv();
    const sent = [];
    env.TG_AUTH.put = async () => { throw new Error('KV put limit exceeded'); };
    await start(env, { fetch: makeFetch({ sent }), now });
    assert.match(sent.at(-1).payload.text, /额度满了，明早 8 点/);
  }
  { // 未过期码复用：重复 /start 同一串，省 KV 写。
    const { env } = await makeEnv();
    const sent = [];
    const deps = { fetch: makeFetch({ sent }), now };
    await start(env, deps);
    const first = sent.at(-1).payload.text.match(/注册 ID：([A-Z2-9]{10})/)[1];
    await start(env, deps);
    assert.equal(sent.at(-1).payload.text.match(/注册 ID：([A-Z2-9]{10})/)[1], first);
  }
});

test('面板身份诊断：hash 优先解析、CDN 异步、诊断行、不缓存', async () => {
  const { env } = await makeEnv();
  const res = await handleRequest(get('/panel'), env, {});
  assert.equal(res.headers.get('cache-control'), 'no-store');
  const html = await res.text();
  assert.ok(html.includes('id="id-diag"'), '诊断行');
  assert.ok(html.includes('身份诊断'), '诊断文案');
  assert.ok(html.includes("hp.get('tgWebAppData')"), 'hash 自解析');
  assert.ok(html.includes('<script async src="https://telegram.org/js/telegram-web-app.js"'),
    'CDN 异步不堵页面');
  assert.ok(html.includes('openTelegramLink'), 't.me 链接走 openTelegramLink');
  assert.ok(html.includes('私聊机器人直接拿注册 ID'), '备选路按钮');
  // /api/panel 失败回细分原因供诊断显因。
  const bad = await (await handleRequest(
    req('/api/panel', { initData: '' }), env, { now: () => 1_700_000_000 })).json();
  assert.equal(bad.reason, 'empty');
});

test('新机器人注册路：/bot2 回复走新 token、面板双 token 验签、未配 503', async () => {
  const { env } = await makeEnv();
  const now = () => 1_700_000_000;
  // 未配 BOT_TOKEN_2：/bot2 明示未配置，不冒充旧机器人。
  const unconf = await handleRequest(
    req('/bot2', { message: { text: '/start', from: { id: 7 }, chat: { id: 7, type: 'private' } } },
      { 'x-telegram-bot-api-secret-token': 'hook-secret' }),
    env, { fetch: makeFetch({}), now });
  assert.equal(unconf.status, 503);

  env.BOT_TOKEN_2 = '999:new-bot-token';
  env.BOT_USERNAME_2 = 'hongmeng_new_bot';
  env.WEBHOOK_SECRET_2 = 'hook-secret-2';
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now };
  // 旧 secret 打 /bot2 被拒。
  const forged = await handleRequest(
    req('/bot2', { message: { text: '/start', from: { id: 7 }, chat: { id: 7, type: 'private' } } },
      { 'x-telegram-bot-api-secret-token': 'hook-secret' }), env, deps);
  assert.equal(forged.status, 403);
  // 新机器人 /start：查群+发码回复全走新 token，共用同一存储。
  const ok = await handleRequest(
    req('/bot2', { message: { text: '/start', from: { id: 7 }, chat: { id: 7, type: 'private' } } },
      { 'x-telegram-bot-api-secret-token': 'hook-secret-2' }), env, deps);
  assert.equal(ok.status, 200);
  assert.ok(sent.length > 0 && sent.every((s) => s.url.includes('bot999:new-bot-token/')),
    '回复走新机器人 token');
  assert.match(sent.at(-1).payload.text, /注册 ID：[A-Z2-9]{10}/);
  // 面板 initData 按新机器人 token 签也能验通（双 token 验签）。
  const initData = await makeInitData('999:new-bot-token',
    { id: 7, first_name: '新' }, now());
  const panel = await (await handleRequest(
    req('/api/panel', { initData }), env, deps)).json();
  assert.equal(panel.ok, true);
  assert.equal(panel.user.id, 7);
});

test('群外不回：私聊/深链/旧按钮/群按钮全静默，在群照常回', async () => {
  const now = () => 1_700_000_000;
  const { env } = await makeEnv();
  const sent = [];
  const deps = { fetch: makeFetch({ memberStatus: 'left', sent }), now };
  const priv = (text) => hook({
    message: { text, from: { id: 42 }, chat: { id: 42, type: 'private' } },
  });
  // 搜索联系机器人私聊发注册/任意命令：一律不回。
  for (const text of ['/start', '/reg', '注册', '你好', '/help', '/status',
    '/download', '/panel', '/mydev', '/start panel',
    '/start dev_0123456789abcdef0123']) {
    const res = await handleRequest(priv(text), env, deps);
    assert.equal(res.status, 200);
  }
  // 私聊旧按钮 callback：不回、连 answerCallbackQuery 都不发。
  await handleRequest(hook({
    callback_query: {
      id: 'cb-out', data: 'reg',
      from: { id: 42 }, message: { chat: { id: 42, type: 'private' } },
    },
  }), env, deps);
  // 别群里点按钮（不在鸿蒙群）：群里私聊都不回。
  await handleRequest(hook({
    callback_query: {
      id: 'cb-out2', data: 'reg',
      from: { id: 42 },
      message: { chat: { id: -100999, type: 'supergroup' } },
    },
  }), env, deps);
  assert.equal(
    sent.filter((s) => s.url.endsWith('/sendMessage') ||
      s.url.endsWith('/answerCallbackQuery')).length, 0,
    '群外一条信息都不回');
  assert.equal(await env.TG_AUTH.get('regof:42'), null, '群外不发码');
  // 在群照常回：/start 发注册 ID。
  const sent2 = [];
  await handleRequest(priv('/start'), env,
    { fetch: makeFetch({ memberStatus: 'member', sent: sent2 }), now });
  assert.match(sent2.at(-1).payload.text, /注册 ID：[A-Z2-9]{10}/);
});

test('新人邀请：进鸿蒙群自动发注册邀请，防重复，别群不发', async () => {
  const now = () => 1_700_000_000;
  const { env } = await makeEnv(); // config:chat_id=-1004456248152
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now };
  const msgs = () => sent.filter((s) => s.url.endsWith('/sendMessage'));
  // chat_member 进群事件：群里 @新人 发邀请带直接注册按钮。
  await handleRequest(hook({
    chat_member: {
      chat: { id: -1004456248152, type: 'supergroup' },
      old_chat_member: { status: 'left', user: { id: 55, first_name: '小<明>' } },
      new_chat_member: { status: 'member', user: { id: 55, first_name: '小<明>' } },
    },
  }), env, deps);
  assert.equal(msgs().length, 1);
  assert.equal(msgs()[0].payload.chat_id, -1004456248152);
  assert.match(msgs()[0].payload.text, /欢迎 .*加入鸿蒙群/);
  assert.match(msgs()[0].payload.text, /tg:\/\/user\?id=55/);
  assert.match(msgs()[0].payload.text, /小&lt;明&gt;/);
  const kb = msgs()[0].payload.reply_markup.inline_keyboard.flat();
  assert.ok(kb.some((b) => b.callback_data === 'reg'));
  // 同一新人 new_chat_members 再到：防重复不刷屏。
  await handleRequest(hook({
    message: {
      chat: { id: -1004456248152, type: 'supergroup' },
      from: { id: 1 }, new_chat_members: [{ id: 55, first_name: '小明' }],
    },
  }), env, deps);
  assert.equal(msgs().length, 1);
  // 新人走 new_chat_members：发邀请；机器人账号不发。
  await handleRequest(hook({
    message: {
      chat: { id: -1004456248152, type: 'supergroup' },
      from: { id: 1 },
      new_chat_members: [
        { id: 56, first_name: '阿华' },
        { id: 57, first_name: '某机器人', is_bot: true },
      ],
    },
  }), env, deps);
  assert.equal(msgs().length, 2);
  assert.match(msgs()[1].payload.text, /tg:\/\/user\?id=56/);
  assert.doesNotMatch(msgs()[1].payload.text, /id=57/);
  // 别群进人：不发。
  await handleRequest(hook({
    message: {
      chat: { id: -100999, type: 'supergroup' },
      from: { id: 1 }, new_chat_members: [{ id: 58, first_name: '路人' }],
    },
  }), env, deps);
  assert.equal(msgs().length, 2);
  // 退群清记录，重新进群再发。
  await handleRequest(hook({
    chat_member: {
      chat: { id: -1004456248152, type: 'supergroup' },
      old_chat_member: { status: 'member', user: { id: 55 } },
      new_chat_member: { status: 'left', user: { id: 55, first_name: '小明' } },
    },
  }), env, deps);
  await handleRequest(hook({
    message: {
      chat: { id: -1004456248152, type: 'supergroup' },
      from: { id: 1 }, new_chat_members: [{ id: 55, first_name: '小明' }],
    },
  }), env, deps);
  assert.equal(msgs().length, 3);
});

test('签到保活：连签计数/积分等级/榜单，重复签到不重写不重发群', async () => {
  const { env } = await makeEnv();
  const sent = [];
  let now = 1_700_000_000; // 北京时间 2023-11-15 06:13
  const deps = { fetch: makeFetch({ sent }), now: () => now };
  const user = { id: 42, first_name: '小明' };
  const groupCards = () => sent.filter((m) =>
    String(m.payload.chat_id) === '-1004456248152' &&
    m.payload.text?.includes('今日签到'));

  // 伪造身份拒绝。
  const forged = await handleRequest(
    req('/api/checkin', { initData: 'x' }), env, deps);
  assert.equal(forged.status, 403);

  // 面板先显未签到。
  let initData = await makeInitData('test-bot-token', user, now);
  let panel = await (await handleRequest(
    req('/api/panel', { initData }), env, deps)).json();
  assert.equal(panel.checkin.signed_today, false);

  // 第一天签到：连签 1、+12 分、战绩卡发群带打开面板签到按钮。
  let res = await (await handleRequest(
    req('/api/checkin', { initData }), env, deps)).json();
  assert.equal(res.ok, true);
  assert.equal(res.checkin.already, false);
  assert.equal(res.checkin.streak, 1);
  assert.equal(res.checkin.gained, 12);
  assert.equal(res.checkin.points, 12);
  assert.equal(res.checkin.rank, 1);
  assert.equal(groupCards().length, 1);
  assert.match(groupCards()[0].payload.text, /连续签到：1 天/);
  assert.match(JSON.stringify(groupCards()[0].payload.reply_markup),
    /打开面板签到/);

  // 重复签到：already 回执，KV 零写、群卡不重发。
  let writes = 0;
  const origPut = env.TG_AUTH.put.bind(env.TG_AUTH);
  env.TG_AUTH.put = async (k, v, o) => { writes++; return origPut(k, v, o); };
  res = await (await handleRequest(
    req('/api/checkin', { initData }), env, deps)).json();
  assert.equal(res.checkin.already, true);
  assert.equal(writes, 0);
  assert.equal(groupCards().length, 1);
  env.TG_AUTH.put = origPut;

  // 第二天连签 2、积分累加；漏签 1 天（限流/故障签不了）自动
  // 补签连签不断，漏 2 天才清零重计。
  now += 24 * 3600;
  initData = await makeInitData('test-bot-token', user, now);
  res = await (await handleRequest(
    req('/api/checkin', { initData }), env, deps)).json();
  assert.equal(res.checkin.streak, 2);
  assert.equal(res.checkin.points, 12 + 14);
  assert.equal(res.checkin.total_days, 2);
  now += 2 * 24 * 3600;
  initData = await makeInitData('test-bot-token', user, now);
  res = await (await handleRequest(
    req('/api/checkin', { initData }), env, deps)).json();
  assert.equal(res.checkin.streak, 3);
  assert.equal(res.checkin.makeup, true);
  assert.equal(res.checkin.total_days, 3);
  now += 3 * 24 * 3600;
  initData = await makeInitData('test-bot-token', user, now);
  res = await (await handleRequest(
    req('/api/checkin', { initData }), env, deps)).json();
  assert.equal(res.checkin.streak, 1);
  assert.equal(res.checkin.makeup, false);
  assert.equal(res.checkin.total_days, 4);

  // 面板显已签到+榜单。
  panel = await (await handleRequest(
    req('/api/panel', { initData }), env, deps)).json();
  assert.equal(panel.checkin.signed_today, true);
  assert.equal(panel.board[0].name, '小明');
});

test('作者免签到：面板显已签exempt、签到不写记录不发群卡', async () => {
  const { env } = await makeEnv();
  const sent = [];
  const now = 1_700_000_000;
  const deps = { fetch: makeFetch({ sent }), now: () => now };
  const initData = await makeInitData('test-bot-token',
    { id: 8670231448, first_name: '作者' }, now);
  const panel = await (await handleRequest(
    req('/api/panel', { initData }), env, deps)).json();
  assert.equal(panel.checkin.signed_today, true);
  assert.equal(panel.checkin.exempt, true);
  const res = await (await handleRequest(
    req('/api/checkin', { initData }), env, deps)).json();
  assert.equal(res.checkin.exempt, true);
  assert.equal(env.TG_AUTH.map.has('checkin:8670231448'), false);
  assert.equal(sent.filter((m) =>
    m.payload.text?.includes('今日签到')).length, 0);
});

test('积分兑换保活天数：24分一天扣余额顺延到期防重复保活期内放行', async () => {
  const { env } = await makeEnv();
  const sent = [];
  let now = 1_700_000_000; // 北京时间 2023-11-15
  const deps = { fetch: makeFetch({ sent }), now: () => now };
  const user = { id: 42, first_name: '小明' };
  // 存量记录无 balance：按累计积分 100 起算可兑换。
  env.TG_AUTH.map.set('checkin:42', JSON.stringify({
    day: '2023-11-14', streak: 3, gained: 16, points: 100,
    total_days: 5, last_at: now - 86400, name: '小明',
  }));
  let initData = await makeInitData('test-bot-token', user, now);
  // 面板显余额/可兑换天数/档位。
  let panel = await (await handleRequest(
    req('/api/panel', { initData }), env, deps)).json();
  const startBalance = panel.checkin.balance;
  assert.ok(startBalance >= 100);
  assert.equal(panel.checkin.exchange.points_per_day, 24);
  assert.equal(panel.checkin.exchange.max_days,
    Math.floor(startBalance / 24));
  assert.equal(panel.checkin.signed_today, false);
  // 兑 1 天扣 24，累计积分不动，到期=今天，保活期内放行。
  let res = await (await handleRequest(req('/api/checkin-exchange',
    { initData, days: 1, request_id: 'r1' }), env, deps)).json();
  assert.equal(res.ok, true);
  assert.equal(res.exchange.cost, 24);
  assert.equal(res.exchange.balance, startBalance - 24);
  assert.equal(res.exchange.keepalive_until, '2023-11-15');
  assert.equal(res.exchange.keepalive_days_left, 1);
  assert.equal(res.checkin.signed_today, true);
  assert.equal(res.checkin.keepalive_active, true);
  assert.equal(res.checkin.points, panel.checkin.points);
  // 同 request_id 重放不重复扣分不顺延。
  res = await (await handleRequest(req('/api/checkin-exchange',
    { initData, days: 1, request_id: 'r1' }), env, deps)).json();
  assert.equal(res.exchange.already, true);
  assert.equal(res.exchange.balance, startBalance - 24);
  assert.equal(res.exchange.keepalive_until, '2023-11-15');
  // 再兑 1 天从到期日顺延到明天。
  res = await (await handleRequest(req('/api/checkin-exchange',
    { initData, days: 1, request_id: 'r2' }), env, deps)).json();
  assert.equal(res.exchange.balance, startBalance - 48);
  assert.equal(res.exchange.keepalive_until, '2023-11-16');
  assert.equal(res.exchange.keepalive_days_left, 2);
  // 余额不足兑 7 天拒，不扣分。
  res = await (await handleRequest(req('/api/checkin-exchange',
    { initData, days: 7, request_id: 'r3' }), env, deps)).json();
  assert.equal(res.ok, false);
  assert.equal(res.reason, 'insufficient_points');
  assert.equal(res.balance, startBalance - 48);
  // 非档位天数拒。
  res = await (await handleRequest(req('/api/checkin-exchange',
    { initData, days: 2, request_id: 'r4' }), env, deps)).json();
  assert.equal(res.reason, 'bad_days');
  // 次日没签到，保活覆盖期内面板仍显已签放行；签到加分进余额
  // 且不丢保活到期/流水。
  now += 24 * 3600;
  initData = await makeInitData('test-bot-token', user, now);
  panel = await (await handleRequest(
    req('/api/panel', { initData }), env, deps)).json();
  assert.equal(panel.checkin.signed_today, true);
  assert.equal(panel.checkin.keepalive_days_left, 1);
  res = await (await handleRequest(
    req('/api/checkin', { initData }), env, deps)).json();
  assert.equal(res.checkin.balance, startBalance - 48 + res.checkin.gained);
  assert.equal(res.checkin.keepalive_until, '2023-11-16');
  const rec = JSON.parse(env.TG_AUTH.map.get('checkin:42'));
  assert.equal(rec.exchanges.length, 2);
  // 作者兑换回 exempt 不写记录不扣分。
  const authorData = await makeInitData('test-bot-token',
    { id: 8670231448, first_name: '作者' }, now);
  res = await (await handleRequest(req('/api/checkin-exchange',
    { initData: authorData, days: 30, request_id: 'a1' }),
    env, deps)).json();
  assert.equal(res.ok, true);
  assert.equal(res.exchange.exempt, true);
  assert.equal(env.TG_AUTH.map.has('checkin:8670231448'), false);
});

test('签到保活 ID：未绑定注册 ID 续满 24 小时，过期不复活，退群不签', async () => {
  const { env } = await makeEnv();
  const sent = [];
  const now = 1_700_000_000;
  const deps = { fetch: makeFetch({ sent }), now: () => now };
  // 手里有快过期的注册 ID（剩 1 小时）。
  env.TG_AUTH.map.set('reg:ABCD234567',
    JSON.stringify({ tg_id: 42, exp: now + 3600 }));
  env.TG_AUTH.map.set('regof:42', 'ABCD234567');
  const initData = await makeInitData('test-bot-token',
    { id: 42, first_name: '小明' }, now);
  const res = await (await handleRequest(
    req('/api/checkin', { initData }), env, deps)).json();
  assert.equal(res.checkin.keepalive, 'reg_extended');
  const rec = JSON.parse(env.TG_AUTH.map.get('reg:ABCD234567'));
  assert.equal(rec.exp, now + 24 * 3600);

  // 已过期 ID 签到不复活。
  const { env: env2 } = await makeEnv();
  env2.TG_AUTH.map.set('reg:ABCD234567',
    JSON.stringify({ tg_id: 42, exp: now - 60 }));
  env2.TG_AUTH.map.set('regof:42', 'ABCD234567');
  const res2 = await (await handleRequest(
    req('/api/checkin', { initData }), env2, deps)).json();
  assert.equal(res2.checkin.keepalive, 'none');
  assert.equal(JSON.parse(env2.TG_AUTH.map.get('reg:ABCD234567')).exp,
    now - 60);

  // 不在群：签到拒绝且零写（退群照常锁，不保活）。
  const { env: env3 } = await makeEnv();
  const deps3 = { fetch: makeFetch({ memberStatus: 'left', sent: [] }),
    now: () => now };
  const res3 = await (await handleRequest(
    req('/api/checkin', { initData }), env3, deps3)).json();
  assert.equal(res3.ok, false);
  assert.equal(res3.reason, 'not_member');
  assert.equal(env3.TG_AUTH.map.has('checkin:42'), false);
});

test('check 回执带今日签到状态；群里点直接签到发战绩卡', async () => {
  const { env } = await makeEnv();
  const sent = [];
  const now = 1_700_000_000;
  const deps = { fetch: makeFetch({ sent }), now: () => now };
  const device = 'device-1234567890abcdef';
  env.TG_AUTH.map.set(`device:${device}`, JSON.stringify(
    { tg_id: 42, bound_at: now - 3600, last_seen: now - 3600 }));
  env.TG_AUTH.map.set('tg:42', JSON.stringify(
    { device_id: device, bound_at: now - 3600, last_seen: now - 3600 }));

  // 免签到：已绑定未真签，/check 回执恒放行不盖门。
  let check = await (await handleRequest(
    req('/check', { device_id: device }), env, deps)).json();
  assert.equal(check.in_group, true);
  assert.equal(check.checkin.signed_today, true);
  assert.equal(check.checkin.checkin_required, false);
  assert.equal(check.checkin.actually_signed_today, false);

  // 群里点「直接签到」按钮：战绩卡发群 + 私聊回执。
  await handleRequest(hook({
    callback_query: {
      id: 'cb1', data: 'checkin',
      from: { id: 42, first_name: '小明' },
      message: { chat: { id: -1004456248152, type: 'supergroup' } },
    },
  }), env, deps);
  const cards = sent.filter((m) =>
    String(m.payload.chat_id) === '-1004456248152' &&
    m.payload.text?.includes('今日签到'));
  assert.equal(cards.length, 1);
  assert.ok(sent.some((m) => String(m.payload.chat_id) === '42' &&
    m.payload.text?.includes('签到成功')));

  // 签完 /check 带 signed_today=true，壳自动放行。
  check = await (await handleRequest(
    req('/check', { device_id: device }), env, deps)).json();
  assert.equal(check.checkin.signed_today, true);
  assert.equal(check.checkin.streak, 1);

  // 面板页带签到卡。
  const html = await (await handleRequest(get('/panel'), env, deps)).text();
  assert.match(html, /每日签到保活/);
  assert.match(html, /今日签到/);
});

test('绑定状态对账：半写 device 在 tg 缺失，面板显已绑定并自愈', async () => {
  const { env } = await makeEnv();
  const now = 1_700_000_000;
  const deps = { fetch: makeFetch({ sent: [] }), now: () => now };
  const device = 'device-1234567890abcdef';
  // 半写：device: 写成、tg: 没写成，壳凭凭证已进软件，
  // 面板旧口径只读 tg: 显「还没绑定」与实际放行不一致。
  env.TG_AUTH.map.set(`device:${device}`, JSON.stringify({
    tg_id: 42, bound_at: now - 86400, last_seen: now - 3600,
    device_name: 'HUAWEI SGT-AL10',
  }));
  const initData = await makeInitData('test-bot-token',
    { id: 42, first_name: '小明' }, now);
  const panel = await (await handleRequest(
    req('/api/panel', { initData, device_id: device }), env, deps)).json();
  assert.equal(panel.bound, true);
  assert.equal(panel.bound_source, 'device');
  assert.equal(panel.device.name, 'HUAWEI SGT-AL10');
  assert.equal(panel.device.bound_at, now - 86400);
  assert.equal(panel.auto_reg, null); // 已绑定不发新码顶掉旧绑定。
  // tg: 已补齐自愈，下次直读即已绑定。
  assert.ok(env.TG_AUTH.map.has('tg:42'));
  // 真未绑定才显未绑定（无 device 记录）。
  const { env: env2 } = await makeEnv();
  const panel2 = await (await handleRequest(
    req('/api/panel', { initData }), env2, deps)).json();
  assert.equal(panel2.bound, false);
  assert.equal(panel2.bound_source, null);
});

test('面板改版：四页签+个人中心要素，访问计数每人每天只记一次', async () => {
  const { env } = await makeEnv();
  const now = 1_700_000_000;
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => now };
  const html = await (await handleRequest(get('/panel'), env, deps)).text();
  for (const t of ['订阅中心', '观看排行', '软件下载', '个人中心',
    '鸿蒙视界 · 鉴权助手', '交流群', '本系统首次开户', '今日已有',
    '每日签到保活']) {
    assert.ok(html.includes(t), t);
  }
  assert.ok(!html.includes('蝴蝶'));
  const initData = await makeInitData('test-bot-token',
    { id: 42, first_name: '小明' }, now);
  const p1 = await (await handleRequest(
    req('/api/panel', { initData }), env, deps)).json();
  assert.equal(p1.profile.visits_today, 1);
  assert.equal(p1.profile.visits_total, 1);
  assert.equal(p1.profile.first_at, now);
  // 同人同日重复打开：计数不涨、零新增写（visits/profile 已落盘）。
  const p2 = await (await handleRequest(
    req('/api/panel', { initData }), env, deps)).json();
  assert.equal(p2.profile.visits_today, 1);
  assert.equal(p2.profile.visits_total, 1);
  // 另一人打开：今日/累计各 +1。
  const initData2 = await makeInitData('test-bot-token',
    { id: 43, first_name: '小红' }, now);
  const p3 = await (await handleRequest(
    req('/api/panel', { initData: initData2 }), env, deps)).json();
  assert.equal(p3.profile.visits_today, 2);
  assert.equal(p3.profile.visits_total, 2);
});

test('群里呼唤：鸿蒙群 /menu@机器人 回菜单，别群/@别机器人/普通消息不回', async () => {
  const { env } = await makeEnv();
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => 1_700_000_000 };
  const group = { id: -1004456248152, type: 'supergroup' };
  await handleRequest(hook({ message: {
    text: '/menu@minsaav_bot', from: { id: 42 }, chat: group,
  } }), env, deps);
  assert.equal(sent.length, 1);
  assert.equal(String(sent[0].payload.chat_id), '-1004456248152');
  assert.match(sent[0].payload.text, /鸿蒙群菜单/);
  const btns = JSON.stringify(sent[0].payload.reply_markup);
  assert.match(btns, /打开面板/);
  assert.match(btns, /直接注册/);
  assert.match(btns, /签到保活/);
  assert.ok(!btns.includes('web_app')); // 群里不许 web_app 按钮。
  // 裸 /menu、菜单二字也回。
  await handleRequest(hook({ message: {
    text: '/menu', from: { id: 42 }, chat: group,
  } }), env, deps);
  await handleRequest(hook({ message: {
    text: '菜单', from: { id: 42 }, chat: group,
  } }), env, deps);
  assert.equal(sent.length, 3);
  // 普通群聊不插话、@别的机器人不抢、别群命令不回（群外不回）。
  await handleRequest(hook({ message: {
    text: '大家好', from: { id: 42 }, chat: group,
  } }), env, deps);
  await handleRequest(hook({ message: {
    text: '/menu@other_bot', from: { id: 42 }, chat: group,
  } }), env, deps);
  await handleRequest(hook({ message: {
    text: '/menu@minsaav_bot', from: { id: 42 },
    chat: { id: -1009999999999, type: 'supergroup' },
  } }), env, deps);
  assert.equal(sent.length, 3);
  // 群里 /checkin 走签到（战绩卡发群+私聊回执）。
  await handleRequest(hook({ message: {
    text: '/checkin@minsaav_bot', from: { id: 42, first_name: '小明' },
    chat: group,
  } }), env, deps);
  assert.ok(sent.some((m) => /今日签到/.test(m.payload.text)));
  // 私聊 /menu 回菜单。
  const before = sent.length;
  await handleRequest(hook({ message: {
    text: '/menu', from: { id: 42 }, chat: { id: 42, type: 'private' },
  } }), env, deps);
  assert.ok(sent.length > before);
  assert.match(sent.at(-1).payload.text, /鸿蒙群菜单/);
});

test('发新版群通知：新 tag 发一次防重复，只引导面板不带下载直链', async () => {
  const { env } = await makeEnv();
  const now = 1_700_000_000;
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => now };
  const initData = await makeInitData('test-bot-token',
    { id: 42, first_name: '小明' }, now);
  await handleRequest(req('/api/panel', { initData }), env, deps);
  const notices = () => sent.filter(
    (m) => /新版本 v2026\.12\.96/.test(m.payload.text || ''));
  assert.equal(notices().length, 1);
  assert.equal(String(notices()[0].payload.chat_id), '-1004456248152');
  assert.match(notices()[0].payload.text, /打开面板/);
  assert.match(notices()[0].payload.text, /群里不发安装包和下载链接/);
  assert.match(JSON.stringify(notices()[0].payload.reply_markup),
    /打开面板/);
  assert.ok(!JSON.stringify(notices()[0].payload)
    .includes('releases/download'));
  // 同一版再打开面板//check 不重复发。
  await handleRequest(req('/api/panel', { initData }), env, deps);
  env.TG_AUTH.map.set('device:device-1234567890abcdef', JSON.stringify({
    tg_id: 42, bound_at: now, last_seen: now, device_name: 'X',
  }));
  env.TG_AUTH.map.set('tg:42', JSON.stringify({
    device_id: 'device-1234567890abcdef', bound_at: now,
    last_seen: now, device_name: 'X',
  }));
  const chk = await (await handleRequest(req('/check', {
    device_id: 'device-1234567890abcdef',
  }), env, deps)).json();
  assert.equal(chk.latest.tag, 'v2026.12.96');
  // 壳更新摘要不带链接，壳只显打开面板入口。
  assert.equal(chk.latest.apk_url, undefined);
  assert.equal(chk.latest.page_url, undefined);
  assert.equal(notices().length, 1);
  // 已发出的 /dl/pkg 下载令牌一律失效（链接路撤销）。
  const dl = await handleRequest(
    new Request('https://auth.example/dl/pkg?t=whatever'), env, deps);
  assert.equal(dl.status, 410);
  assert.equal((await dl.json()).reason, 'dl_link_revoked');
});

test('段德收反馈：私聊/群里/面板收存+回执+管理员清单+限流+群外不收', async () => {
  const { env } = await makeEnv();
  const now = 1_700_000_000;
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => now };
  const priv = { id: 42, type: 'private' };
  const group = { id: -1004456248152, type: 'supergroup' };
  const user = { id: 42, first_name: '小明', username: 'xiaoming' };
  // 私聊 /feedback 带版本：收存+回执+私发管理员。
  await handleRequest(hook({ message: {
    text: '/feedback 直播页黄按钮字体看不见，12.121', from: user, chat: priv,
  } }), env, deps);
  assert.ok(sent.some((m) => /反馈收到了/.test(m.payload.text)));
  assert.ok(sent.some((m) => String(m.payload.chat_id) === '8670231448' &&
    /新反馈/.test(m.payload.text) && /12\.121/.test(m.payload.text)));
  let log = JSON.parse(env.TG_AUTH.map.get('feedback:log')).items;
  assert.equal(log.length, 1);
  assert.equal(log[0].version, '12.121');
  assert.equal(log[0].source, 'bot');
  // 空 /feedback → 提示 + pending，下一条截图按反馈收。
  await handleRequest(hook({ message: {
    text: '/feedback', from: user, chat: priv,
  } }), env, deps);
  assert.ok(sent.some((m) => /把问题发给我/.test(m.payload.text)));
  await handleRequest(hook({ message: {
    caption: '面板页签点不动', photo: [{ file_id: 'small' }, { file_id: 'big' }],
    from: user, chat: priv,
  } }), env, deps);
  log = JSON.parse(env.TG_AUTH.map.get('feedback:log')).items;
  assert.equal(log.length, 2);
  assert.equal(log[1].photo_file_id, 'big');
  // 群里反馈关键词收存回执。
  await handleRequest(hook({ message: {
    text: '反馈：签到后软件还提示没签到', from: user, chat: group,
  } }), env, deps);
  log = JSON.parse(env.TG_AUTH.map.get('feedback:log')).items;
  assert.equal(log.length, 3);
  assert.equal(log[2].source, 'group');
  // 面板个人中心反馈。
  const initData = await makeInitData('test-bot-token', user, now);
  const fb = await (await handleRequest(req('/api/feedback',
    { initData, text: '一键安装按钮太大', version: '12.122' }), env, deps)).json();
  assert.equal(fb.ok, true);
  log = JSON.parse(env.TG_AUTH.map.get('feedback:log')).items;
  assert.equal(log.length, 4);
  assert.equal(log[3].source, 'panel');
  // 同人同内容短时重复提交（面板连点/重试）：只收一条、
  // 管理员只私发一次、不占每日条数（实报同一条私发 3 遍）。
  const adminBefore = sent.filter((m) =>
    String(m.payload.chat_id) === '8670231448').length;
  for (let i = 0; i < 2; i++) {
    const dup = await (await handleRequest(req('/api/feedback',
      { initData, text: '一键安装按钮太大', version: '12.122' }),
      env, deps)).json();
    assert.equal(dup.ok, true);
  }
  log = JSON.parse(env.TG_AUTH.map.get('feedback:log')).items;
  assert.equal(log.length, 4);
  assert.equal(sent.filter((m) =>
    String(m.payload.chat_id) === '8670231448').length, adminBefore);
  // 每天限 5 条：第 5 条收、第 6 条限流不落。
  await handleRequest(hook({ message: {
    text: '/feedback 第五条', from: user, chat: priv,
  } }), env, deps);
  await handleRequest(hook({ message: {
    text: '/feedback 第六条', from: user, chat: priv,
  } }), env, deps);
  log = JSON.parse(env.TG_AUTH.map.get('feedback:log')).items;
  assert.equal(log.length, 5);
  assert.ok(sent.some((m) => /已达 5 条上限/.test(m.payload.text)));
  // 管理员 /bugs 拉清单；非管理员不给。
  const before = sent.length;
  await handleRequest(hook({ message: {
    text: '/bugs', from: user, chat: priv,
  } }), env, deps);
  assert.equal(sent.length, before);
  await handleRequest(hook({ message: {
    text: '/bugs 10', from: { id: 8670231448 },
    chat: { id: 8670231448, type: 'private' },
  } }), env, deps);
  const list = sent.at(-1).payload.text;
  assert.match(list, /反馈清单（共 5 条/);
  assert.match(list, /@xiaoming \(TG 42\)/);
  assert.match(list, /截图 file_id: big/);
  // 群外成员反馈不收不回。
  const out = [];
  const depsOut = { fetch: makeFetch({ memberStatus: 'left', sent: out }),
    now: () => now };
  await handleRequest(hook({ message: {
    text: '/feedback 群外的问题', from: { id: 99 },
    chat: { id: 99, type: 'private' },
  } }), env, depsOut);
  assert.equal(out.filter((m) => /反馈收到了/.test(m.payload.text || '')).length, 0);
  log = JSON.parse(env.TG_AUTH.map.get('feedback:log')).items;
  assert.equal(log.length, 5);
  // 面板个人中心有反馈入口。
  const html = await (await handleRequest(get('/panel'), env, deps)).text();
  assert.match(html, /反馈问题/);
  assert.match(html, /doFeedback/);
});

test('群反馈收集后删原消息：/feedback/反馈关键词/截图删，私聊不删，删失败不重试', async () => {
  const { env } = await makeEnv();
  const now = 1_700_000_000;
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => now };
  const group = { id: -1004456248152, type: 'supergroup' };
  const priv = { id: 42, type: 'private' };
  const user = { id: 42, first_name: '小明', username: 'xiaoming' };
  const deletes = () => sent.filter((m) => m.url.endsWith('/deleteMessage'));
  // 群里 /feedback：收录后删原消息，回执照常。
  await handleRequest(hook({ message: {
    message_id: 501, text: '/feedback 直播没源，12.124',
    from: user, chat: group,
  } }), env, deps);
  assert.equal(deletes().length, 1);
  assert.equal(deletes()[0].payload.chat_id, group.id);
  assert.equal(deletes()[0].payload.message_id, 501);
  assert.ok(sent.some((m) => /反馈收到了/.test(m.payload.text || '')));
  // 群里「反馈：」关键词同样删。
  await handleRequest(hook({ message: {
    message_id: 502, text: '反馈：面板打不开', from: user, chat: group,
  } }), env, deps);
  assert.equal(deletes().length, 2);
  assert.equal(deletes()[1].payload.message_id, 502);
  // 群里截图 + caption 反馈同样收+删。
  await handleRequest(hook({ message: {
    message_id: 503, caption: '反馈：按钮字体看不见',
    photo: [{ file_id: 'shot' }], from: user, chat: group,
  } }), env, deps);
  assert.equal(deletes().length, 3);
  assert.equal(deletes()[2].payload.message_id, 503);
  let log = JSON.parse(env.TG_AUTH.map.get('feedback:log')).items;
  assert.equal(log.length, 3);
  assert.equal(log[2].photo_file_id, 'shot');
  // 私聊反馈不删用户消息。
  await handleRequest(hook({ message: {
    message_id: 601, text: '/feedback 私聊的问题', from: user, chat: priv,
  } }), env, deps);
  assert.equal(deletes().length, 3);
  // 删失败（deleteMessage 抛错）：不重试、不报错，回执照常、反馈已落账。
  const failSent = [];
  const baseFetch = makeFetch({ sent: failSent });
  const failFetch = async (url, init) => {
    if (url.endsWith('/deleteMessage')) {
      failSent.push({ url, payload: JSON.parse(init.body) });
      throw new Error('no admin rights');
    }
    return baseFetch(url, init);
  };
  await handleRequest(hook({ message: {
    message_id: 504, text: '/feedback 删不掉也别刷屏', from: user, chat: group,
  } }), env, { fetch: failFetch, now: () => now });
  assert.equal(failSent.filter((m) =>
    m.url.endsWith('/deleteMessage')).length, 1);
  assert.ok(failSent.some((m) => /反馈收到了/.test(m.payload.text || '')));
  log = JSON.parse(env.TG_AUTH.map.get('feedback:log')).items;
  assert.equal(log.length, 5);
  // 没收录不删：已达每日上限的群反馈原消息留着（用户还能改发）。
  await handleRequest(hook({ message: {
    message_id: 505, text: '/feedback 第六条超限', from: user, chat: group,
  } }), env, deps);
  assert.equal(deletes().length, 3);
  assert.ok(sent.some((m) => /已达 5 条上限/.test(m.payload.text || '')));
});

test('签到卡 60 秒自动消失：waitUntil 延时删 + 队列落盘', async () => {
  const { env } = await makeEnv();
  const sent = [];
  let now = 1_700_000_000;
  let nextId = 700;
  const fetchImpl = async (url, init = {}) => {
    const payload = JSON.parse(init.body);
    sent.push({ url, payload });
    if (url.endsWith('/getChatMember')) {
      return { json: async () => ({ ok: true, result: { status: 'member' } }) };
    }
    if (url.endsWith('/sendMessage')) {
      return { json: async () => ({ ok: true, result: {
        message_id: ++nextId, chat: { id: payload.chat_id } } }) };
    }
    return { json: async () => ({ ok: true, result: true }) };
  };
  const bg = [];
  const delays = [];
  let releaseDelay;
  const deps = { fetch: fetchImpl, now: () => now,
    waitUntil: (p) => bg.push(p),
    delay: (ms) => { delays.push(ms);
      return new Promise((resolve) => { releaseDelay = resolve; }); } };
  const initData = await makeInitData('test-bot-token',
    { id: 42, first_name: '小明' }, now);
  const res = await (await handleRequest(
    req('/api/checkin', { initData }), env, deps)).json();
  assert.equal(res.checkin.group_sent, true);
  assert.equal(res.checkin.group_delete_at, 1_700_000_000 + 60);
  // 发卡即落待删队列（函数回收也不丢），只装签到卡一条。
  const queue = JSON.parse(env.TG_AUTH.map.get('checkin:pending_delete'));
  assert.equal(queue.length, 1);
  assert.equal(queue[0].message_id, 701);
  assert.equal(String(queue[0].chat_id), '-1004456248152');
  assert.equal(queue[0].delete_at, 1_700_000_060);
  // waitUntil 延时 60 秒后删卡、清队列。
  assert.equal(bg.length, 1);
  now += 60;
  releaseDelay();
  await bg[0];
  assert.deepEqual(delays, [60_000]);
  const deletes = sent.filter((m) => m.url.endsWith('/deleteMessage'));
  assert.equal(deletes.length, 1);
  assert.equal(deletes[0].payload.message_id, 701);
  assert.equal(String(deletes[0].payload.chat_id), '-1004456248152');
  assert.equal(env.TG_AUTH.map.has('checkin:pending_delete'), false);
});

test('签到卡自动消失兜底：无 waitUntil 靠后续请求顺带清，删失败不重试', async () => {
  const { env } = await makeEnv();
  const sent = [];
  let now = 1_700_000_000;
  const fetchImpl = async (url, init = {}) => {
    const payload = JSON.parse(init.body);
    sent.push({ url, payload });
    if (url.endsWith('/getChatMember')) {
      return { json: async () => ({ ok: true, result: { status: 'member' } }) };
    }
    if (url.endsWith('/sendMessage')) {
      return { json: async () => ({ ok: true, result: {
        message_id: 888, chat: { id: payload.chat_id } } }) };
    }
    if (url.endsWith('/deleteMessage')) {
      // 删失败（已被手动删等）：出队不重试、不刷屏。
      return { json: async () => ({ ok: false,
        description: 'message to delete not found' }) };
    }
    return { json: async () => ({ ok: true, result: true }) };
  };
  const deps = { fetch: fetchImpl, now: () => now };
  const initData = await makeInitData('test-bot-token',
    { id: 42, first_name: '小明' }, now);
  await handleRequest(req('/api/checkin', { initData }), env, deps);
  assert.equal(JSON.parse(
    env.TG_AUTH.map.get('checkin:pending_delete')).length, 1);
  // 60 秒内后续请求不删（还没到点）。
  now += 30;
  await handleRequest(get('/api/ping'), env, deps);
  assert.equal(sent.filter((m) => m.url.endsWith('/deleteMessage')).length, 0);
  // 过 60 秒后任意请求顺带清：删一次、失败也出队。
  now += 31;
  await handleRequest(get('/api/ping'), env, deps);
  assert.equal(sent.filter((m) => m.url.endsWith('/deleteMessage')).length, 1);
  assert.equal(env.TG_AUTH.map.has('checkin:pending_delete'), false);
  now += 3600;
  await handleRequest(get('/api/ping'), env, deps);
  assert.equal(sent.filter((m) => m.url.endsWith('/deleteMessage')).length, 1);
});

test('面板全量对齐：接口状态/测速/大厅占位/任务答题徽章邀请要素', async () => {
  const { env } = await makeEnv();
  const html = await (await handleRequest(get('/panel'), env, {})).text();
  for (const s of ['接口状态', '线路测速', '开始测速', '推荐软件',
    '搜索女优', '观看排行', '作品榜', '女优榜', 'watch-player', '重要声明', '今日任务', '每日答题', '买补签卡', '成就徽章墙',
    '我的关注', '新站上架提醒', '邀请好友', '添加到桌面', '玫瑰瓷',
    '鸿蒙小猫', '全完成额外 +20']) {
    assert.ok(html.includes(s), s);
  }
  // 内联脚本仍可解析（防模板字面量断行回归）。
  const scripts = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)]
    .map((m) => m[1]);
  for (const s of scripts) assert.doesNotThrow(() => new Function(s));
});

test('面板数据：探活四线/等级进度/任务/答题/徽章/邀请链接', async () => {
  const { env } = await makeEnv();
  const now = 1_700_000_000;
  const deps = { fetch: makeFetch(), now: () => now };
  const initData = await makeInitData('test-bot-token',
    { id: 42, first_name: '测' }, now);
  const d = await (await handleRequest(
    req('/api/panel', { initData }), env, deps)).json();
  assert.equal(d.ok, true);
  assert.equal(d.lines.lines.length, 4);
  assert.ok(d.lines.lines.every((l) => 'availability' in l));
  assert.equal(d.sites_pending, true);
  assert.equal(d.level.points, 0);
  assert.equal(d.tasks.tasks.length, 2);
  assert.ok(!d.tasks.tasks.some((t) => t.key === 'fetch'), '取源任务已删');
  assert.ok(!d.tasks.tasks.some((t) => t.key === 'signin'), '签到任务已删');
  assert.equal(d.quiz.questions.length, 3);
  assert.equal(d.quiz.answered, false);
  assert.equal(d.badges.length, 9);
  assert.match(d.invite.link, /start=inv_/);
  assert.equal(d.stats.join_days, 1);
});

test('今日任务+答题：积分真实落账、重复不重奖、全完成额外+20', async () => {
  const { env } = await makeEnv();
  const now = 1_700_000_000;
  const deps = { fetch: makeFetch(), now: () => now };
  const initData = await makeInitData('test-bot-token',
    { id: 42, first_name: '测' }, now);
  const act = async (body) => (await handleRequest(
    req('/api/task', { initData, ...body }), env, deps)).json();
  // 签到任务已删，旧客户端领签到任务拒；签到保活本身不动。
  assert.equal((await act({ action: 'task', key: 'signin' })).reason,
    'bad_action');
  await handleRequest(req('/api/checkin', { initData }), env, deps);
  let r = await act({ action: 'task', key: 'hall' });
  assert.equal(r.gained, 5);
  assert.equal((await act({ action: 'task', key: 'fetch' })).reason,
    'bad_action', '取源已删旧客户端拒');
  // 答题全对：3*5 + 任务 5 + 全完成 20。
  // 题目答案不外泄（面板数据无 right），断言结算区间。
  const q = await (await handleRequest(req('/api/quiz',
    { initData, answers: [0, 0, 0] }), env, deps)).json();
  assert.equal(q.ok, true);
  assert.ok(q.gained >= 5 + 20, '答题任务+全完成结算');
  assert.equal(q.tasks.all_claimed, true);
  const again = await (await handleRequest(req('/api/quiz',
    { initData, answers: [1, 1, 1] }), env, deps)).json();
  assert.equal(again.already, true, '当天答过不重答不重奖');
});

test('补签卡：100 分买、漏签一天补上连签不断、积分不够拒', async () => {
  const { env } = await makeEnv();
  let now = 1_700_000_000;
  const deps = { fetch: makeFetch(), now: () => now };
  const initData = await makeInitData('test-bot-token',
    { id: 42, first_name: '测' }, now);
  const act = async (body, id = initData) => (await handleRequest(
    req('/api/task', { initData: id, ...body }), env, deps)).json();
  assert.equal((await act({ action: 'buy_makeup' })).reason, 'points_low');
  // 预置积分与两天前签到记录。
  const day = new Date((now + 8 * 3600) * 1000).toISOString().slice(0, 10);
  const prev2 = new Date(Date.parse(day + 'T00:00:00Z') - 2 * 86400000)
    .toISOString().slice(0, 10);
  env.TG_AUTH.map.set('checkin:42', JSON.stringify({
    day: prev2, streak: 5, points: 150, total_days: 5, name: '测' }));
  let r = await act({ action: 'buy_makeup' });
  assert.equal(r.gained, -100);
  assert.equal(r.makeup_cards, 1);
  r = await act({ action: 'use_makeup' });
  assert.equal(r.makeup_cards, 0);
  const rec = JSON.parse(env.TG_AUTH.map.get('checkin:42'));
  assert.equal(rec.total_days, 6);
  assert.equal(rec.streak, 5, '补签保连签');
  // 今天签到连签接着算 6。
  const ck = await (await handleRequest(
    req('/api/checkin', { initData }), env, deps)).json();
  assert.equal(ck.checkin.streak, 6);
  void now;
});

test('邀请好友：好友进群开户双方各+50，只奖一次', async () => {
  const { env } = await makeEnv();
  const now = 1_700_000_000;
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => now };
  const inviterData = await makeInitData('test-bot-token',
    { id: 7, first_name: '邀' }, now);
  const d0 = await (await handleRequest(
    req('/api/panel', { initData: inviterData }), env, deps)).json();
  const code = d0.invite.code;
  const friendData = await makeInitData('test-bot-token',
    { id: 42, first_name: '友' }, now);
  const d1 = await (await handleRequest(req('/api/panel',
    { initData: friendData, invite: code }), env, deps)).json();
  assert.equal(d1.ok, true);
  assert.ok(d1.level.points >= 50, '好友得 50');
  const d2 = await (await handleRequest(
    req('/api/panel', { initData: inviterData }), env, deps)).json();
  assert.equal(d2.invite.count, 1);
  assert.equal(d2.invite.points, 50);
  // 重开面板不重复奖。
  const before = d2.level.points;
  const d3 = await (await handleRequest(req('/api/panel',
    { initData: friendData, invite: code }), env, deps)).json();
  const d4 = await (await handleRequest(
    req('/api/panel', { initData: inviterData }), env, deps)).json();
  assert.equal(d4.level.points, before);
  void d3;
});

test('关注/提醒/桌面/主题：落账且桌面奖励只领一次', async () => {
  const { env } = await makeEnv();
  const now = 1_700_000_000;
  const deps = { fetch: makeFetch(), now: () => now };
  const initData = await makeInitData('test-bot-token',
    { id: 42, first_name: '测' }, now);
  const act = async (body) => (await handleRequest(
    req('/api/task', { initData, ...body }), env, deps)).json();
  let r = await act({ action: 'follow', site: '影视区' });
  assert.deepEqual(r.follow, ['影视区']);
  r = await act({ action: 'follow', site: '影视区' });
  assert.deepEqual(r.follow, []);
  r = await act({ action: 'notify_new', on: true });
  assert.equal(r.notify_new, true);
  r = await act({ action: 'desktop' });
  assert.equal(r.gained, 20);
  r = await act({ action: 'desktop' });
  assert.equal(r.gained, 0);
  r = await act({ action: 'theme', theme: 'blue' });
  assert.equal(r.theme, 'blue');
  assert.equal((await act({ action: 'theme', theme: 'pink' })).reason,
    'bad_action');
  // 群外动作不收。
  const outDeps = { fetch: makeFetch({ memberStatus: 'left' }),
    now: () => now };
  const out = await (await handleRequest(req('/api/task',
    { initData, action: 'desktop' }), env, outDeps)).json();
  assert.equal(out.reason, 'not_member');
});

test('反馈只读口：管理员 initData/令牌头可读，非管理员/伪造拒，since 增量', async () => {
  const { env } = await makeEnv();
  const now = 1_700_000_000;
  const deps = { fetch: makeFetch(), now: () => now };
  env.TG_AUTH.map.set('feedback:log', JSON.stringify({ items: [
    { id: '1', tg_id: '42', text: '旧问题', at: now - 100 },
    { id: '2', tg_id: '43', text: '新问题', at: now - 10 },
  ] }));
  const admin = await makeInitData('test-bot-token',
    { id: 8670231448, first_name: '管' }, now);
  let r = await (await handleRequest(
    req('/api/feedback-list', { initData: admin }), env, deps)).json();
  assert.equal(r.ok, true);
  assert.equal(r.total, 2);
  assert.equal(r.items[0].text, '新问题');
  r = await (await handleRequest(req('/api/feedback-list',
    { initData: admin, since: now - 50 }), env, deps)).json();
  assert.equal(r.items.length, 1);
  const other = await makeInitData('test-bot-token',
    { id: 42, first_name: '测' }, now);
  const denied = await handleRequest(
    req('/api/feedback-list', { initData: other }), env, deps);
  assert.equal(denied.status, 403);
  const forged = await handleRequest(
    req('/api/feedback-list', { initData: 'x' }), env, deps);
  assert.equal(forged.status, 403);
  env.FEEDBACK_ADMIN_TOKEN = 'collect-secret';
  r = await (await handleRequest(req('/api/feedback-list', { limit: 1 },
    { 'x-feedback-admin-token': 'collect-secret' }), env, deps)).json();
  assert.equal(r.items.length, 1);
  const badToken = await handleRequest(req('/api/feedback-list', {},
    { 'x-feedback-admin-token': 'wrong' }), env, deps);
  assert.equal(badToken.status, 403);
});

test('双机器人底部按键：签到/注册等按键同路，pending 不吞按键，群外不回', async () => {
  const now = () => 1_700_000_000;
  const { env } = await makeEnv();
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now };
  const priv = (text, id = 42) => hook({
    message: { text, from: { id, first_name: '小明' },
      chat: { id, type: 'private' } },
  });
  const lastText = () => sent.filter((s) => s.url.endsWith('/sendMessage'))
    .at(-1).payload.text;

  // /menu 私聊带底部按键键盘：签到/注册/反馈/下载/面板/状态/说明。
  await handleRequest(priv('/menu'), env, deps);
  const markup = sent.at(-1).payload.reply_markup;
  assert.equal(markup.resize_keyboard, true);
  assert.equal(markup.is_persistent, true);
  const keys = markup.keyboard.flat();
  for (const t of ['📅 每日签到', '📝 注册', '🐞 反馈问题',
    '📦 软件下载', '🏠 打开面板', '📊 鉴权状态', '📖 使用说明']) {
    assert.ok(keys.some((b) => b.text === t), `缺按键 ${t}`);
  }
  assert.ok(keys.some((b) => b.text === '🏠 打开面板' &&
    b.web_app?.url.endsWith('/panel')), '打开面板是 web_app 按键');

  // 点按键文字走对应命令同路。
  await handleRequest(priv('📅 每日签到'), env, deps);
  assert.match(lastText(), /签到成功/);
  await handleRequest(priv('📝 注册'), env, deps);
  assert.match(lastText(), /注册 ID：[A-Z2-9]{10}/);
  await handleRequest(priv('📦 软件下载'), env, deps);
  assert.match(lastText(), /最新版 v2026\.12\.96/);
  await handleRequest(priv('📊 鉴权状态'), env, deps);
  assert.match(lastText(), /鸿蒙群状态：在鸿蒙群内/);
  await handleRequest(priv('🏠 打开面板'), env, deps);
  assert.match(lastText(), /打开面板/);

  // 反馈 pending 期间点按键是操作，不被当反馈内容收走。
  await handleRequest(priv('🐞 反馈问题'), env, deps);
  assert.match(lastText(), /把问题发给我/);
  await handleRequest(priv('📅 每日签到'), env, deps);
  assert.match(lastText(), /今天已经签到过了/);
  assert.equal(await env.TG_AUTH.get('feedback:log'), null);

  // 段德 /bot2 同路：/start 回复带同一套按键、走新机器人。
  env.BOT_TOKEN_2 = '999:new-bot-token';
  env.BOT_USERNAME_2 = 'wodepachon_bot';
  env.WEBHOOK_SECRET_2 = 'hook-secret-2';
  const before = sent.length;
  await handleRequest(req('/bot2', {
    message: { text: '/start', from: { id: 7 },
      chat: { id: 7, type: 'private' } },
  }, { 'x-telegram-bot-api-secret-token': 'hook-secret-2' }), env, deps);
  const bot2Sent = sent.slice(before);
  assert.ok(bot2Sent.length > 0 &&
    bot2Sent.every((s) => s.url.includes('bot999:new-bot-token/')));
  assert.ok(bot2Sent.at(-1).payload.reply_markup.keyboard.flat()
    .some((b) => b.text === '📅 每日签到'));

  // 群外点按键一律不回（群外不回口径不变）。
  const { env: envOut } = await makeEnv();
  const sentOut = [];
  const depsOut = { fetch: makeFetch({ memberStatus: 'left', sent: sentOut }), now };
  for (const t of ['📅 每日签到', '📝 注册', '🐞 反馈问题', '/menu']) {
    await handleRequest(priv(t), envOut, depsOut);
  }
  assert.equal(sentOut.filter((s) => s.url.endsWith('/sendMessage')).length, 0);
});

test('app内自动签到：验凭证签到保活，伪造/换绑旧凭证拒，重复不重发群', async () => {
  const { env, publicKey } = await makeEnv();
  const pubJwk = await crypto.subtle.exportKey('jwk', publicKey);
  env.CREDENTIAL_PUBLIC_KEYS_JWK = JSON.stringify([
    { kty: 'EC', crv: 'P-256', x: pubJwk.x, y: pubJwk.y }]);
  const sent = [];
  const now = () => 1_700_000_000;
  const deps = { fetch: makeFetch({ sent }), now };
  const device = 'device-1234567890abcdef';
  await env.TG_AUTH.put('reg:ABCDEFGHJK',
    JSON.stringify({ tg_id: 42, exp: 1_700_000_600 }));
  const claim = await (await handleRequest(req('/bind/claim',
    { device_id: device, reg_id: 'ABCDEFGHJK' }), env, deps)).json();
  assert.equal(claim.in_group, true);
  assert.equal(claim.checkin.signed_today, true); // 免签到恒放行
  assert.equal(claim.checkin.actually_signed_today, false);
  sent.length = 0;

  // 伪造凭证拒签。
  const forged = await (await handleRequest(req('/api/app-checkin',
    { device_id: device, credential: 'AAAA.BBBB' }), env, deps)).json();
  assert.equal(forged.ok, false);
  assert.equal(forged.reason, 'bad_credential');
  assert.equal(env.TG_AUTH.map.has('checkin:42'), false);

  // 打开软件自动签：连签/积分/保活同面板路，战绩卡发群。
  const res = await (await handleRequest(req('/api/app-checkin',
    { device_id: device, credential: claim.credential }), env, deps)).json();
  assert.equal(res.ok, true);
  assert.equal(res.checkin.already, false);
  assert.equal(res.checkin.streak, 1);
  assert.equal(res.checkin.gained, 12);
  const cards = () => sent.filter((m) =>
    m.payload.text?.includes('今日签到'));
  assert.equal(cards().length, 1);

  // 重复自动签幂等：already，不重发群。
  const again = await (await handleRequest(req('/api/app-checkin',
    { device_id: device, credential: claim.credential }), env, deps)).json();
  assert.equal(again.ok, true);
  assert.equal(again.checkin.already, true);
  assert.equal(cards().length, 1);

  // /check 回执已签到，壳不再盖签到页。
  const check = await (await handleRequest(req('/check',
    { device_id: device }), env, deps)).json();
  assert.equal(check.checkin.signed_today, true);

  // 换绑后旧设备凭证拒签。
  await env.TG_AUTH.put('tg:42', JSON.stringify(
    { device_id: 'device-other0000000000', bound_at: 1, last_seen: 1 }));
  const unbound = await (await handleRequest(req('/api/app-checkin',
    { device_id: device, credential: claim.credential }), env, deps)).json();
  assert.equal(unbound.ok, false);
  assert.equal(unbound.reason, 'unbound');
});

test('刮削入库通知：验凭证私发绑定本人显真实身份，每部一条入库卡，伪造/未绑定不发', async () => {
  const { env, publicKey } = await makeEnv();
  const pubJwk = await crypto.subtle.exportKey('jwk', publicKey);
  env.CREDENTIAL_PUBLIC_KEYS_JWK = JSON.stringify([
    { kty: 'EC', crv: 'P-256', x: pubJwk.x, y: pubJwk.y }]);
  const sent = [];
  const now = () => 1_700_000_000;
  const deps = { fetch: makeFetch({ sent }), now };
  const device = 'device-1234567890abcdef';
  await env.TG_AUTH.put('reg:ABCDEFGHJK',
    JSON.stringify({ tg_id: 42, exp: 1_700_000_600 }));
  const claim = await (await handleRequest(req('/bind/claim',
    { device_id: device, reg_id: 'ABCDEFGHJK' }), env, deps)).json();
  assert.equal(claim.in_group, true);
  sent.length = 0;

  // 单部带封面 → sendPhoto 入库卡私发绑定本人（不发群），字段齐全。
  const one = await (await handleRequest(req('/api/scrape-notify', {
    device_id: device, credential: claim.credential,
    items: [{ title: 'ABC-123 测试片', code: 'ABC-123',
      actresses: ['女优甲'], cover: 'https://example.com/c.jpg',
      pan: '115网盘', year: 2024, tags: ['巨乳', '单体作品'],
      durationMinutes: 275, sizes: [11530000000, 4160000000],
      subtitles: ['中字'] }],
  }), env, deps)).json();
  assert.equal(one.ok, true);
  const photo = sent.find((s) => s.url.endsWith('/sendPhoto'));
  assert.ok(photo);
  assert.equal(String(photo.payload.chat_id), '42');
  assert.match(photo.payload.caption, /🎬 新入库/);
  assert.match(photo.payload.caption, /番号：ABC-123/);
  assert.match(photo.payload.caption, /标题：测试片/);
  assert.match(photo.payload.caption, /年份：2024/);
  assert.match(photo.payload.caption, /标签：#巨乳 #单体作品/);
  assert.match(photo.payload.caption, /演员：#女优甲/);
  assert.match(photo.payload.caption, /时长：4 小时 35 分/);
  assert.match(photo.payload.caption, /字幕：中字/);
  assert.match(photo.payload.caption, /资源：已入库 2 个版本（11\.53 GB \/ 4\.16 GB）/);
  assert.match(photo.payload.caption, /来源：115网盘/);
  assert.match(photo.payload.caption, /入库人：<a href="tg:\/\/user\?id=42">张三<\/a> \(@zhangsan\)/);
  assert.doesNotMatch(photo.payload.caption, /群友/);

  // 批量每部一条；同番号多版本并一条、大小并列；
  // 字段取不到整行隐藏不编造。
  sent.length = 0;
  const many = await (await handleRequest(req('/api/scrape-notify', {
    device_id: device, credential: claim.credential,
    items: [
      { title: '片一', code: 'AAA-001', pan: '115网盘',
        sizes: [2000000000] },
      { title: '片一', code: 'AAA-001', pan: '115网盘',
        sizes: [1000000000], subtitles: ['中字'] },
      { title: '片二<b>', code: 'BBB-002', actresses: ['女优乙'],
        pan: 'PikPak网盘' },
    ],
  }), env, deps)).json();
  assert.equal(many.ok, true);
  assert.equal(many.count, 2);
  const msgs = sent.filter((s) => s.url.endsWith('/sendMessage'));
  assert.equal(msgs.length, 2);
  assert.ok(msgs.every((m) => String(m.payload.chat_id) === '42'));
  assert.match(msgs[0].payload.text, /已入库 2 个版本（2\.00 GB \/ 1\.00 GB）/);
  assert.match(msgs[0].payload.text, /字幕：中字/);
  assert.doesNotMatch(msgs[0].payload.text, /年份：|标签：|时长：/);
  assert.match(msgs[1].payload.text, /片二&lt;b&gt;/);

  // 伪造凭证不发。
  sent.length = 0;
  const forged = await (await handleRequest(req('/api/scrape-notify', {
    device_id: device, credential: 'AAAA.BBBB',
    items: [{ title: '假片' }],
  }), env, deps)).json();
  assert.equal(forged.ok, false);
  assert.equal(forged.reason, 'bad_credential');
  assert.equal(sent.length, 0);

  // 换绑后旧设备凭证不发（绑定对账）。
  await env.TG_AUTH.put('tg:42', JSON.stringify(
    { device_id: 'device-other0000000000', bound_at: 1, last_seen: 1 }));
  const unbound = await (await handleRequest(req('/api/scrape-notify', {
    device_id: device, credential: claim.credential,
    items: [{ title: '旧机片' }],
  }), env, deps)).json();
  assert.equal(unbound.reason, 'unbound');
  assert.equal(sent.length, 0);
});

test('云端自动化观影：搜索聚合/订阅建任务/壳拉任务回报/cron 追更', async () => {
  const { env, publicKey } = await makeEnv();
  const pubJwk = await crypto.subtle.exportKey('jwk', publicKey);
  env.CREDENTIAL_PUBLIC_KEYS_JWK = JSON.stringify([
    { kty: 'EC', crv: 'P-256', x: pubJwk.x, y: pubJwk.y }]);
  env.MP_SEARCH_SOURCES = JSON.stringify([
    { name: '测试源', url: 'https://src.example/search?q={q}' }]);
  const sent = [];
  const now = () => 1_700_000_000;
  const magnet = 'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=%E6%B5%8B%E8%AF%95%E7%89%87';
  const baseFetch = makeFetch({ sent });
  const fetchImpl = async (url, init = {}) => {
    if (String(url).startsWith('https://src.example/')) {
      return { status: 200, text: async () =>
        `<a href="${magnet.replace(/&/g, '&amp;')}">x</a>` };
    }
    return baseFetch(url, init);
  };
  const deps = { fetch: fetchImpl, now };
  const initData = await makeInitData(env.BOT_TOKEN,
    { id: 42, first_name: '甲' }, now());
  const mp = async (body) => (await handleRequest(
    req('/api/mp', { initData, ...body }), env, deps)).json();

  // 面板有自动化观影页签且内联脚本可解析。
  assert.match(PANEL_HTML, /自动化观影/);
  assert.match(PANEL_HTML, /page-mp/);

  // 搜索聚合解析磁力。
  const found = await mp({ action: 'search', keyword: '测试片' });
  assert.equal(found.ok, true);
  assert.equal(found.results.length, 1);
  assert.equal(found.results[0].title, '测试片');
  assert.equal(found.results[0].source, '测试源');

  // 订阅立即查新建任务 + TG 通知；重复订阅不重建。
  const sub = await mp({ action: 'subscribe', keyword: '测试片', pan: '115' });
  assert.equal(sub.ok, true);
  assert.equal(sub.added, 1);
  assert.equal(sub.tasks.length, 1);
  assert.equal(sub.tasks[0].status, 'pending');
  assert.equal(sub.tasks[0].pan, '115');
  assert.ok(sent.some((x) => x.url.endsWith('/sendMessage') &&
    x.payload.chat_id === 42 && /新资源/.test(x.payload.text)));
  const dupSub = await mp({ action: 'subscribe', keyword: '测试片' });
  assert.equal(dupSub.dup, true);
  assert.equal(dupSub.tasks.length, 1);

  // 贴磁力建任务去重；坏链接拒绝。
  const bad = await mp({ action: 'add_task', link: 'http://x' });
  assert.equal(bad.ok, true); // https/http 直链也收
  const bad2 = await mp({ action: 'add_task', link: 'javascript:alert(1)' });
  assert.equal(bad2.ok, false);
  assert.equal(bad2.reason, 'bad_link');

  // 壳拉待离线任务 + 回报入库通知本人。
  const device = 'device-1234567890abcdef';
  await env.TG_AUTH.put('reg:ABCDEFGHJK',
    JSON.stringify({ tg_id: 42, exp: 1_700_000_600 }));
  const claim = await (await handleRequest(req('/bind/claim',
    { device_id: device, reg_id: 'ABCDEFGHJK' }), env, deps)).json();
  const pull = await (await handleRequest(req('/api/mp-tasks',
    { device_id: device, credential: claim.credential }), env, deps)).json();
  assert.equal(pull.ok, true);
  assert.ok(pull.tasks.length >= 1);
  sent.length = 0;
  const report = await (await handleRequest(req('/api/mp-tasks', {
    device_id: device, credential: claim.credential,
    action: 'report', id: pull.tasks[0].id, status: 'done',
  }), env, deps)).json();
  assert.equal(report.ok, true);
  assert.equal(report.task.status, 'done');
  assert.ok(sent.some((x) => /已落网盘/.test(x.payload.text || '')));
  const forged = await (await handleRequest(req('/api/mp-tasks',
    { device_id: device, credential: 'AAAA.BBBB' }), env, deps)).json();
  assert.equal(forged.ok, false);

  // cron 追更：已见资源不重复建任务。
  const cron = await mpCron(env, fetchImpl, now);
  assert.equal(cron.checked, 1);
  assert.equal(cron.added, 0);

  // 群外不能用。
  const outDeps = { fetch: makeFetch({ memberStatus: 'left', sent: [] }), now };
  const outInit = await makeInitData(env.BOT_TOKEN,
    { id: 99, first_name: '乙' }, now());
  const out = await (await handleRequest(req('/api/mp',
    { initData: outInit, action: 'state' }), env, outDeps)).json();
  assert.equal(out.ok, false);
  assert.equal(out.reason, 'not_member');
});

test('段德收磁力全集：私聊磁力/ed2k/迅雷/FTP/HTTPS、/av、/rss、/sync、/rl', async () => {
  const { env } = await makeEnv();
  const sent = [];
  const now = () => 1_700_000_000;
  const baseFetch = makeFetch({ sent });
  const rssMagnet = 'magnet:?xt=urn:btih:abcdefabcdefabcdefabcdefabcdefabcdefabcd';
  const fetchImpl = async (url, init = {}) => {
    if (String(url).startsWith('https://rss.example/')) {
      return { status: 200, text: async () =>
        `<item><link>${rssMagnet}</link></item>` };
    }
    return baseFetch(url, init);
  };
  const deps = { fetch: fetchImpl, now };
  const msg = (text) => hook({ message: {
    message_id: 1, text,
    from: { id: 42, first_name: '甲' },
    chat: { id: 42, type: 'private' },
  } });
  const magnet = 'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567';
  await handleRequest(msg(magnet), env, deps);
  await handleRequest(msg(magnet), env, deps); // 重复不重建
  await handleRequest(msg('ed2k://|file|a.mp4|123|ABC|/'), env, deps);
  await handleRequest(msg('thunder://QUFodHRwczovL2V4YW1wbGUuY29tL2EubXA0Wlo='), env, deps);
  await handleRequest(msg('ftp://example.com/a.mp4'), env, deps);
  await handleRequest(msg('https://example.com/a.torrent'), env, deps);
  await handleRequest(msg('/av SONE-351'), env, deps);
  await handleRequest(msg('/rss https://rss.example/feed'), env, deps);
  await handleRequest(msg('/sync'), env, deps);
  const data = JSON.parse(env.TG_AUTH.map.get('mp:42'));
  assert.equal(data.tasks.length, 8, JSON.stringify(data.tasks.map(t=>t.link||t.kind)));
  assert.ok(data.tasks.some((t) => t.kind === 'code' && t.code === 'SONE-351'));
  assert.ok(data.tasks.some((t) => t.kind === 'sync'));
  assert.ok(data.tasks.some((t) => t.from === 'rss'));
  assert.equal(data.rss.length, 1);
  assert.ok(sent.some((x) => /已收 1 条链接/.test(x.payload.text || '')));
  // /rl 重试失败任务。
  data.tasks[0].status = 'failed';
  env.TG_AUTH.map.set('mp:42', JSON.stringify(data));
  await handleRequest(msg('/rl'), env, deps);
  const after = JSON.parse(env.TG_AUTH.map.get('mp:42'));
  assert.equal(after.tasks[0].status, 'pending');
  // 群外不回不建任务。
  const outDeps = { fetch: makeFetch({ memberStatus: 'left', sent: [] }), now };
  await handleRequest(hook({ message: {
    message_id: 2, text: 'magnet:?xt=urn:btih:ffffffffffffffffffffffffffffffffffffffff',
    from: { id: 99, first_name: '乙' }, chat: { id: 99, type: 'private' },
  } }), env, outDeps);
  assert.equal(env.TG_AUTH.map.has('mp:99'), false);
  assert.match(PANEL_HTML, /RSS 订阅/);
  assert.match(PANEL_HTML, /目录同步/);
  assert.match(PANEL_HTML, /失败全重试/);
});

test('release notes excerpt drops stale-version notes', () => {
  const stale = '## 鸿蒙视界 2026.12.117 更新\n\n- 网盘刮削不再自动停止';
  assert.equal(releaseNotesExcerpt(stale, 'v2026.12.135'), '');
  const fresh = '## 鸿蒙视界 v2026.12.135 更新\n\n- 刮削设置选网盘\n- 数据库加载慢修复';
  assert.match(releaseNotesExcerpt(fresh, 'v2026.12.135'), /刮削设置选网盘/);
  assert.match(releaseNotesExcerpt('- 无版本号说明', 'v2026.12.135'), /无版本号/);
});

// --- 个人分发包（2026-12-16）：注入签名块 + 免输入 claim ---
function fakeApkBytes() {
  const pair = (id, value) => {
    const out = new Uint8Array(12 + value.length);
    const dv = new DataView(out.buffer);
    dv.setBigUint64(0, BigInt(4 + value.length), true);
    dv.setUint32(8, id, true);
    out.set(value, 12);
    return out;
  };
  const entries = new Uint8Array(100).fill(7);
  const pairs = pair(0x7109871a, new Uint8Array(64).fill(1));
  const blockSize = pairs.length + 24;
  const block = new Uint8Array(8 + blockSize);
  const bdv = new DataView(block.buffer);
  bdv.setBigUint64(0, BigInt(blockSize), true);
  block.set(pairs, 8);
  bdv.setBigUint64(8 + pairs.length, BigInt(blockSize), true);
  block.set(new TextEncoder().encode('APK Sig Block 42'), 8 + pairs.length + 8);
  const cd = new Uint8Array(46).fill(3);
  const eocd = new Uint8Array(22);
  const edv = new DataView(eocd.buffer);
  edv.setUint32(0, 0x06054b50, true);
  edv.setUint32(12, cd.length, true);
  edv.setUint32(16, entries.length + block.length, true);
  const out = new Uint8Array(entries.length + block.length + cd.length + 22);
  out.set(entries, 0);
  out.set(block, entries.length);
  out.set(cd, entries.length + block.length);
  out.set(eocd, entries.length + block.length + cd.length);
  return out;
}

test('个人包注入：签名块加对、尺寸与 CD 偏移修正、可解析回读', async () => {
  const apk = fakeApkBytes();
  const payload = JSON.stringify({ v: 1, token: 'abc.def', tg: 42 });
  const injected = injectPackageAuth(apk, payload);
  const plan = parseApkSigningBlock(injected, injected.length);
  assert.ok(plan.existing);
  const value = new TextDecoder().decode(injected.subarray(
    plan.existing.start + 12, plan.existing.start + plan.existing.len));
  assert.equal(JSON.parse(value).token, 'abc.def');
  // 重复注入替换旧标识不叠加。
  const again = injectPackageAuth(injected,
    JSON.stringify({ v: 1, token: 'xyz.123', tg: 42 }));
  const plan2 = parseApkSigningBlock(again, again.length);
  const value2 = new TextDecoder().decode(again.subarray(
    plan2.existing.start + 12, plan2.existing.start + plan2.existing.len));
  assert.equal(JSON.parse(value2).token, 'xyz.123');
  // 流式注入（小块切分跨界）与内存版逐字节一致。
  const plan0 = parseApkSigningBlock(apk, apk.length);
  const chunks = [];
  for (let i = 0; i < apk.length; i += 17) chunks.push(apk.subarray(i, i + 17));
  const stream = new ReadableStream({
    start(c) { for (const ch of chunks) c.enqueue(ch); c.close(); },
  });
  const streamed = new Uint8Array(await new Response(
    injectPackageAuthStream(stream, plan0, payload)).arrayBuffer());
  assert.deepEqual(streamed, injected);
});

test('机器人下载只引导面板：私聊不发链接，旧按钮不派云构建不签名', async () => {
  const { env } = await makeEnv();
  env.GH_BUILD_TOKEN = 'gh-test';
  env.INTERNAL_SECRET = 'internal-secret';
  env.TG_AUTH.map.set('certpool:next', '300001'); // 证书池满也不挡下载
  const sent = [];
  const deps = { fetch: makeFetch({ sent, rel142: true }),
    now: () => 1_700_000_000 };
  const cb = async (data) => handleRequest(hook({
    callback_query: {
      id: `cb-${data}`, data,
      from: { id: 42 }, message: { chat: { id: 42, type: 'private' } },
    },
  }), env, deps);
  const lastMsg = () => sent.filter((m) => m.payload.text).at(-1).payload;
  for (const action of ['download', 'dl_dev:phone', 'dl_arch:arm64-v8a',
      'dl_sign:1', 'dl_agree', 'dl_ver:v2026.12.95']) {
    await cb(action);
    assert.match(lastMsg().text, /最新版 v2026\.12\.142/);
    assert.match(lastMsg().text, /下载链接只在机器人网页面板里弹出/);
    assert.ok(!JSON.stringify(lastMsg()).includes('releases/download'));
    assert.ok(lastMsg().reply_markup.inline_keyboard.flat()
      .some((b) => b.web_app?.url.endsWith('/panel')));
  }
  assert.ok(!sent.some((m) => m.url.includes('dispatches')),
    '不派云构建');
  assert.equal(env.TG_AUTH.map.get('certof:42'), undefined, '不分发证书');
  const texts = sent.map((m) => m.payload.text ?? '').join('\n');
  assert.ok(!texts.includes('专属签名证书'));
  assert.ok(!texts.includes('正在准备个人版本'));
});

test('面板点下载最新版：弹窗给链接，机器人不私发；不在群不给链', async () => {
  const { env } = await makeEnv();
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => 1_700_000_000 };
  const initData = await makeInitData('test-bot-token', { id: 42 }, 1_700_000_000);
  const data = await (await handleRequest(
    req('/api/download-personal', { initData }), env, deps)).json();
  assert.equal(data.ok, true);
  assert.equal(data.tag, 'v2026.12.96');
  assert.match(data.apk.url, /releases\/download/);
  assert.equal(data.resign, false);
  assert.match(data.notice.join('\n'), /覆盖安装数据保留/);
  // 机器人没有私发任何带链接的消息。
  assert.ok(!sent.some((m) =>
    JSON.stringify(m.payload).includes('releases/download')));
  // 不在鸿蒙群：不给链接。
  const env2 = (await makeEnv()).env;
  const deps2 = { fetch: makeFetch({ memberStatus: 'left' }),
    now: () => 1_700_000_000 };
  const denied = await (await handleRequest(
    req('/api/download-personal', { initData }), env2, deps2)).json();
  assert.equal(denied.ok, false);
  assert.equal(denied.reason, 'not_member');
  assert.equal(denied.apk, undefined);
});

test('面板下载弹窗 150 覆盖提示：149直接覆盖/旧版卸载/手动绑定', async () => {
  const { env } = await makeEnv();
  const baseFetch = makeFetch({ sent: [] });
  const fetchImpl = async (url, init = {}) => {
    if (String(url).includes('per_page')) {
      return { status: 200, json: async () => [{
        tag_name: 'v2026.12.150', draft: false,
        published_at: '2026-12-19T00:00:00Z',
        html_url: 'https://github.com/x/y/releases/tag/v2026.12.150',
        body: '更新要点测试',
        assets: [{ name: 'hmfq-v2026.12.150-arm64.apk',
          browser_download_url: 'https://github.com/x/y/releases/download/v2026.12.150/app.apk',
          size: 104857600 }],
      }] };
    }
    return baseFetch(url, init);
  };
  const deps = { fetch: fetchImpl, now: () => 1_700_000_000 };
  const initData = await makeInitData('test-bot-token', { id: 42 }, 1_700_000_000);
  const data = await (await handleRequest(
    req('/api/download-personal', { initData }), env, deps)).json();
  assert.equal(data.ok, true);
  assert.equal(data.tag, 'v2026.12.150');
  assert.equal(data.resign, false);
  const notice = data.notice.join('\n');
  assert.match(notice, /已装 149-152 的直接覆盖安装/);
  assert.match(notice, /不用卸载/);
  assert.match(notice, /148 及以前/);
  assert.match(notice, /鉴权全手动/);
  assert.ok(!notice.includes('自动注册鉴权、ID 自动填'));
  // 面板点下载直接弹文件下载框（2026-12-21 用户令「弹这个」），
  // 不先弹长更新说明；短兜底弹窗带下载地址。
  const html = await (await handleRequest(get('/panel'), env, {})).text();
  assert.ok(html.includes('TG 内置下载'));
  assert.ok(html.includes('downloadFile'));
  assert.ok(html.includes('a.download'));
  assert.ok(!html.includes("lines.push('', '更新要点：', d.notes)"));
});

test('群里点下载：只在群里引导面板，不私发不带链接', async () => {
  const { env } = await makeEnv();
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => 1_700_000_000 };
  await handleRequest(hook({
    callback_query: {
      id: 'cb-group-dl', data: 'download',
      from: { id: 42 },
      message: { chat: { id: -1004456248152, type: 'supergroup' } },
    },
  }), env, deps);
  const guide = sent.find((m) =>
    (m.payload.text ?? '').includes('下载链接只在机器人网页面板里弹出'));
  assert.ok(guide, '群里应发面板引导');
  assert.equal(String(guide.payload.chat_id), '-1004456248152');
  assert.ok(!JSON.stringify(sent.map((m) => m.payload))
    .includes('releases/download'));
});

test('公开直链口 /dl/latest 已关：只跳面板不给安装包地址', async () => {
  const { env } = await makeEnv();
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => 1_700_000_000 };
  const res = await handleRequest(get('/dl/latest'), env, deps);
  assert.equal(res.status, 302);
  assert.match(res.headers.get('location') ?? '', /\/panel$/);
  assert.ok(!(res.headers.get('location') ?? '').includes('releases/download'));
});

test('草稿版不进下载：引导只报公开正式版最新版', async () => {
  const { env } = await makeEnv();
  env.GH_BUILD_TOKEN = 'gh-test';
  const sent = [];
  const baseFetch = makeFetch({ sent });
  const fetchImpl = async (url, init = {}) => {
    if (String(url).includes('per_page')) {
      const rel = (tag, draft) => ({
        tag_name: tag, draft, published_at: '2026-12-17T00:00:00Z',
        html_url: `https://github.com/x/y/releases/tag/${tag}`,
        body: '更新要点测试',
        assets: [{ name: `hmfq-${tag}-arm64.apk`,
          browser_download_url: `https://github.com/x/y/releases/download/${tag}/app.apk`,
          size: 104857600 }],
      });
      return { status: 200, json: async () => [
        rel('v2026.12.143', true), rel('v2026.12.142', false)] };
    }
    return baseFetch(url, init);
  };
  const deps = { fetch: fetchImpl, now: () => 1_700_000_000 };
  await handleRequest(hook({
    message: { text: '/download', from: { id: 42 },
      chat: { id: 42, type: 'private' } },
  }), env, deps);
  const texts = sent.map((m) => m.payload.text ?? '').join('\n');
  assert.match(texts, /最新版 v2026\.12\.142/);
  assert.ok(!texts.includes('v2026.12.143'), '草稿未签名版不发');
});

test('assignCert：一人一证书、池满明示、owner竞态复核换号', async () => {
  const { env } = await makeEnv();
  const now = () => 1_700_000_000;
  const a = await assignCert(env, 42, now);
  assert.deepEqual(a, { cert_id: 1, fp: null, assigned_at: 1_700_000_000 });
  assert.equal((await assignCert(env, 42, now)).cert_id, 1, '已有直接回');
  assert.equal((await assignCert(env, 43, now)).cert_id, 2, '两人不同号');
  assert.equal(env.TG_AUTH.map.get('certpool:next'), '3');
  assert.equal(env.TG_AUTH.map.get('certowner:2'), '43');
  // 最后一张可分，分完池满明示抛错不重发旧号。
  env.TG_AUTH.map.set('certpool:next', '300000');
  assert.equal((await assignCert(env, 44, now)).cert_id, 300000);
  assert.equal(env.TG_AUTH.map.get('certpool:next'), '300001');
  await assert.rejects(() => assignCert(env, 45, now),
    /cert_pool_exhausted/, '池满明示');
  assert.equal(env.TG_AUTH.map.get('certof:45'), undefined);
  // 已有证书的人池满后照常回原号。
  assert.equal((await assignCert(env, 42, now)).cert_id, 1);
  // 竞态：占号写后 owner 被并发覆盖成别人，读回复核换下一号。
  const { env: env2 } = await makeEnv();
  const origPut = env2.TG_AUTH.put.bind(env2.TG_AUTH);
  let raced = false;
  env2.TG_AUTH.put = async (k, v, opts) => {
    if (k === 'certowner:1' && !raced) {
      raced = true;
      return origPut(k, '999', opts);
    }
    return origPut(k, v, opts);
  };
  const c = await assignCert(env2, 42, now);
  assert.equal(c.cert_id, 2, 'owner 不是本人换下一号');
  assert.equal(JSON.parse(env2.TG_AUTH.map.get('certof:42')).cert_id, 2);
  assert.equal(env2.TG_AUTH.map.get('certowner:2'), '42');
  assert.equal(env2.TG_AUTH.map.get('certpool:next'), '3');
});

test('claim证书对账：cert_id不一致拒、旧令牌无cert_id放行', async () => {
  const { env } = await makeEnv();
  env.INTERNAL_SECRET = 'internal-secret';
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => 1_700_000_000 };
  const issue = async (extra) => (await (await handleRequest(
    req('/internal/issue', { kind: 'pkg_sign', tg_id: 42, ...extra },
      { 'x-internal-secret': 'internal-secret' }), env, deps)).json());
  const device = 'device-1234567890abcdef';
  // 令牌带 cert_id 但 certof 没绑/绑的不是这张 → cert_mismatch。
  const mismatched = await issue({ cert_id: 7 });
  const tokenPayload = JSON.parse(Buffer.from(
    mismatched.package_token.split('.')[0], 'base64url').toString());
  assert.equal(tokenPayload.cert_id, 7, 'token 签发 payload 带 cert_id');
  let res = await (await handleRequest(req('/bind/claim-package', {
    device_id: device, package_token: mismatched.package_token,
  }), env, deps)).json();
  assert.equal(res.reason, 'cert_mismatch');
  env.TG_AUTH.map.set('certof:42', JSON.stringify(
    { cert_id: 8, fp: null, assigned_at: 1_700_000_000 }));
  res = await (await handleRequest(req('/bind/claim-package', {
    device_id: device, package_token: mismatched.package_token,
  }), env, deps)).json();
  assert.equal(res.reason, 'cert_mismatch', '与绑定号不一致拒');
  // 绑对号 + 首次上报 fp → 放行并绑定 fp。
  env.TG_AUTH.map.set('certof:42', JSON.stringify(
    { cert_id: 7, fp: null, assigned_at: 1_700_000_000 }));
  res = await (await handleRequest(req('/bind/claim-package', {
    device_id: device, package_token: mismatched.package_token,
    cert_fp: 'ab'.repeat(32),
  }), env, deps)).json();
  assert.equal(res.in_group, true);
  assert.equal(JSON.parse(env.TG_AUTH.map.get('certof:42')).fp,
    'ab'.repeat(32), '首次 fp 绑定写入');
  // 旧 payload 无 cert_id 照旧放行兼容（不带 cert_fp）。
  const legacy = await issue({});
  const legacyPayload = JSON.parse(Buffer.from(
    legacy.package_token.split('.')[0], 'base64url').toString());
  assert.equal(legacyPayload.cert_id, undefined);
  res = await (await handleRequest(req('/bind/claim-package', {
    device_id: device, package_token: legacy.package_token,
  }), env, deps)).json();
  assert.equal(res.in_group, true, '旧令牌无 cert_id 放行');
});

test('吐包并行：孤儿单救回并行派发不取消不串行排队', async () => {
  const { env } = await makeEnv();
  env.GH_BUILD_TOKEN = 'gh-test';
  env.INTERNAL_SECRET = 'internal-secret';
  env.TG_AUTH.scan = async (cursor, match) => ({
    cursor: 0,
    keys: [...env.TG_AUTH.map.keys()].filter((k) => k.startsWith('buildjob:')),
  });
  const nowSec = 1_700_000_000;
  for (const [id, created] of [['aaaa0001', nowSec - 100], ['bbbb0002', nowSec - 50]]) {
    env.TG_AUTH.map.set(`buildjob:${id}`, JSON.stringify({
      task_id: id, tg_id: id, chat_id: 42, tag: 'v2026.12.141',
      created_at: created, exp: nowSec - 10,
    }));
  }
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => nowSec };
  await handleRequest(get('/api/ping'), env, deps);
  // 频道取包改并行（2026-12-17 用户令不排队）：两单同时派发，
  // 不等上一单 build-done。
  let dispatches = sent.filter((m) => m.url.includes('dispatches'));
  assert.equal(dispatches.length, 2, '并行派两单');
  assert.deepEqual(dispatches.map((d) => d.payload.inputs.task_id),
    ['aaaa0001', 'bbbb0002']);
  await handleRequest(req('/internal/build-done',
    { task_id: 'aaaa0001', ok: true },
    { 'x-internal-secret': 'internal-secret' }), env, deps);
  dispatches = sent.filter((m) => m.url.includes('dispatches'));
  assert.equal(dispatches.length, 2, '无排队单不重复派');
});

test('预设频道基础包登记：base-register 落 KV 坏参数拒', async () => {
  const { env } = await makeEnv();
  env.INTERNAL_SECRET = 'internal-secret';
  const deps = { fetch: makeFetch({ sent: [] }), now: () => 1_700_000_000 };
  const sha = 'a'.repeat(64);
  let res = await handleRequest(req('/internal/base-register', {
    tag: 'v2026.12.141', apk_name: 'hmfq-v2026.12.141-arm64.apk',
    msg_id: 12345, sha256: sha, size: 89973951,
  }, { 'x-internal-secret': 'internal-secret' }), env, deps);
  assert.equal(res.status, 200);
  const saved = JSON.parse(env.TG_AUTH.map.get(
    'basepkg:v2026.12.141:hmfq-v2026.12.141-arm64.apk'));
  assert.equal(saved.msg_id, 12345);
  assert.equal(saved.sha256, sha);
  res = await handleRequest(req('/internal/base-register', {
    tag: 'v2026.12.141', apk_name: '../evil.apk',
    msg_id: 1, sha256: sha,
  }, { 'x-internal-secret': 'internal-secret' }), env, deps);
  assert.equal(res.status, 400, '坏包名拒登记');
  res = await handleRequest(req('/internal/base-register', {
    tag: 'v2026.12.141', apk_name: 'hmfq-v2026.12.141-arm64.apk',
    msg_id: 1, sha256: sha,
  }, { 'x-internal-secret': 'wrong' }), env, deps);
  assert.equal(res.status, 403, '无内部密钥拒登记');
});

test('GitHub 限流时 latestRelease 不与 releaseList 无限递归', async () => {
  // 2026-12-17 群反馈下不了定根：带 GH_BUILD_TOKEN 时列表拉不到
  // （403 限流）→ releaseList 兜底调 latestRelease → 又走列表路
  // 无限递归锤 GitHub，面板下载接口挂到超时、其它接口正常。
  const { env } = await makeEnv();
  env.GH_BUILD_TOKEN = 'gh-test';
  let calls = 0;
  const fetch403 = async () => {
    calls++;
    return { status: 403, json: async () => ({ message: 'rate limit' }) };
  };
  const rel = await latestRelease(env, fetch403, () => 1_700_000_000);
  assert.equal(rel.tag, null, '拉不到回兜底不挂死');
  assert.ok(calls <= 2, `GitHub 调用应封顶，实际 ${calls}`);
  // 失败负缓存：60 秒内再查不现拉 GitHub。
  const again = await latestRelease(env, fetch403, () => 1_700_000_030);
  assert.equal(again.tag, null);
  assert.ok(calls <= 2, `负缓存内不应再拉，实际 ${calls}`);
});

test('直下挑官方包：测试/未签名资产不作官方包，hmfq arm64 优先', () => {
  const apks = [
    { name: 'hmys-test-v2026.12.149-arm64.apk', url: 'u-test' },
    { name: 'app-release-unsigned.apk', url: 'u-unsigned' },
    { name: 'hmfq-v2026.12.149-arm64.apk', url: 'u-official' },
  ];
  assert.equal(pickOfficialApk(apks).url, 'u-official');
  assert.equal(pickOfficialApk(apks.slice(0, 2)), null);
});

test('直下滤预发布：最新是预发布时取正式版', async () => {
  const { env } = await makeEnv();
  env.GH_BUILD_TOKEN = 'test-token';
  const rel = (tag, prerelease) => ({
    tag_name: tag, name: tag, draft: false, prerelease,
    published_at: '2026-12-17T00:00:00Z',
    html_url: `https://github.com/x/y/releases/tag/${tag}`,
    body: '',
    assets: [{
      name: `hmfq-${tag}-arm64.apk`,
      browser_download_url: `https://github.com/x/y/releases/download/${tag}/a.apk`,
      size: 100,
    }],
  });
  const fetchImpl = async (url) => {
    if (url.includes('per_page')) {
      return { status: 200, json: async () => [
        rel('v2026.12.150', true), rel('v2026.12.149', false)] };
    }
    return { status: 404, json: async () => ({}) };
  };
  const latest = await latestRelease(env, fetchImpl, () => 1_700_000_000);
  assert.equal(latest.tag, 'v2026.12.149');
});

test('注册ID复用认分片池：重开面板不作废旧码', async () => {
  const { env } = await makeEnv();
  const now = () => 1_700_000_000;
  const deps = { fetch: makeFetch(), now };
  const initData = await makeInitData('test-bot-token', { id: 42 },
    1_700_000_000);
  // 分片池：1 片，预置一码已发放给 42 且未过期。
  env.TG_AUTH.map.set('preset:meta',
    JSON.stringify({ shards: 1, exp: 0 }));
  env.TG_AUTH.map.set('preset:shard:0', JSON.stringify({
    ids: { ABCDEFGHJK: 42, MNPQRSTUVW: 0 },
    assigned: { ABCDEFGHJK: 1_700_000_000 + 3600 },
  }));
  env.TG_AUTH.map.set('regof:42', 'ABCDEFGHJK');
  const p1 = await (await handleRequest(
    req('/api/panel', { initData }), env, deps)).json();
  assert.equal(p1.auto_reg.reg_id, 'ABCDEFGHJK');
  const shard = JSON.parse(env.TG_AUTH.map.get('preset:shard:0'));
  assert.equal(shard.ids.ABCDEFGHJK, 42); // 旧码没被作废
});

test('设备密钥：claim 登记后只凭 device_id 冒充被拒', async () => {
  const { env } = await makeEnv();
  const now = () => 1_700_000_000;
  const deps = { fetch: makeFetch(), now };
  const device = 'device-secret-test-0001';
  const secret = 's'.repeat(48);
  env.TG_AUTH.map.set('reg:ABCDEFGHJK',
    JSON.stringify({ tg_id: 42, exp: 1_700_000_000 + 3600 }));
  const claim = await (await handleRequest(req('/bind/claim', {
    device_id: device, device_secret: secret, reg_id: 'ABCDEFGHJK',
  }), env, deps)).json();
  assert.equal(claim.in_group, true);
  const rec = JSON.parse(env.TG_AUTH.map.get(`device:${device}`));
  assert.equal(rec.secret_hash, await deviceSecretHash(secret));
  // 深链泄漏只有 device_id：check 被拒，不下发凭证。
  const forged = await (await handleRequest(
    req('/check', { device_id: device }), env, deps)).json();
  assert.equal(forged.in_group, false);
  assert.equal(forged.reason, 'bad_device_secret');
  assert.equal(forged.credential, undefined);
  // 本机带密钥照常续期。
  const ok = await (await handleRequest(req('/check', {
    device_id: device, device_secret: secret,
  }), env, deps)).json();
  assert.equal(ok.in_group, true);
  assert.ok(ok.credential);
});

test('设备密钥存量登记：带有效凭证首次 check 登记，抢登被挡', async () => {
  const { env } = await makeEnv();
  const now = () => 1_700_000_000;
  const deps = { fetch: makeFetch(), now };
  const device = 'device-legacy-test-0001';
  // 存量绑定（无 secret_hash，绑定时间久远）。
  env.TG_AUTH.map.set(`device:${device}`, JSON.stringify({
    tg_id: 42, bound_at: 1_600_000_000, last_seen: 1_600_000_000,
  }));
  env.TG_AUTH.map.set('tg:42', JSON.stringify({
    device_id: device, bound_at: 1_600_000_000,
    last_seen: 1_600_000_000, device_name: '',
  }));
  // 攻击者抢先登记自己的密钥：无凭证证明，不登记。
  const attack = await (await handleRequest(req('/check', {
    device_id: device, device_secret: 'a'.repeat(48),
  }), env, deps)).json();
  assert.equal(attack.in_group, true); // 存量兼容放行
  assert.equal(
    JSON.parse(env.TG_AUTH.map.get(`device:${device}`)).secret_hash,
    undefined);
  // 本机先拿凭证（老壳路），再带密钥+凭证登记。
  const secret = 'b'.repeat(48);
  const enrolled = await (await handleRequest(req('/check', {
    device_id: device, device_secret: secret,
    credential: attack.credential,
  }), env, deps)).json();
  assert.equal(enrolled.in_group, true);
  assert.equal(
    JSON.parse(env.TG_AUTH.map.get(`device:${device}`)).secret_hash,
    await deviceSecretHash(secret));
  // 登记后攻击者密钥被拒。
  const forged = await (await handleRequest(req('/check', {
    device_id: device, device_secret: 'a'.repeat(48),
  }), env, deps)).json();
  assert.equal(forged.reason, 'bad_device_secret');
});

test('存量随机ID迁移稳定ID：check带稳定ID迁绑定重装认回', async () => {
  const { env } = await makeEnv();
  const now = () => 1_700_000_000;
  const deps = { fetch: makeFetch(), now };
  const oldDevice = 'randomlegacydevice0001';
  const stableDevice = 'hm0123456789abcdef0123456789ab';
  const secret = 'c'.repeat(48);
  env.TG_AUTH.map.set(`device:${oldDevice}`, JSON.stringify({
    tg_id: 42, bound_at: 1_600_000_000, last_seen: 1_600_000_000,
    secret_hash: await deviceSecretHash(secret),
  }));
  env.TG_AUTH.map.set('tg:42', JSON.stringify({
    device_id: oldDevice, bound_at: 1_600_000_000,
    last_seen: 1_600_000_000, device_name: '',
  }));
  const stableHash = '0123456789abcdef';
  const res = await (await handleRequest(req('/check', {
    device_id: oldDevice, device_secret: secret,
    stable_device_id: stableDevice, stable_secret_hash: stableHash,
  }), env, deps)).json();
  assert.equal(res.in_group, true);
  assert.equal(res.migrated_device_id, stableDevice);
  assert.equal(JSON.parse(env.TG_AUTH.map.get('tg:42')).device_id,
    stableDevice);
  assert.equal(env.TG_AUTH.map.has(`device:${oldDevice}`), false);
  assert.equal(JSON.parse(
    env.TG_AUTH.map.get(`device:${stableDevice}`)).secret_hash,
    stableHash);
  assert.ok(res.activation_id);
});

test('手动旧ID重装激活：设备标识变了持码激活本机顶旧记录', async () => {
  const { env } = await makeEnv();
  const now = () => 1_700_000_000;
  const deps = { fetch: makeFetch(), now };
  env.TG_AUTH.map.set('act:ABCD234567', JSON.stringify({
    tg_id: 42, device_id: 'olddevicebeforeuninstall1',
  }));
  env.TG_AUTH.map.set('actof:42', 'ABCD234567');
  env.TG_AUTH.map.set('tg:42', JSON.stringify({
    device_id: 'olddevicebeforeuninstall1', bound_at: 1_600_000_000,
    last_seen: 1_600_000_000, device_name: '',
  }));
  env.TG_AUTH.map.set('device:olddevicebeforeuninstall1',
    JSON.stringify({ tg_id: 42, bound_at: 1_600_000_000 }));
  const res = await (await handleRequest(req('/bind/claim', {
    device_id: 'hmnewstabledevice000000000001',
    device_secret: 'd'.repeat(48), reg_id: 'abcd-234567',
  }), env, deps)).json();
  assert.equal(res.in_group, true);
  assert.equal(res.activation_id, 'ABCD234567');
  // 两槽共存：新标识进第二槽，旧记录保留（第三个才踢最旧）。
  assert.equal(JSON.parse(env.TG_AUTH.map.get('tg:42')).devices.length, 2);
  assert.equal(
    env.TG_AUTH.map.has('device:olddevicebeforeuninstall1'), true);
  assert.equal(JSON.parse(env.TG_AUTH.map.get('act:ABCD234567'))
    .device_id, 'hmnewstabledevice000000000001');
});

test('观看排行：上报女优作品按次数排行带库内线路', () => {
  let board = {};
  const body = { actresses: [{ name: '波多野結衣', avatar: 'https://img/a.jpg' }],
    work: { code: 'ipx-001', title: '作品一', cover: 'https://img/c.jpg',
      play_url: 'https://cdn/x.m3u8', play_from: '8k影库',
      headers: { Referer: 'https://ref/', 'X-Bad': 'no' } } };
  board = applyWatchReport(board, body, 100);
  board = applyWatchReport(board, body, 200);
  board = applyWatchReport(board, { actresses: [{ name: '三上悠亜' }],
    work: { code: 'SSIS-002', title: '作品二', play_url: 'https://cdn/y.mp4' } }, 300);
  const view = watchRankView(board);
  assert.equal(view.actresses[0].name, '波多野結衣');
  assert.equal(view.actresses[0].count, 2);
  assert.equal(view.works[0].code, 'IPX-001');
  assert.equal(view.works[0].count, 2);
  assert.equal(view.works[0].play_url, 'https://cdn/x.m3u8');
  assert.deepEqual(view.works[0].headers, { Referer: 'https://ref/' });
  assert.ok(PANEL_HTML.includes('观看排行'));
  assert.ok(PANEL_HTML.includes('id="watch-player"'));
  assert.ok(!PANEL_HTML.includes('站点大厅'));
  assert.ok(!PANEL_HTML.includes('取源'), '取源已删');
  assert.ok(!PANEL_HTML.includes('fetchSource'));
  assert.ok(PANEL_HTML.includes('mp-library'), '自动化观影演员库在');
});

test('播放浏览量：浏览单独计app榜只回聚合不带线路种子', () => {
  let board = {};
  const play = { actresses: [{ name: '波多野結衣' }],
    work: { code: 'IPX-001', title: '作品一',
      play_url: 'https://cdn/x.m3u8', headers: { Referer: 'https://ref/' } } };
  board = applyWatchReport(board, play, 100);
  board = applyWatchReport(board, { kind: 'browse',
    actresses: [{ name: '波多野結衣' }, { name: '三上悠亜' }],
    work: { code: 'IPX-001', title: '作品一',
      play_url: 'https://evil/y.m3u8' } }, 200);
  board = applyWatchReport(board, { kind: 'browse',
    actresses: [{ name: '三上悠亜' }],
    work: { code: 'SSIS-002', title: '作品二' } }, 300);
  const app = watchRankAppView(board);
  // 两人合计同为 2，最近有量者在前。
  assert.equal(app.actresses[0].name, '三上悠亜');
  assert.equal(app.actresses[1].name, '波多野結衣');
  assert.deepEqual(
    [app.actresses[1].play_count, app.actresses[1].browse_count,
      app.actresses[1].total], [1, 1, 2]);
  assert.equal(app.works[0].code, 'IPX-001');
  assert.equal(app.works[0].total, 2);
  assert.equal('play_url' in app.works[0], false, 'app榜不带播放线路');
  assert.equal('headers' in app.works[0], false, 'app榜不带请求头');
  assert.equal(app.actresses.length, 2, '种子不进app榜冒充播放量');
  // 浏览上报不覆盖真播成的线路，面板仍能播。
  assert.equal(watchRankView(board).works[0].play_url,
    'https://cdn/x.m3u8');
  assert.ok(PANEL_HTML.includes("page === 'mp' ? 'mp-library' : 'site-list'"),
    '播放器卡搬到当前页');
});

test('zaka每日补给：菜单按钮邀请链接预填/checkin', async () => {
  assert.equal(ZAKA_CHECKIN_URL,
    'https://t.me/zakadeep_bot?start=ref_gyDBe5Cq&text=%2Fcheckin');
  assert.ok(PANEL_HTML.includes('领取zaka每日补给'), '面板有领取按钮');
  assert.ok(PANEL_HTML.includes(
    'https://t.me/zakadeep_bot?start=ref_gyDBe5Cq&amp;text=%2Fcheckin'),
    '面板按钮带邀请参数并预填/checkin');
  const { env } = await makeEnv();
  const sent = [];
  const deps = { fetch: makeFetch({ sent }), now: () => 1_700_000_000 };
  const priv = (text) => hook({
    message: { text, from: { id: 42, first_name: '小明' },
      chat: { id: 42, type: 'private' } },
  });
  // 私聊底部键盘带领取按键。
  await handleRequest(priv('/menu'), env, deps);
  const keys = sent.at(-1).payload.reply_markup.keyboard.flat();
  assert.ok(keys.some((b) => b.text === '🎁 领取zaka每日补给'),
    '私聊菜单有领取zaka每日补给按键');
  // 点按键回内联 url 按钮，邀请链接+预填 /checkin。
  await handleRequest(priv('🎁 领取zaka每日补给'), env, deps);
  const last = sent.filter((x) => x.url.endsWith('/sendMessage')).at(-1);
  assert.match(last.payload.text, /预填 \/checkin/);
  const btn = last.payload.reply_markup.inline_keyboard.flat()[0];
  assert.equal(btn.url, ZAKA_CHECKIN_URL);
  // /zaka 命令同路。
  await handleRequest(priv('/zaka'), env, deps);
  const last2 = sent.filter((x) => x.url.endsWith('/sendMessage')).at(-1);
  assert.equal(
    last2.payload.reply_markup.inline_keyboard.flat()[0].url,
    ZAKA_CHECKIN_URL);
});

test('db-file 路径白名单只认库文件', () => {
  assert.equal(dbFilePathAllowed('actress_db.exe'), true);
  assert.equal(dbFilePathAllowed('actress-remote/manifest.json'), true);
  assert.equal(dbFilePathAllowed('actress-remote/roster.json.gz'), true);
  assert.equal(dbFilePathAllowed('actress-remote/works/12.json.gz'), true);
  assert.equal(dbFilePathAllowed('actress-remote/actress/large-ab12-3.json.gz'), true);
  assert.equal(dbFilePathAllowed('../secret'), false);
  assert.equal(dbFilePathAllowed('actress-remote/../../etc/passwd'), false);
  assert.equal(dbFilePathAllowed('index.json'), false);
  assert.equal(dbFilePathAllowed(''), false);
});

test('db-file 没凭证不给文件也不碰 GitHub', async () => {
  const { env } = await makeEnv();
  let githubHit = false;
  const fetchImpl = async (url) => {
    if (String(url).includes('api.github.com')) githubHit = true;
    return { status: 200, json: async () => ({}) };
  };
  const res = await handleRequest(req('/api/db-file', {
    device_id: 'hm' + 'a'.repeat(30), credential: 'forged',
    path: 'actress-remote/manifest.json',
  }), env, { fetch: fetchImpl });
  assert.equal(res.status, 403);
  assert.equal((await res.json()).ok, false);
  assert.equal(githubHit, false);
  const badPath = await handleRequest(req('/api/db-file', {
    device_id: 'hm' + 'a'.repeat(30), credential: 'forged', path: '../x',
  }), env, { fetch: fetchImpl });
  assert.equal(badPath.status, 400);
});
