// Vercel Functions 入口：Node req/res ↔ Web Request/Response 适配，
// 业务全走 lib/worker.js（与 CF 版 tools/tg_auth_worker/worker.js
// 同一份代码，scripts/sync_worker.sh 同步，单测守漂移）。
// 路由：vercel.json rewrites 把 /panel /bot /check /bind/claim
// /api/panel /api/reg /api/ping 全指到本函数并带 ?__path=原路径，
// 这里按原路径重建 Request，worker.js 路由表一行不用改。

import { handleRequest } from '../lib/worker.js';
import { makeKv } from '../lib/store.js';

let kvSingleton = null;

export function buildEnv(env = process.env) {
  if (!kvSingleton) kvSingleton = makeKv(env);
  return {
    TG_AUTH: kvSingleton,
    BOT_TOKEN: env.BOT_TOKEN,
    BOT_TOKEN_2: env.BOT_TOKEN_2,
    BOT_USERNAME: env.BOT_USERNAME,
    BOT_USERNAME_2: env.BOT_USERNAME_2,
    SOURCE_KEY: env.SOURCE_KEY,
    SIGNING_KEY_JWK: env.SIGNING_KEY_JWK,
    WEBHOOK_SECRET: env.WEBHOOK_SECRET,
    WEBHOOK_SECRET_2: env.WEBHOOK_SECRET_2,
    CHAT_ID: env.CHAT_ID,
    PANEL_URL: env.PANEL_URL,
    RELEASE_REPO: env.RELEASE_REPO,
    CHANNEL_URL: env.CHANNEL_URL,
    MP_SEARCH_SOURCES: env.MP_SEARCH_SOURCES,
    SITES_JSON: env.SITES_JSON,
    SIGN_PROXY_URL: env.SIGN_PROXY_URL,
    INTERNAL_SECRET: env.INTERNAL_SECRET,
    BUILD_INTERNAL_SECRET: env.BUILD_INTERNAL_SECRET,
    GH_BUILD_TOKEN: env.GH_BUILD_TOKEN,
    DB_REPO: env.DB_REPO,
    DB_GH_TOKEN: env.DB_GH_TOKEN,
    BUILD_REF: env.BUILD_REF,
    BUILD_REPO: env.BUILD_REPO,
    BOT_TOKEN_ALT: env.BOT_TOKEN_ALT,
    CREDENTIAL_PUBLIC_KEYS_JWK: env.CREDENTIAL_PUBLIC_KEYS_JWK,
    FEEDBACK_ADMIN_TOKEN: env.FEEDBACK_ADMIN_TOKEN,
    LINE_CF_URL: env.LINE_CF_URL,
    LINE_DOWNLOAD_URL: env.LINE_DOWNLOAD_URL,
    LINE_VERCEL_URL: env.LINE_VERCEL_URL,
    PRESET_DRAW: env.PRESET_DRAW,
    BG_DELAY: env.BG_DELAY,
    PROXY_TO: env.PROXY_TO,
  };
}

async function readBody(req) {
  const chunks = [];
  for await (const chunk of req) chunks.push(chunk);
  return Buffer.concat(chunks);
}

export default async function handler(req, res) {
  const host = req.headers.host || 'localhost';
  const incoming = new URL(req.url, `https://${host}`);
  const path = incoming.searchParams.get('__path') || incoming.pathname;
  incoming.searchParams.delete('__path');
  const query = incoming.searchParams.toString();
  const headers = new Headers();
  for (const [k, v] of Object.entries(req.headers)) {
    if (Array.isArray(v)) v.forEach((item) => headers.append(k, item));
    else if (v != null) headers.set(k, v);
  }
  const method = req.method || 'GET';
  const body = method === 'GET' || method === 'HEAD'
    ? undefined
    : await readBody(req);
  const request = new Request(
    `https://${host}${path}${query ? `?${query}` : ''}`, {
    method,
    headers,
    body: body && body.length ? body : undefined,
  });
  // 签到卡 60 秒自动删的后台通道：Vercel request-context 的
  // waitUntil（@vercel/functions 同款入口，不引新依赖）；拿不到
  // 就传 null，worker 靠待删队列+后续请求顺带清补删。
  const waitUntil = globalThis[Symbol.for('@vercel/request-context')]
    ?.get?.()?.waitUntil;
  const response = await handleRequest(request, buildEnv(), {
    waitUntil: typeof waitUntil === 'function' ? waitUntil : null,
  });
  res.statusCode = response.status;
  response.headers.forEach((v, k) => res.setHeader(k, v));
  // 流式回包：个人版 APK 约 90MB，整包 arrayBuffer 进内存会爆
  // 函数内存/超时；有 body 就逐块 pipe，小响应同样适用。
  if (response.body) {
    const reader = response.body.getReader();
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!res.write(Buffer.from(value))) {
        await new Promise((resolve) => res.once('drain', resolve));
      }
    }
    res.end();
  } else {
    res.end(Buffer.from(await response.arrayBuffer()));
  }
}
