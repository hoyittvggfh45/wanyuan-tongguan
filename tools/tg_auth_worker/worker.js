// TG 鉴权 Worker（2026-12-12 定版；12-13 用户令：查群号即可，无需关注频道）。
//
// 唯一鉴权：原签名鉴权链（仓库 feed.txt → CF hmauth → 24h 缓存）
// 已整项移除。流程：用户私聊机器人要一次性注册 ID（在鸿蒙群内才发，无需关注频道）
// → 回软件填 ID → 本 Worker 校验绑定 device ↔ tg → 下发签名凭证
// + 内置源密钥。未验证软件 2 分钟退出（壳侧），退群拿不到续期。
//
// 机器人面板：按钮面板（/start 欢迎语+内联按钮）与 Mini App
// 网页面板（GET /panel，鸿蒙视界面板）并存——按钮管要注册 ID/
// 查状态/说明，Mini App 管我的绑定/观看排行/软件下载三页签，
// 菜单按钮打开面板（setChatMenuButton 部署侧执行，见 README）。
//
// 密钥只放 Worker secret，绝不进仓、绝不进包：
//   BOT_TOKEN / SOURCE_KEY / SIGNING_KEY_JWK / WEBHOOK_SECRET
// 新机器人注册路（2026-12-13 用户令「使用另一个机器人做新的注册」，
// 旧机器人面板残留旧按钮恒 1027）：BOT_TOKEN_2 / BOT_USERNAME_2 /
// WEBHOOK_SECRET_2 可选，配了才启用 /bot2；与旧机器人共用同一
// 存储/绑定/预设池，initData 双 token 验签，查群双机器人互备。
//
// 接口：
//   POST /bind/claim {device_id, reg_id} → {in_group, credential?, source_key?}
//   POST /bind/claim-package {device_id, package_token} → 个人包免输入绑定
//   GET  /dl/pkg?t=<下载令牌> → 注入个人标识的安装包（流式）
//   POST /check      {device_id}         → {in_group, credential?, source_key?}
//   POST /bot        Telegram webhook（secret 头校验；消息+callback_query）
//   POST /bot2       新机器人 webhook（同上，回复走新机器人）
//   GET  /panel      Mini App 面板页（鸿蒙视界面板）
//   POST /api/panel  {initData}          → 面板数据（initData HMAC 验签）
//   POST /api/reg    {initData}          → 面板内要注册 ID
//   POST /api/checkin {initData}         → 面板签到保活（连签/积分/等级/榜）
//   POST /api/checkin-exchange {initData,days,request_id}
//        → 面板积分兑换保活天数（24积分=1天，档位1/7/30天）
//   POST /api/app-checkin-exchange {device_id,credential,days,request_id}
//        → app内积分兑换保活天数（同口径）
//   POST /api/app-checkin {device_id,credential} → app 内自动签到
//        （打开软件自动签，验凭证+绑定对账+实时查群，走同一签到主路）
//   POST /api/feedback {initData,text,version?} → 面板个人中心反馈
//   POST /api/detect-log {device_id,credential,log,summary} → 源检测统一日志发机器人
//   POST /api/detect-log-list {limit?,since?} → 管理员只读检测日志（x-feedback-admin-token）
//   POST /api/scrape-notify {device_id,credential,items} → 网盘刮削
//        新入库私发通知（验绑定凭证，机器人私发绑定本人）
//   POST /api/feedback-list {initData?,limit?,since?} → 管理员只读反馈清单
//        （管理员 initData，或 x-feedback-admin-token=FEEDBACK_ADMIN_TOKEN）
//   POST /api/task     {initData,action,...}   → 今日任务/补签/关注/主题
//   POST /api/quiz     {initData,answers}      → 每日答题（3 题）
//   POST /api/mp       {initData,action,...}   → 云端自动化观影
//        （MoviePilot 改 CF 版，2026-12-14 用户令「你改啊」
//        「改成能在 cf 上部署运行」）：搜索聚合/订阅追更/磁力任务
//   POST /api/mp-tasks {device_id,credential,action,...} → 壳拉
//        待离线任务/回报状态（下载落用户已登录网盘离线）
//   GET  /api/ping                       → 线路测速探针
// 旧 /bind/start 发码 + /bind/poll 轮询已下线（壳侧同步改注册 ID）。
//
// 存储：KV 命名空间 TG_AUTH。
//   reg:<ID>       → {tg_id, exp}       一次性注册 ID、24 小时
//   pkgdone:<nonce> → {device_id, tg_id} 个人包令牌已绑回执（同机幂等）
//   regof:<tg_id>  → <ID>               每人同时只留一个有效注册 ID
//   act:<ID>       → {tg_id, device_id} 激活码（Windows 密匙口径
//                    2026-12-18 用户令）：一 TG 号一激活码一设备 ID
//                    三者一一绑定，同设备重装不限次认回旧 ID 自动
//                    写入激活，换设备重绑旧作废，多设备激活拒绝。
//   actof:<tg_id>  → <ID>               每人只留一个激活码
//   device:<id>    → {tg_id, bound_at, last_seen, device_name, activation_id}
//   tg:<tg_id>     → {device_id, bound_at, last_seen, device_name}
//                    一号一设备；已绑定再要注册 ID 须走换设备重绑
//                    （二次确认），发码即作废旧绑定，旧凭证不能续期
//   cache:release  → 最新 Release 缓存（10 分钟，防 GitHub 限流）
//   preset:pool    → {exp, ids:{<ID>:0|tg_id|-1}, assigned:{<ID>:exp}}
//                    预设注册 ID 池 300000 个分片存 preset:meta+preset:shard:<n>；注册时
//                    随机抽一个私发本人，用过作废不重复，未发放不可抢。
//   checkin:<tg_id> → {day, streak, points, balance, keepalive_until,
//                    exchanges, total_days, last_at, name}
//                    points=累计积分（等级/榜），balance=可兑换余额
//                    （存量无balance按points起算），keepalive_until
//                    =兑换保活覆盖到的最后一天（含），覆盖期内
//                    signed_today恒true不盖签到门。
//                    每日签到保活（2026-12-14 用户令）：当天没签到
//                    软件盖提示页去群里签到，签完才进界面；每人每天
//                    只写一次，重复签到读缓存回执不重写不重发群。
//   checkin:board  → {entries:{<tg_id>:{name,points,streak,day}}}
//                    积分榜聚合（只在签到成功时写、留前 100 名）。
//   profile:<tg_id> → {first_at}  首次开户（第一次打开面板落盘）
//   visits         → {day, today, total, ids:[今日已记 tg_id]}
//                    面板访问计数（2026-12-14 面板改版）：每人每天
//                    只记一次、一次一写，重复打开零写不烧额度。
//   certof:<tg_id> → {cert_id, fp, assigned_at}
//                    专属签名证书绑定（2026-12-17 用户令不预设签名、
//                    鉴权 ID 换签名证书 30 万）：机器人分发、一人一
//                    证书绑定 TG 账号，重复领取恒同一张；fp 为壳首次
//                    claim 上报的自身签名指纹，绑定后不一致拒。
//   certowner:<cert_id> → <tg_id>  证书主人（防一证发两人，竞态复核）
//   certpool:next  → 下一张待分发 cert_id（1..300000，超池明示已满）
//   notified:release → {tag, at}  新版群通知已发标记（防重复发同一版）
//   feedback:log   → {items:[{id,tg_id,name,username,text,photo_file_id,
//                    version,device,source,at}]}  用户反馈/bug 收集
//                    （2026-12-14 用户令段德收反馈）：只留最近 200 条，
//                    管理员 /bugs 拉清单派工改善；每人每天限 5 条防刷。
//   feedback:pending:<tg_id> → {exp}  点了反馈按钮/发了空 /feedback 后
//                    10 分钟内下一条私聊文字/截图按反馈收。
//   scrape_notify:<tg_id> → {day, count} 入库私发通知日限流账
//   mp:<tg_id>     → {subs:[],tasks:[]} 云端自动化观影订阅/任务
//   mp:index       → [tg_id] 有订阅的用户索引（CF cron 追更用）
//   checkin:pending_delete → [{chat_id, message_id, delete_at, bot}]
//                    签到战绩卡待删队列（2026-12-14 用户令「签到
//                    信息发群里停留60秒自动消失」）：发卡即落队列，
//                    waitUntil 延时删 + 后续请求顺带清过期双保险。

const REG_TTL_SECONDS = 24 * 3600; // 未绑定 ID 有效期 24 小时（2026-12-13 用户令），过期作废；一号只领一个，换 ID 旧报废
// KV 多留 1 小时：过期码能明示 expired、已用码能幂等回放/明示 used，
// 不再和不存在的码混成 invalid（群反馈填了无效分不清原因）。
const REG_KV_TTL_SECONDS = REG_TTL_SECONDS + 3600;
const CREDENTIAL_TTL_SECONDS = 24 * 3600;
// 省额度（2026-12-13 KV 写满定根：免费版 KV 写 1000/日先满，
// Workers 请求/KV 读远未满）：Release 缓存 60 秒一写满流量下
// 1440 写/日自己就能爆，拉长到 10 分钟（≤144 写/日）+ 内存缓存。
const RELEASE_CACHE_SECONDS = 600;
// /check 最近验证落盘节流：此前每次 check 写 device+tg 两次，
// 是写额度主耗之一。12 小时才刷新一次且只写 tg 一条（面板读它），
// 写失败也不锁已绑定用户（见 /check）。
const LAST_SEEN_WRITE_SECONDS = 12 * 3600;
// 查群正缓存 30 秒（仅 /check 路径）：挡重试风暴的重复
// getChatMember+KV 读；退群主路靠 webhook 删绑定立即失效，
// 注册/claim/面板发码不走缓存、实时查群。
const MEMBER_CACHE_MS = 30 * 1000;
const GROUP_ID_CACHE_MS = 10 * 60 * 1000;
// isolate 内存缓存（按 KV 绑定对象隔离，单测多 env 不串）：
// 群号/查群结果/Release 都不落 KV，不吃写额度。
const groupIdCache = new WeakMap();
const memberCache = new WeakMap();
const releaseMemCache = new WeakMap();
const releaseListMemCache = new WeakMap();
// GitHub 拉取失败负缓存（2026-12-17 群反馈下不了定根）：失败后
// 60 秒内直接回旧缓存/兜底，不再每单现拉锤 GitHub 触发限流
// 自我维持（限流后每单都失败、每单都现拉）。
const releaseFailCache = new WeakMap();
const RELEASE_FAIL_CACHE_SECONDS = 60;
// 外部请求超时兜底：TG/GitHub 串行链无超时时一环挂住整接口
// 挂到面板 25 秒 abort 报「接口超时」，其它走缓存接口却正常。
function timeoutSignal(ms) {
  try { return AbortSignal.timeout(ms); } catch (_) { return undefined; }
}
const notifiedMemCache = new WeakMap();
const INITDATA_MAX_AGE_SECONDS = 24 * 3600;
// 面板直达 Vercel（2026-12-13 用户报面板 1027）：CF 额度满时
// tgauth 面板页直接 1027 打不开，菜单/机器人按钮一律指 Vercel。
const DEFAULT_PANEL_URL = 'https://hongmeng-tg-auth.vercel.app/panel';
// env 里残留旧 CF 面板地址一律不认（额度满 1027），强制 Vercel 直达。
function panelUrlOf(env) {
  const u = (env && env.PANEL_URL) || '';
  return u && !u.includes('tgauth.ystv.top') ? u : DEFAULT_PANEL_URL;
}
// 双机器人：旧 @minsaav_bot + 新机器人（BOT_TOKEN_2，待用户
// BotFather 建好给 token 后配 env 启用）。面板 initData 是按
// 打开它的那个机器人 token 签的，验签必须两个都试；回复/查群
// 走收到消息的那个机器人，查群失败再换另一个互备（新机器人
// 还没进鸿蒙群时旧机器人仍能查，不挡注册）。
function botTokensOf(env) {
  return [...new Set([env?.BOT_TOKEN, env?.BOT_TOKEN_2].filter(Boolean))];
}
function botUsernameOf(env) {
  return String(env?.BOT_USERNAME || 'minsaav_bot').replace(/^@/, '');
}
function scopedBotEnv(env, isSecond) {
  if (isSecond) {
    return { ...env, BOT_TOKEN: env.BOT_TOKEN_2,
      BOT_USERNAME: env.BOT_USERNAME_2 || 'wodepachon_bot',
      BOT_TOKEN_ALT: env.BOT_TOKEN };
  }
  return { ...env, BOT_TOKEN_ALT: env.BOT_TOKEN_2 };
}
const DEFAULT_GROUP_URL = 'https://t.me/+KcwQEM-7SqA0M2Rl'; // 鸿蒙群邀请链接
const DEFAULT_RELEASE_REPO = 'hoyittvggfh45/wanyuan-tongguan';

// 2026-12-13（用户报「领取失败，稍后再试」）：CF KV 有每日写入额度，
// 额度满/瞬时抖动时 put 会抛错——以前一路抛到 handleRequest 外面变成
// 500，面板只能显示「领取失败」。改成写失败不炸、由调用处决定降级：
// 凭证下发、check 续期这类写不是为了结果正确性（读到的旧记录照样能
// 签凭证），写失败绝不该让用户用不了。
async function safeGet(env, key) {
  try { return await env.TG_AUTH.get(key); } catch (_) { return null; }
}
async function safePut(env, key, value, opts) {
  try {
    await env.TG_AUTH.put(key, value, opts);
    return true;
  } catch (_) {
    return false;
  }
}

async function safeDelete(env, key) {
  try {
    await env.TG_AUTH.delete(key);
    return true;
  } catch (_) {
    return false;
  }
}

// /check 的 last_seen 刷新节流：软件每隔几分钟就 /check 一次，原来每次
// 写两条 KV，一天下来光刷新就能把免费额度写满。半小时内不重复写，
// 凭证照发（24h 有效，不靠 last_seen）。
const CHECK_TOUCH_SECONDS = 30 * 60;

function json(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      'content-type': 'application/json; charset=utf-8',
      // 面板智能切换鉴权线路：面板页在任一路打开，接口可跨路调
      // Vercel 主/CF 备（预设池只在 Vercel，机器人只抽 TG 版池）。
      'access-control-allow-origin': '*',
      'access-control-allow-methods': 'POST, GET, OPTIONS',
      'access-control-allow-headers': 'content-type',
    },
  });
}

function b64url(bytes) {
  let s = '';
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function randomRegId() {
  // 10 位大写字母+数字，去掉易混字符；一次性、24 小时过期。
  const alphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  const buf = new Uint8Array(10);
  crypto.getRandomValues(buf);
  return [...buf].map((b) => alphabet[b % alphabet.length]).join('');
}

function validDeviceId(id) {
  return typeof id === 'string' && /^[A-Za-z0-9_-]{16,128}$/.test(id);
}

/// 手机 UID 串码打码显示（2026-12-18 用户令：开头和结尾显示、
/// 中间 *）：完整 device_id 服务端绑定记录里有，只回打码版
/// 给面板/机器人，完整串码不下发。
export function maskDeviceUid(id) {
  const s = String(id ?? '');
  if (s.length <= 12) return s ? s.slice(0, 2) + '****' : '';
  return s.slice(0, 6) + '****' + s.slice(-6);
}

function normalizeRegId(id) {
  return typeof id === 'string' ? id.trim().toUpperCase().replace(/[\s-]/g, '') : '';
}

// getChatMember 状态判定：群与频道同口径。
// creator/administrator/member 在；restricted 看 is_member；
// left/kicked 不在。频道订阅者 status=member，同样适用。
export function isInChat(member) {
  if (!member || typeof member.status !== 'string') return false;
  switch (member.status) {
    case 'creator':
    case 'administrator':
    case 'member':
      return true;
    case 'restricted':
      return member.is_member === true;
    default:
      return false;
  }
}

async function tgApi(env, method, payload, fetchImpl) {
  try {
    const res = await fetchImpl(
      `https://api.telegram.org/bot${env.BOT_TOKEN}/${method}`,
      {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(payload),
        signal: timeoutSignal(10000),
      },
    );
    return await res.json();
  } catch (_) {
    // 超时/断连按 TG 调用失败回，调用方走既有失败口径，
    // 不让整接口挂死到面板超时。
    return { ok: false, description: 'tg_api_timeout_or_network' };
  }
}

async function sha256Hex(text) {
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

async function sourceKeyFingerprint(env) {
  const raw = Uint8Array.from(atob(env.SOURCE_KEY), (c) => c.charCodeAt(0));
  const digest = await crypto.subtle.digest('SHA-256', raw);
  return [...new Uint8Array(digest)]
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('')
    .slice(0, 16);
}

async function signCredential(env, payload) {
  const key = await crypto.subtle.importKey(
    'jwk',
    JSON.parse(env.SIGNING_KEY_JWK),
    { name: 'ECDSA', namedCurve: 'P-256' },
    false,
    ['sign'],
  );
  const body = b64url(new TextEncoder().encode(JSON.stringify(payload)));
  const sig = await crypto.subtle.sign(
    { name: 'ECDSA', hash: 'SHA-256' },
    key,
    new TextEncoder().encode(body),
  );
  return `${body}.${b64url(new Uint8Array(sig))}`;
}

// 鸿蒙群号：用户不知群号、只有邀请链接。机器人被拉进鸿蒙群后
// webhook（my_chat_member/群消息）自动识别 chat_id 存 KV
// config:chat_id，鉴权查该群成员。群号未识别一律 fail-closed
// （2026-12-17 核查 C-P1：旧口径未识别全放行，KV 配置丢失/
// 新部署未识别时群外人也能注册绑定）。env.CHAT_ID 是运维显式
// 配置的真群号，KV 缺失时作兜底；两者皆无回 lookup_failed
// 不发码不续期不删绑定，机器人进群识别后自动恢复。空值只
// 缓存 30 秒，识别写入后不被旧空缓存拖 10 分钟。
async function groupChatId(env) {
  const hit = groupIdCache.get(env.TG_AUTH);
  if (hit && Date.now() - hit.at <
      (hit.value ? GROUP_ID_CACHE_MS : 30 * 1000)) return hit.value;
  const value = (await safeGet(env, 'config:chat_id')) ||
    (env.CHAT_ID ? String(env.CHAT_ID) : null);
  groupIdCache.set(env.TG_AUTH, { value, at: Date.now() });
  return value;
}

async function checkMember(env, tgId, fetchImpl, { cachePositive = false } = {}) {
  const chatId = await groupChatId(env);
  if (!chatId) return { ok: false, inGroup: false, status: 'undiscovered' };
  if (cachePositive) {
    const hit = memberCache.get(env.TG_AUTH)?.get(String(tgId));
    if (hit && Date.now() - hit.at < MEMBER_CACHE_MS) return hit.value;
  }
  // TG API 偶发抖动/限流会让整次鉴权报 lookup_failed（用户看到「领取
  // 失败，稍后再试」）。查群成员是幂等只读，失败立刻重试一次即可，
  // 别让一次 5xx 把用户挡在门外。
  let res = await tgApi(
    env,
    'getChatMember',
    { chat_id: chatId, user_id: tgId },
    fetchImpl,
  );
  if (!res.ok) {
    res = await tgApi(
      env,
      'getChatMember',
      { chat_id: chatId, user_id: tgId },
      fetchImpl,
    );
  }
  // 双机器人互备：本机器人查不到（还没进群/被移出）换另一个查，
  // 任一查到即认；两个都查不到才 lookup_failed。
  const altToken = env.BOT_TOKEN_ALT ||
    (env.BOT_TOKEN_2 && env.BOT_TOKEN_2 !== env.BOT_TOKEN
      ? env.BOT_TOKEN_2 : null);
  if (!res.ok && altToken && altToken !== env.BOT_TOKEN) {
    res = await tgApi(
      { ...env, BOT_TOKEN: altToken },
      'getChatMember',
      { chat_id: chatId, user_id: tgId },
      fetchImpl,
    );
  }
  if (!res.ok) return { ok: false, inGroup: false };
  const value = { ok: true, inGroup: isInChat(res.result), status: res.result?.status, user: res.result?.user || null };
  if (cachePositive && value.inGroup) {
    let perKv = memberCache.get(env.TG_AUTH);
    if (!perKv) { perKv = new Map(); memberCache.set(env.TG_AUTH, perKv); }
    perKv.set(String(tgId), { value, at: Date.now() });
  }
  return value;
}

async function issueUnlock(env, deviceId, tgId, now, fetchImpl = fetch) {
  // 2026-12-13 迁 Vercel 混合口径：SIGNING_KEY_JWK/SOURCE_KEY 只在
  // CF secret 里读不出来、壳内嵌公钥验签换钥必断旧版。Vercel 版
  // （面板/注册/存储，节流全保留）签凭证时代理回 CF 内部端点
  // /internal/issue，CF 只签名不写 KV（写额度不再卡注册）。
  // CF 版不设 SIGN_PROXY_URL，走本地签名原路。
  if (env.SIGN_PROXY_URL && env.INTERNAL_SECRET) {
    const res = await fetchImpl(env.SIGN_PROXY_URL, {
      method: 'POST',
      headers: {
        'content-type': 'application/json',
        'x-internal-secret': env.INTERNAL_SECRET,
        'user-agent': 'hongmeng-vercel/1.0',
      },
      body: JSON.stringify({ device_id: deviceId, tg_id: tgId }),
    });
    const data = await res.json().catch(() => null);
    if (!res.ok || !data?.credential) {
      throw new Error(`sign proxy failed: ${res.status}`);
    }
    return data;
  }
  const exp = now() + CREDENTIAL_TTL_SECONDS;
  const credential = await signCredential(env, {
    tg_id: tgId,
    device_id: deviceId,
    exp,
    key_fp: await sourceKeyFingerprint(env),
  });
  return {
    in_group: true,
    tg_id: tgId,
    credential,
    source_key: env.SOURCE_KEY,
    expires_at: exp,
  };
}


// ---------------------------------------------------------------------------
// 个人分发包（2026-12-16 用户令，照录屏个人版分发）：用户点下载 →
// 机器人查在鸿蒙群 → 同意须知 → 服务端签个人令牌 → 下载端点把
// 令牌注入基础 APK 的 Signing Block 自定义对（Walle 同理，v2/v3
// 签名不失效不用重签）流式下发 → 壳首启读标识 claim 自动绑设备
// 免输入。基础包每版构建成功上传频道 https://t.me/hmsjjq 并挂
// GitHub Release，注入取 Release 基础包（频道包同版同签）。
// 一号一设备口径不变：个人包只能绑未绑定账号或已绑定的同一台
// 设备；已绑他机 claim 明示 already_bound，换设备走机器人二次
// 确认后重新下载。令牌一次性 nonce，绑过后他机重放明示已用；
// 转发个人包等同转发注册 ID，绑后即失效。下载链接令牌 2 小时，
// 包内令牌 30 天（下好晚点装也能免输入，claim 时仍查在群）。
const PACKAGE_AUTH_BLOCK_ID = 0x48534a51; // 'HSJQ'，与壳 package_auth.dart 一致
const PACKAGE_TOKEN_TTL_SECONDS = 30 * 24 * 3600;
const DL_TOKEN_TTL_SECONDS = 2 * 3600;
const APK_SIG_BLOCK_MAGIC = 'APK Sig Block 42';

function randomNonce() {
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  return [...bytes].map((b) => b.toString(16).padStart(2, '0')).join('');
}

// ---------------------------------------------------------------------------
// 专属签名证书分发（2026-12-17 用户令）：不预设签名（摘领取选签名
// 步），基础包未签名；鉴权 ID 换成签名证书 30 万，机器人分发签名、
// 证书绑定 TG ID，领取注入后用本人证书签名私发。一人一证书：已有
// certof 直接回原号（重复领取恒同一张、以后可覆盖装保留数据），
// 没有才从 certpool:next 顺序取号。KV 无 CAS，并发竞态靠
// certowner 复核：先占 owner、推进计数器、读回 owner 不是本人说明
// 被并发领取抢先写入，换下一号重试（上限 CERT_ASSIGN_MAX_ATTEMPTS
// 次，超了明示失败不发重复证）。池满抛 cert_pool_exhausted 明示。
const CERT_POOL_SIZE = 300000;
const CERT_ASSIGN_MAX_ATTEMPTS = 32;

function validCertId(v) {
  const n = Number(v);
  return Number.isInteger(n) && n >= 1 && n <= CERT_POOL_SIZE ? n : null;
}

async function readCertOf(env, tgId) {
  try {
    const rec = JSON.parse(await safeGet(env, `certof:${tgId}`) || 'null');
    const certId = validCertId(rec?.cert_id);
    if (!certId) return null;
    return {
      cert_id: certId,
      fp: typeof rec.fp === 'string' && rec.fp.trim() ? rec.fp.trim() : null,
      assigned_at: Number(rec.assigned_at) || null,
    };
  } catch (_) { return null; }
}

/// 推进证书计数器到 next+1；并发已推进更远不写回去（防倒退
/// 重发）。回写是否成功（已更远算成功）。
async function advanceCertPool(env, next) {
  const cur = Number(await safeGet(env, 'certpool:next'));
  if (Number.isInteger(cur) && cur > next) return true;
  return safePut(env, 'certpool:next', String(next + 1));
}

/// 分发/回读本人专属证书。now 可选（秒级函数，单测注入）。
export async function assignCert(env, tgId, now) {
  const nowSec = typeof now === 'function'
    ? now : () => Math.floor(Date.now() / 1000);
  for (let attempt = 0; attempt < CERT_ASSIGN_MAX_ATTEMPTS; attempt++) {
    const existing = await readCertOf(env, tgId);
    if (existing) return existing;
    const rawNext = await safeGet(env, 'certpool:next');
    let next = Number(rawNext);
    if (!Number.isInteger(next) || next < 1) next = 1;
    if (next > CERT_POOL_SIZE) throw new Error('cert_pool_exhausted');
    // 计数器落后于已占号（竞态/旧数据）：该号已有人，推进计数器
    // 跳过，绝不把同一张证发给第二个人。
    const owner = await safeGet(env, `certowner:${next}`);
    if (owner !== null && owner !== undefined && owner !== '') {
      if (String(owner) === String(tgId)) {
        // 上次分发写了 owner 没写成 certof：补写回读，不换号。
        const rec = { cert_id: next, fp: null, assigned_at: nowSec() };
        if (!await safePut(env, `certof:${tgId}`, JSON.stringify(rec))) {
          throw new Error('cert_assign_failed');
        }
        if (!await advanceCertPool(env, next)) {
          throw new Error('cert_assign_failed');
        }
        return rec;
      }
      await advanceCertPool(env, next);
      continue;
    }
    // 占号三键：owner 先占、计数器推进、certof 落绑；写后读回
    // owner 复核，不是本人即竞态输了，换下一号重试且不留 certof。
    if (!await safePut(env, `certowner:${next}`, String(tgId))) {
      throw new Error('cert_assign_failed');
    }
    if (!await advanceCertPool(env, next)) {
      throw new Error('cert_assign_failed');
    }
    if (String(await safeGet(env, `certowner:${next}`)) !== String(tgId)) {
      continue;
    }
    // 同一 TG 并发领取可能已绑另一张：以先落绑的为准，本号作废
    // 不复用（owner 仍记本人，池里少一张不重发）。
    const raced = await readCertOf(env, tgId);
    if (raced) return raced;
    const rec = { cert_id: next, fp: null, assigned_at: nowSec() };
    if (!await safePut(env, `certof:${tgId}`, JSON.stringify(rec))) {
      throw new Error('cert_assign_failed');
    }
    // 落绑后再复核 owner 与 certof：owner 被并发覆盖则撤掉本条
    // certof 换下一号；certof 被同号并发写成别的号以那条为准。
    if (String(await safeGet(env, `certowner:${next}`)) !== String(tgId)) {
      const cur = await readCertOf(env, tgId);
      if (cur?.cert_id === next) await safeDelete(env, `certof:${tgId}`);
      continue;
    }
    const saved = await readCertOf(env, tgId);
    if (saved) return saved;
  }
  throw new Error('cert_assign_conflict');
}

/// 壳上报签名指纹归一：hex64 口径去分隔符小写比对；非 hex 原样
/// 去空白。首次绑定存归一值，后续同证不同写法不误拒。
function normalizeCertFp(fp) {
  const t = String(fp ?? '').trim();
  const hex = t.replace(/[:\s-]/g, '').toLowerCase();
  return /^[0-9a-f]{32,}$/.test(hex) ? hex : t;
}

/// 签个人包令牌 + 下载链接令牌。Vercel 版签名钥在 CF 时经
/// /internal/issue kind=pkg_sign 代理签（同 issueUnlock 口径）。
async function issuePackageTokens(env, tgId, release, now, fetchImpl) {
  const ver = release?.tag ?? null;
  const apkUrl = release?.apk?.url ?? null;
  const apkName = release?.apk?.name ?? 'hongmeng.apk';
  const device = release?.device ?? 'phone';
  const arch = release?.arch ?? 'arm64-v8a';
  const certId = validCertId(release?.cert_id);
  if (env.SIGN_PROXY_URL && env.INTERNAL_SECRET) {
    const res = await fetchImpl(env.SIGN_PROXY_URL, {
      method: 'POST',
      headers: {
        'content-type': 'application/json',
        'x-internal-secret': env.INTERNAL_SECRET,
        'user-agent': 'hongmeng-vercel/1.0',
      },
      body: JSON.stringify({
        kind: 'pkg_sign', tg_id: tgId, ver, apk_url: apkUrl,
        apk_name: apkName, device, arch,
        ...(certId ? { cert_id: certId } : {}),
      }),
    });
    const data = await res.json().catch(() => null);
    if (!res.ok || !data?.package_token || !data?.dl_token) {
      throw new Error(`pkg sign proxy failed: ${res.status}`);
    }
    return data;
  }
  const nonce = randomNonce();
  const exp = now() + PACKAGE_TOKEN_TTL_SECONDS;
  const packageToken = await signCredential(env, {
    kind: 'pkg', tg_id: tgId, nonce, ver, device, arch, exp,
    ...(certId ? { cert_id: certId } : {}),
  });
  const dlToken = await signCredential(env, {
    kind: 'dl', tg_id: tgId, nonce, ver, device, arch, apk_url: apkUrl,
    apk_name: apkName, package_token: packageToken, pkg_exp: exp,
    exp: now() + DL_TOKEN_TTL_SECONDS,
  });
  return { package_token: packageToken, dl_token: dlToken, nonce, pkg_exp: exp };
}

// ---------------------------------------------------------------------------
// 云端动态构建最后一步（2026-12-16 用户令）：已修复更新完的版本先
// 云端构建到最后一步停住——基础包只进草稿 Release 不公开发布、
// 不发频道；等用户私聊机器人领取时，先把鉴权 ID 绑定用户，再由
// 机器人把鉴权推云构建（GitHub Actions personal-package.yml）最后
// 一步注入生成个人安装包，云端用本地 Bot API 把文件本体私发本人，
// 不发下载链接。任务存 KV buildjob:<task_id>，云端凭
// INTERNAL_SECRET 拉任务（鉴权 payload 不进 workflow inputs，
// 不在 Actions 页面露面），发完回 /internal/build-done 清任务。
// 派发需 env.GH_BUILD_TOKEN（Actions 写 + 草稿 Release 读）；
// 没配/派发失败明示生成失败，绝不退链接/普通包（不能漏）。
const BUILD_JOB_TTL_SECONDS = 2 * 3600;

async function createPersonalBuildJob(env, fetchImpl, now, tgId, chatId, rel, taskId) {
  if (!env.GH_BUILD_TOKEN) throw new Error('build_dispatch_unconfigured');
  // 先分发专属签名证书绑 TG（一人一证书、重复领取同一张，池满
  // 明示抛错不发包），再签个人令牌（nonce 一次性、绑 TG 号+证书）。
  const cert = await assignCert(env, tgId, now);
  const tokens = await issuePackageTokens(
    env, tgId, { ...rel, cert_id: cert.cert_id }, now, fetchImpl);
  const payloadText = JSON.stringify({
    v: 2,
    token: tokens.package_token,
    tg: tgId,
    ver: rel.tag ?? null,
    cert_id: cert.cert_id,
    exp: tokens.pkg_exp ?? (now() + PACKAGE_TOKEN_TTL_SECONDS),
  });
  // 预设频道基础包（2026-12-17 用户令改频道取包注入）：构建完
  // 加密件发预设频道并登记 message_id，领取时从频道取密文解密
  // 注入，不走云构建排队串行；没登记的旧版回落草稿基础包。
  let base = null;
  try {
    base = JSON.parse(await safeGet(env,
      `basepkg:${rel.tag}:${rel.apk?.name ?? 'hongmeng.apk'}`) || 'null');
  } catch (_) {}
  const job = {
    base_msg_id: base?.msg_id ?? null,
    base_sha256: base?.sha256 ?? null,
    base_size: base?.size ?? null,
    task_id: taskId,
    tg_id: tgId,
    chat_id: chatId,
    tag: rel.tag,
    device: rel.device ?? 'phone',
    arch: rel.arch ?? 'arm64-v8a',
    cert_id: cert.cert_id,
    apk_name: rel.apk?.name ?? 'hongmeng.apk',
    apk_url: rel.apk?.url ?? null,
    payload_text: payloadText,
    caption: `鸿蒙视界 ${rel.tag} · ${dlDeviceLabel(rel.device)} · ${rel.arch} · 专属签名证书 #${cert.cert_id}\n` +
      '个人版本：机器人分发你的专属签名证书，一人一证书绑定TG账号，' +
      '用你的证书签名注入，一人一包勿转发，转发装不上你的账号。' +
      '\n签名口径：本人证书包覆盖装不上官方签名旧版，须先卸载旧版' +
      '再装、数据不保留；以后领取同一证书可覆盖装保留数据。' +
      packageShellNote(rel.tag) +
      (rel.notes ? `\n\n更新要点：\n${rel.notes}` : ''),
    created_at: now(),
    exp: now() + BUILD_JOB_TTL_SECONDS,
  };
  const wrote = await safePut(env, `buildjob:${taskId}`,
    JSON.stringify(job), { expirationTtl: BUILD_JOB_TTL_SECONDS });
  if (!wrote) throw new Error('build_job_store_failed');
  // 真排队在机器人侧（2026-12-17 定根）：GitHub concurrency 组
  // 只留一个 running + 一个 pending，新单进来会把 pending 单
  // 直接 cancelled——00:15 限流解除后 45 单成功 14、取消 31，
  // 被取消的人没反应不发包。改成 KV 队列一个一个派发，上一单
  // build-done 回执后才派下一单，排队单不丢。
  await enqueueBuildTask(env, taskId);
  await pumpBuildQueue(env, fetchImpl, now);
  return job;
}

const BUILD_ACTIVE_STALE_SECONDS = 45 * 60;
// 并行吐包上限（2026-12-17 用户令频道取包不排队）：一个一个串行
// 每单约 3 分钟，81 单排到天亮。原最多 6 单并行派发，实测 6 单
// 同秒登录机器人互撞 FloodWait，成功单 11-14 分钟、任务
// 2342fde0 单 30 分钟包没到、多单 in_progress 堆积；改最多 3 单
// 并行+云端登录错峰，超出才排队，吐包反而快。
const BUILD_MAX_PARALLEL = 3;

async function readBuildActives(env, now) {
  let list = [];
  try {
    list = JSON.parse(await safeGet(env, 'buildactives') || '[]');
  } catch (_) {}
  if (!Array.isArray(list)) list = [];
  // 兼容旧单 active 键（串行版遗留）。
  try {
    const old = JSON.parse(await safeGet(env, 'buildactive') || 'null');
    if (old?.task_id && !list.some((a) => a.task_id === old.task_id)) {
      list.push(old);
    }
  } catch (_) {}
  return list.filter((a) => a?.task_id &&
    now() - (a.since ?? 0) < BUILD_ACTIVE_STALE_SECONDS);
}

async function writeBuildActives(env, list) {
  await safePut(env, 'buildactives', JSON.stringify(list),
    { expirationTtl: 3600 });
  await safeDelete(env, 'buildactive');
}

async function readBuildQueue(env) {
  try {
    const raw = await safeGet(env, 'buildqueue');
    const q = raw ? JSON.parse(raw) : [];
    return Array.isArray(q) ? q.filter((x) => /^[0-9a-f]{8}$/.test(x)) : [];
  } catch (_) { return []; }
}

async function enqueueBuildTask(env, taskId) {
  const q = await readBuildQueue(env);
  if (!q.includes(taskId)) q.push(taskId);
  await safePut(env, 'buildqueue', JSON.stringify(q),
    { expirationTtl: 6 * 3600 });
}

async function dispatchBuildTask(env, fetchImpl, taskId) {
  const repo = env.BUILD_REPO || env.RELEASE_REPO || DEFAULT_RELEASE_REPO;
  let res;
  try {
    res = await fetchImpl(
    `https://api.github.com/repos/${repo}/actions/workflows/` +
      'personal-package.yml/dispatches',
    {
      method: 'POST',
      headers: {
        authorization: `Bearer ${env.GH_BUILD_TOKEN}`,
        accept: 'application/vnd.github+json',
        'x-github-api-version': '2022-11-28',
        'user-agent': 'hongmeng-tg-auth-worker',
        'content-type': 'application/json',
      },
      body: JSON.stringify({
        ref: env.BUILD_REF || 'main',
        inputs: { task_id: taskId },
      }),
      signal: timeoutSignal(10000),
    },
    );
  } catch (_) {
    // 派发超时/断连按派发失败回，pump 把本单回队首等重试，
    // 不抛错丢单、不让领取接口挂死。
    return false;
  }
  return res.status === 204;
}

// 救回孤儿单：被 concurrency 取消/派发丢失的 buildjob 还在 KV
// 里（没人回 build-done 清），扫出来按创建时间重新入队。
// 节流 60 秒，ping/新单/build-done 顺带触发，不用人工干预。
async function rescueOrphanBuildJobs(env, now) {
  const last = Number(await safeGet(env, 'buildrescue:last')) || 0;
  if (now() - last < 60) return;
  await safePut(env, 'buildrescue:last', String(now()),
    { expirationTtl: 3600 });
  let keys = [];
  try {
    if (env.TG_AUTH.scan) {
      let cursor = 0;
      do {
        const page = await env.TG_AUTH.scan(cursor, 'buildjob:*');
        keys.push(...(page.keys ?? []));
        cursor = page.cursor;
      } while (cursor);
    } else if (env.TG_AUTH.list) {
      const page = await env.TG_AUTH.list({ prefix: 'buildjob:' });
      keys = (page.keys ?? []).map((k) => k.name ?? k);
    }
  } catch (_) { return; }
  if (!keys.length) return;
  const q = await readBuildQueue(env);
  const activeIds = new Set(
    (await readBuildActives(env, now)).map((a) => a.task_id));
  const orphans = [];
  for (const key of keys) {
    const taskId = String(key).slice('buildjob:'.length);
    if (!/^[0-9a-f]{8}$/.test(taskId)) continue;
    if (q.includes(taskId) || activeIds.has(taskId)) continue;
    try {
      const job = JSON.parse(await safeGet(env, key) || 'null');
      if (job) orphans.push(job);
    } catch (_) {}
  }
  orphans.sort((a, b) => (a.created_at ?? 0) - (b.created_at ?? 0));
  for (const job of orphans) {
    // 排队久了别过期：续期任务（payload 令牌 30 天不受影响）。
    job.exp = now() + 3 * 3600;
    await safePut(env, `buildjob:${job.task_id}`, JSON.stringify(job),
      { expirationTtl: 3 * 3600 });
    q.push(job.task_id);
  }
  if (orphans.length) {
    await safePut(env, 'buildqueue', JSON.stringify(q),
      { expirationTtl: 6 * 3600 });
  }
}

async function pumpBuildQueue(env, fetchImpl, now) {
  if (!env.GH_BUILD_TOKEN) return;
  await rescueOrphanBuildJobs(env, now);
  const actives = await readBuildActives(env, now);
  const q = await readBuildQueue(env);
  while (q.length && actives.length < BUILD_MAX_PARALLEL) {
    const taskId = q.shift();
    const raw = await safeGet(env, `buildjob:${taskId}`);
    if (!raw) continue;
    let job;
    try { job = JSON.parse(raw); } catch (_) { continue; }
    // 同人重复领取只吐最后一单：没收到包的人会反复点，队列里
    // 同 tg 还有更新的单时本单跳过删掉，免排队吐重复包。
    let superseded = false;
    for (const laterId of q) {
      try {
        const later = JSON.parse(
          await safeGet(env, `buildjob:${laterId}`) || 'null');
        if (later && job.tg_id && later.tg_id === job.tg_id) {
          superseded = true;
          break;
        }
      } catch (_) {}
    }
    if (superseded) {
      await safeDelete(env, `buildjob:${taskId}`);
      continue;
    }
    if (!(job.exp > now())) {
      job.exp = now() + 3 * 3600;
      await safePut(env, `buildjob:${taskId}`, JSON.stringify(job),
        { expirationTtl: 3 * 3600 });
    }
    actives.push({ task_id: taskId, since: now() });
    await writeBuildActives(env, actives);
    await safePut(env, 'buildqueue', JSON.stringify(q),
      { expirationTtl: 6 * 3600 });
    if (await dispatchBuildTask(env, fetchImpl, taskId)) continue;
    // 派发失败：清 active，本单回队首等下次 pump（ping/新单顺带
    // 重试），不丢单、不发普通包。
    actives.pop();
    await writeBuildActives(env, actives);
    q.unshift(taskId);
    await safePut(env, 'buildqueue', JSON.stringify(q),
      { expirationTtl: 6 * 3600 });
    return;
  }
  await writeBuildActives(env, actives);
  await safePut(env, 'buildqueue', JSON.stringify(q),
    { expirationTtl: 6 * 3600 });
}

/// 验服务端签名令牌（凭证/个人包/下载链接同格式 body.sig，
/// 双公钥任一验通；env 可覆盖公钥表供单测/轮换）。
async function verifySignedPayload(env, token, now,
  { allowExpired = false } = {}) {
  if (typeof token !== 'string') return null;
  const dot = token.lastIndexOf('.');
  if (dot <= 0) return null;
  const bodyPart = token.slice(0, dot);
  let payload;
  let sig;
  try {
    payload = JSON.parse(new TextDecoder().decode(b64urlDecode(bodyPart)));
    sig = b64urlDecode(token.slice(dot + 1));
  } catch (_) { return null; }
  if (!payload?.tg_id || (!allowExpired && !(payload.exp > now()))) {
    return null;
  }
  let keys = CREDENTIAL_PUBLIC_KEYS;
  if (env.CREDENTIAL_PUBLIC_KEYS_JWK) {
    try { keys = JSON.parse(env.CREDENTIAL_PUBLIC_KEYS_JWK); } catch (_) {}
  }
  for (const jwk of keys) {
    try {
      const key = await crypto.subtle.importKey(
        'jwk', jwk, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);
      const ok = await crypto.subtle.verify(
        { name: 'ECDSA', hash: 'SHA-256' }, key, sig,
        new TextEncoder().encode(bodyPart));
      if (ok) return payload;
    } catch (_) {}
  }
  return null;
}

/// 个人包 claim：验令牌 → 查在群 → 证书对账 → 一号一设备门 →
/// 绑设备发凭证。同设备重放幂等补发（响应丢失/覆盖装重开），
/// 他机重放明示已用。证书对账（2026-12-17）：令牌带 cert_id 时
/// 须与 certof 绑定一致；壳上报 cert_fp 时 certof.fp 为空首次
/// 绑定写入、不一致拒 cert_mismatch；旧令牌无 cert_id 照旧放行。
async function claimPackage(env, body, now, fetchImpl) {
  const payload = await verifySignedPayload(env, body.package_token, now);
  if (!payload || payload.kind !== 'pkg' || !payload.nonce) {
    // 过期与伪造分开明示：能解出 exp 且已过期的报过期。
    let expired = false;
    try {
      const p = JSON.parse(new TextDecoder().decode(
        b64urlDecode(String(body.package_token ?? '').split('.')[0])));
      expired = p?.kind === 'pkg' && !(p.exp > now());
    } catch (_) {}
    return { in_group: false, reason: expired ? 'expired_package' : 'invalid_package' };
  }
  const tgId = payload.tg_id;
  const member = await checkMember(env, tgId, fetchImpl);
  if (!member.ok) return { in_group: false, reason: 'lookup_failed' };
  if (!member.inGroup) return { in_group: false, reason: 'not_member', tg_id: tgId };
  // 证书对账：payload.cert_id 存在须与机器人分发绑定一致，
  // 对不上（转发包/换证/伪造）明示 cert_mismatch 不绑设备。
  const hasCertId = payload.cert_id !== undefined &&
    payload.cert_id !== null && payload.cert_id !== '';
  const certRec = (hasCertId || body.cert_fp)
    ? await readCertOf(env, tgId) : null;
  if (hasCertId && certRec?.cert_id !== validCertId(payload.cert_id)) {
    return { in_group: false, reason: 'cert_mismatch', tg_id: tgId };
  }
  const reportedFp = typeof body.cert_fp === 'string' && body.cert_fp.trim()
    ? normalizeCertFp(body.cert_fp) : null;
  if (reportedFp && certRec?.fp &&
      normalizeCertFp(certRec.fp) !== reportedFp) {
    return { in_group: false, reason: 'cert_mismatch', tg_id: tgId };
  }
  // 首次 fp 绑定延到设备门过后才写（防转发包抢先毒化指纹）；
  // 无 certof 的旧令牌不绑 fp 照旧放行。
  const bindCertFp = async () => {
    if (!reportedFp || !certRec || certRec.fp) return true;
    return safePut(env, `certof:${tgId}`, JSON.stringify({
      cert_id: certRec.cert_id, fp: reportedFp,
      assigned_at: certRec.assigned_at,
    }));
  };
  const doneRaw = await safeGet(env, `pkgdone:${payload.nonce}`);
  if (doneRaw) {
    const done = JSON.parse(doneRaw);
    if (done.device_id !== body.device_id) {
      return { in_group: false, reason: 'used_package', tg_id: tgId };
    }
    if (!await bindCertFp()) {
      return { in_group: false, reason: 'quota_exceeded', tg_id: tgId };
    }
    return withCheckin(env,
      await issueUnlock(env, body.device_id, tgId, now, fetchImpl),
      tgId, now, fetchImpl);
  }
  const bound = await boundRecord(env, tgId);
  if (bound && !boundHasDevice(bound, body.device_id) &&
      boundDevices(bound).length >= MAX_BOUND_DEVICES) {
    return { in_group: false, reason: 'already_bound', tg_id: tgId };
  }
  if (!await bindCertFp()) {
    return { in_group: false, reason: 'quota_exceeded', tg_id: tgId };
  }
  const wrote = await bindDevice(env, body.device_id, tgId, now,
    body.device_name, await deviceSecretHash(body.device_secret),
      body.app_package);
  if (!wrote) return { in_group: false, reason: 'quota_exceeded' };
  await safePut(env, `pkgdone:${payload.nonce}`,
    JSON.stringify({ device_id: body.device_id, tg_id: tgId }),
    { expirationTtl: Math.max(3600, payload.exp - now()) });
  return withCheckin(env,
    await issueUnlock(env, body.device_id, tgId, now, fetchImpl),
    tgId, now, fetchImpl);
}

// --- APK Signing Block 注入（纯字节逻辑，单测覆盖） ---

function readU32(bytes, off) {
  return (bytes[off] | (bytes[off + 1] << 8) | (bytes[off + 2] << 16) |
    (bytes[off + 3] << 24)) >>> 0;
}
function readU64(bytes, off) {
  // APK 尺寸远小于 2^53，Number 精确够用。
  return readU32(bytes, off) + readU32(bytes, off + 4) * 0x100000000;
}
function writeU32(bytes, off, v) {
  bytes[off] = v & 0xff;
  bytes[off + 1] = (v >>> 8) & 0xff;
  bytes[off + 2] = (v >>> 16) & 0xff;
  bytes[off + 3] = (v >>> 24) & 0xff;
}
function writeU64(bytes, off, v) {
  writeU32(bytes, off, v >>> 0);
  writeU32(bytes, off + 4, Math.floor(v / 0x100000000));
}

/// 解析尾部结构：tail 为 APK 最后若干字节，totalSize 全长。
/// 回 {cdOffset, blockStart, blockSize, footerStart, eocdPos,
/// existing:{start,len}|null}；结构不对回 null。
export function parseApkSigningBlock(tail, totalSize) {
  const tailStart = totalSize - tail.length;
  let eocd = -1;
  const minPos = Math.max(0, tail.length - 22 - 65536);
  for (let i = tail.length - 22; i >= minPos; i--) {
    if (readU32(tail, i) === 0x06054b50 &&
        i + 22 + (tail[i + 20] | (tail[i + 21] << 8)) === tail.length) {
      eocd = i;
      break;
    }
  }
  if (eocd < 0) return null;
  const cdOffset = readU32(tail, eocd + 16);
  const footer = cdOffset - 24 - tailStart;
  if (footer < 0 || footer + 24 > tail.length) return null;
  const magic = new TextDecoder().decode(tail.subarray(footer + 8, footer + 24));
  if (magic !== APK_SIG_BLOCK_MAGIC) return null;
  const blockSize = readU64(tail, footer);
  const blockStart = cdOffset - blockSize - 8;
  const pairsStart = blockStart + 8 - tailStart;
  if (pairsStart < 0 || pairsStart > footer) return null;
  let existing = null;
  let pos = pairsStart;
  while (pos + 12 <= footer) {
    const pairLen = readU64(tail, pos);
    if (pairLen < 4 || pos + 8 + pairLen > footer) return null;
    if (readU32(tail, pos + 8) === PACKAGE_AUTH_BLOCK_ID) {
      existing = { start: pos + tailStart, len: 8 + pairLen };
    }
    pos += 8 + pairLen;
  }
  if (pos !== footer) return null;
  return {
    cdOffset,
    blockStart,
    blockSize,
    footerStart: cdOffset - 24,
    eocdPos: eocd + tailStart,
    existing,
  };
}

function packageAuthPair(payloadText) {
  const value = new TextEncoder().encode(payloadText);
  const pair = new Uint8Array(8 + 4 + value.length);
  writeU64(pair, 0, 4 + value.length);
  writeU32(pair, 8, PACKAGE_AUTH_BLOCK_ID);
  pair.set(value, 12);
  return pair;
}

/// 内存版注入（单测/小包）：已有个人对先摘掉再注入新标识，
/// 签名块尺寸与 EOCD 中央目录偏移同步修正。
export function injectPackageAuth(apkBytes, payloadText) {
  let bytes = apkBytes;
  let plan = parseApkSigningBlock(bytes, bytes.length);
  if (!plan) throw new Error('no signing block');
  if (plan.existing) {
    const cut = new Uint8Array(bytes.length - plan.existing.len);
    cut.set(bytes.subarray(0, plan.existing.start), 0);
    cut.set(bytes.subarray(plan.existing.start + plan.existing.len),
      plan.existing.start);
    // 摘对后尺寸/偏移回退，再统一走注入修正。
    const shrink = plan.existing.len;
    writeU64(cut, plan.blockStart, plan.blockSize - shrink);
    writeU64(cut, plan.footerStart - shrink, plan.blockSize - shrink);
    writeU32(cut, plan.eocdPos - shrink + 16, plan.cdOffset - shrink);
    bytes = cut;
    plan = parseApkSigningBlock(bytes, bytes.length);
    if (!plan || plan.existing) throw new Error('strip existing failed');
  }
  const pair = packageAuthPair(payloadText);
  const out = new Uint8Array(bytes.length + pair.length);
  out.set(bytes.subarray(0, plan.footerStart), 0);
  out.set(pair, plan.footerStart);
  out.set(bytes.subarray(plan.footerStart), plan.footerStart + pair.length);
  writeU64(out, plan.blockStart, plan.blockSize + pair.length);
  writeU64(out, plan.footerStart + pair.length, plan.blockSize + pair.length);
  writeU32(out, plan.eocdPos + pair.length + 16, plan.cdOffset + pair.length);
  return out;
}

/// 流式注入：基础包 90MB 不进内存。按 plan 在流经时改三处
/// （块首 size、footer size、EOCD CD 偏移）并在 footer 前插入
/// 个人对；其余字节原样透传。plan.existing 非空时调用方先拒。
export function injectPackageAuthStream(input, plan, payloadText) {
  const pair = packageAuthPair(payloadText);
  const patches = [
    { start: plan.blockStart, bytes: (() => {
      const b = new Uint8Array(8);
      writeU64(b, 0, plan.blockSize + pair.length);
      return b;
    })() },
    { start: plan.footerStart, bytes: (() => {
      const b = new Uint8Array(8);
      writeU64(b, 0, plan.blockSize + pair.length);
      return b;
    })() },
    { start: plan.eocdPos + 16, bytes: (() => {
      const b = new Uint8Array(4);
      writeU32(b, 0, plan.cdOffset + pair.length);
      return b;
    })() },
  ];
  let offset = 0;
  let inserted = false;
  const transform = new TransformStream({
    transform(chunk, controller) {
      let data = chunk instanceof Uint8Array ? chunk : new Uint8Array(chunk);
      // 插入点可能落在 chunk 中间：先切开。
      if (!inserted && offset + data.length >= plan.footerStart) {
        const cut = plan.footerStart - offset;
        const head = data.subarray(0, cut);
        const rest = data.subarray(cut);
        emitPatched(head, offset, patches, controller);
        controller.enqueue(pair);
        inserted = true;
        offset += cut;
        data = rest;
      }
      emitPatched(data, offset, patches, controller);
      offset += data.length;
    },
    flush(controller) {
      if (!inserted) controller.enqueue(pair);
    },
  });
  return input.pipeThrough(transform);
}

function emitPatched(data, offset, patches, controller) {
  if (!data.length) return;
  let out = null;
  for (const patch of patches) {
    const start = Math.max(patch.start, offset);
    const end = Math.min(patch.start + patch.bytes.length, offset + data.length);
    if (start >= end) continue;
    out ??= new Uint8Array(data);
    out.set(patch.bytes.subarray(start - patch.start, end - patch.start),
      start - offset);
  }
  controller.enqueue(out ?? data);
}

/// 个人包下载端点：验下载令牌 → 查在群 → 拉基础包尾部定注入
/// 计划 → 流式注入下发。基础包只认 GitHub Release 地址（令牌
/// 签名内嵌，仍做主机白名单防令牌被换址滥用成代理）。
async function personalApkResponse(env, dlPayload, now, fetchImpl) {
  const apkUrl = dlPayload.apk_url ?? '';
  let host = '';
  try { host = new URL(apkUrl).host; } catch (_) {}
  if (!['github.com', 'objects.githubusercontent.com',
    'release-assets.githubusercontent.com'].includes(host)) {
    return json({ ok: false, reason: 'bad_apk_url' }, 400);
  }
  const member = await checkMember(env, dlPayload.tg_id, fetchImpl);
  if (!member.ok) return json({ ok: false, reason: 'lookup_failed' }, 503);
  if (!member.inGroup) return json({ ok: false, reason: 'not_member' }, 403);
  const payloadText = JSON.stringify({
    v: 1,
    token: dlPayload.package_token,
    tg: dlPayload.tg_id,
    ver: dlPayload.ver ?? null,
    exp: dlPayload.pkg_exp ?? (now() + PACKAGE_TOKEN_TTL_SECONDS),
  });
  const tailRes = await fetchImpl(apkUrl, {
    headers: { range: 'bytes=-1048576', 'user-agent': 'hongmeng-tg-auth-worker' },
  });
  const fileName = String(dlPayload.apk_name ?? 'hongmeng.apk')
    .replace(/[^\w.\-]/g, '_');
  const headers = {
    'content-type': 'application/vnd.android.package-archive',
    'content-disposition': `attachment; filename="${fileName}"`,
    'cache-control': 'no-store',
  };
  if (tailRes.status === 200) {
    // 源站不支持 Range：整包进内存注入（基础包约 90MB，兜底路）。
    const bytes = new Uint8Array(await tailRes.arrayBuffer());
    let injected;
    try {
      injected = injectPackageAuth(bytes, payloadText);
    } catch (_) {
      return json({ ok: false, reason: 'no_signing_block' }, 502);
    }
    return new Response(injected, {
      headers: { ...headers, 'content-length': String(injected.length) },
    });
  }
  if (tailRes.status !== 206) {
    return json({ ok: false, reason: 'base_fetch_failed' }, 502);
  }
  const tail = new Uint8Array(await tailRes.arrayBuffer());
  const range = tailRes.headers.get('content-range') ?? '';
  const total = Number(range.split('/')[1]);
  if (!Number.isFinite(total) || total <= 0) {
    return json({ ok: false, reason: 'base_fetch_failed' }, 502);
  }
  const plan = parseApkSigningBlock(tail, total);
  if (!plan) return json({ ok: false, reason: 'no_signing_block' }, 502);
  if (plan.existing) {
    return json({ ok: false, reason: 'base_already_personal' }, 409);
  }
  const fullRes = await fetchImpl(apkUrl, {
    headers: { 'user-agent': 'hongmeng-tg-auth-worker' },
  });
  if (!fullRes.ok || !fullRes.body) {
    return json({ ok: false, reason: 'base_fetch_failed' }, 502);
  }
  const pairLen = packageAuthPair(payloadText).length;
  return new Response(
    injectPackageAuthStream(fullRes.body, plan, payloadText),
    { headers: { ...headers, 'content-length': String(total + pairLen) } },
  );
}


// 设备密钥（2026-12-17 核查 C-P1：device_id 即凭证明文深链，
// /check 只凭 device_id 就下发凭证+源密钥，深链/日志泄漏即可
// 冒充续期）。壳本机生成 device_secret 只存本机，claim/check
// 经 TLS 上报，服务端只存 sha256 前 16 hex；一键注册深链只带
// hash 不带密钥，泄漏深链推不出密钥。已绑设备记录带
// secret_hash 后 /check 必须对上密钥；存量无 hash 记录兼容
// 老壳放行，新壳首次 check 带有效凭证（或刚绑定 10 分钟内）
// 时登记 hash，之后深链泄漏不再能冒充。
export async function deviceSecretHash(secret) {
  if (typeof secret !== 'string' ||
      !/^[A-Za-z0-9_-]{32,128}$/.test(secret)) return '';
  return (await sha256Hex(secret)).slice(0, 16);
}
function validSecretHash(v) {
  return typeof v === 'string' && /^[0-9a-f]{16}$/.test(v) ? v : '';
}
function secretHashEqual(a, b) {
  if (!a || !b || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

function cleanDeviceName(name) {
  return typeof name === 'string' ? name.trim().slice(0, 80) : '';
}

// 一号最多绑两个版本/设备（2027-01-02 用户令）：同一鉴权 ID
// 新旧版本共用，最多两个绑定槽。tg: 记录 devices 数组存槽位，
// device_id 保留主槽兼容旧面板/旧壳；存量单槽记录读时归一。
const MAX_BOUND_DEVICES = 2;
function boundDevices(bound) {
  if (!bound) return [];
  if (Array.isArray(bound.devices) && bound.devices.length) {
    return bound.devices.filter((d) => d && d.device_id);
  }
  return bound.device_id ? [{
    device_id: bound.device_id,
    bound_at: bound.bound_at ?? null,
    last_seen: bound.last_seen ?? bound.bound_at ?? null,
    device_name: bound.device_name || '',
    app_package: bound.app_package || '',
  }] : [];
}
function boundHasDevice(bound, deviceId) {
  return boundDevices(bound).some((d) => d.device_id === deviceId);
}
function cleanAppPackage(v) {
  const t = typeof v === 'string' ? v.trim() : '';
  return /^[a-zA-Z][\w.]*(\.[a-zA-Z][\w]*)+$/.test(t) ? t.slice(0, 80) : '';
}

async function bindDevice(env, deviceId, tgId, now, deviceName = '',
  secretHash = '', appPackage = '') {
  const oldRaw = await safeGet(env, `tg:${tgId}`);
  const old = oldRaw ? JSON.parse(oldRaw) : null;
  let slots = boundDevices(old);
  const mine = slots.find((d) => d.device_id === deviceId) || null;
  let sameDeviceOld = null;
  if (mine) {
    sameDeviceOld = mine;
    const devRaw = await safeGet(env, `device:${deviceId}`);
    if (devRaw) {
      try { sameDeviceOld = { ...mine,
        secret_hash: JSON.parse(devRaw).secret_hash || '' }; } catch (_) {}
    }
    if (devRaw &&
        (!secretHash ||
         secretHashEqual(sameDeviceOld.secret_hash, secretHash)) &&
        (!cleanDeviceName(deviceName) ||
         mine.device_name === cleanDeviceName(deviceName)) &&
        (!cleanAppPackage(appPackage) ||
         mine.app_package === cleanAppPackage(appPackage))) {
      return true;
    }
  } else if (slots.length >= MAX_BOUND_DEVICES) {
    // 两槽已满再绑第三个：踢最旧槽（claim 持码激活口径不变，
    // 只是上限从 1 放到 2）；autoBind 未确认重绑在调用处先拦。
    const kicked = [...slots].sort(
      (a, b) => (a.bound_at ?? 0) - (b.bound_at ?? 0))[0];
    await safeDelete(env, `device:${kicked.device_id}`);
    slots = slots.filter((d) => d.device_id !== kicked.device_id);
  }
  const boundAt = mine?.bound_at ?? now();
  const name = cleanDeviceName(deviceName) || mine?.device_name || '';
  const pkg = cleanAppPackage(appPackage) || mine?.app_package || '';
  const devSecretHash = validSecretHash(secretHash) ||
    (sameDeviceOld ? validSecretHash(sameDeviceOld.secret_hash) : '');
  const activationId = old?.activation_id ||
    (await safeGet(env, `actof:${tgId}`)) || '';
  const mySlot = { device_id: deviceId, bound_at: boundAt,
    last_seen: boundAt, device_name: name,
    ...(pkg ? { app_package: pkg } : {}) };
  const nextSlots = mine
    ? slots.map((d) => (d.device_id === deviceId ? mySlot : d))
    : [...slots, mySlot];
  const okDevice = await safePut(
    env,
    `device:${deviceId}`,
    JSON.stringify({ tg_id: tgId, bound_at: boundAt, last_seen: boundAt,
      device_name: name,
      ...(pkg ? { app_package: pkg } : {}),
      ...(activationId ? { activation_id: activationId } : {}),
      ...(devSecretHash ? { secret_hash: devSecretHash } : {}) }),
  );
  const primary = nextSlots[0];
  const okTg = await safePut(
    env,
    `tg:${tgId}`,
    JSON.stringify({ device_id: primary.device_id,
      bound_at: primary.bound_at, last_seen: primary.last_seen,
      device_name: primary.device_name || '',
      devices: nextSlots,
      ...(activationId ? { activation_id: activationId } : {}) }),
  );
  return okDevice && okTg;
}

/// 2026-12-13 用户令「机器人注册自动注册」：面板从 Mini App 的
/// startapp 参数带上本机 device_id（壳子点「一键自动注册」时拼
/// `?startapp=dev_<deviceId>`），面板一打开就把 device <-> tg 绑好，
/// 用户不用复制注册 ID、不用回软件粘贴——壳子那边 3 秒轮一次 /check，
/// 绑上就自动解锁。
/// 返回 {ok:true, already} / {error:'not_member'|'already_bound'|'lookup_failed'|'busy'}。
async function autoBindByDevice(env, tgId, deviceId, now, fetchImpl, {
  rebind = false,
  deviceName = '',
  member: prefetchedMember = null,
  secretHash = '',
} = {}) {
  if (!validDeviceId(deviceId)) return { error: 'bad_device' };
  const member = prefetchedMember ?? await checkMember(env, tgId, fetchImpl);
  if (!member.ok) return { error: 'lookup_failed' };
  if (!member.inGroup) return { error: 'not_member' };
  const bound = await boundRecord(env, tgId);
  if (bound) {
    if (boundHasDevice(bound, deviceId)) {
      // 半写自愈（12.118）：绑定两条记录 device:/tg: 不是原子写，
      // tg: 写成 device: 没写成时面板显已绑定、壳 /check 恒
      // unbound 重复弹窗。已绑定再进面板顺手补齐 device: 一条。
      const devRaw = await safeGet(env, `device:${deviceId}`);
      let devHash = '';
      if (devRaw) {
        try { devHash = JSON.parse(devRaw).secret_hash || ''; }
        catch (_) {}
      }
      // 面板带密钥 hash 来（深链只带 hash）：已绑本机顺手登记/
      // 轮换。tg 身份已由 initData 验过，轮换只发生在绑定的
      // 本人账号下，他人拿泄漏深链绑的是自己账号、走不到这。
      if (!devRaw || (validSecretHash(secretHash) &&
          !secretHashEqual(devHash, secretHash))) {
        const wrote = await bindDevice(env, deviceId, tgId, now,
          deviceName, secretHash);
        if (!wrote) return { error: 'busy' };
      }
      return { ok: true, already: true };
    }
    // 两槽未满直接加第二槽（新旧版本共用）；满了未确认重绑才拒，
    // 确认重绑走 bindDevice 踢最旧槽，不清全部绑定。
    if (!rebind && boundDevices(bound).length >= MAX_BOUND_DEVICES) {
      return { error: 'already_bound' };
    }
  }
  const wrote = await bindDevice(env, deviceId, tgId, now, deviceName,
    secretHash);
  if (!wrote) return { error: 'busy' };
  return { ok: true, already: false };
}

// 已绑定记录（无则 null）。面板显设备信息、重绑门都走它。
async function boundRecord(env, tgId) {
  const raw = await safeGet(env, `tg:${tgId}`);
  if (!raw) return null;
  try { return JSON.parse(raw); } catch (_) { return null; }
}

/// 激活码一一绑定：确保该 TG 号有且只有一个激活码，绑当前
/// 设备 ID。已有码只更新设备指向（换设备重绑后旧设备激活
/// 被拒），不发新码；无码生成一个落 act:/actof: 两条。
async function ensureActivationId(env, tgId, deviceId) {
  const existing = await safeGet(env, `actof:${tgId}`);
  if (existing && /^[A-Z2-9]{10}$/.test(existing)) {
    const raw = await safeGet(env, `act:${existing}`);
    let rec = null;
    try { rec = raw ? JSON.parse(raw) : null; } catch (_) {}
    if (!rec || String(rec.tg_id) !== String(tgId) ||
        rec.device_id !== deviceId) {
      await safePut(env, `act:${existing}`,
        JSON.stringify({ tg_id: tgId, device_id: deviceId }));
    }
    return existing;
  }
  for (let i = 0; i < 5; i++) {
    const code = randomRegId();
    if (await safeGet(env, `act:${code}`)) continue;
    const okAct = await safePut(env, `act:${code}`,
      JSON.stringify({ tg_id: tgId, device_id: deviceId }));
    const okOf = await safePut(env, `actof:${tgId}`, code);
    if (okAct && okOf) return code;
    return '';
  }
  return '';
}

/// 把指定 ID 定为该号激活码（claim 成功时注册 ID 即激活码，
/// 重装填同一 ID 激活）。旧码与新码不同时删旧码，一号一码。
async function adoptActivationId(env, tgId, deviceId, code) {
  if (!/^[A-Z2-9]{10}$/.test(code || '')) {
    return ensureActivationId(env, tgId, deviceId);
  }
  const existing = await safeGet(env, `actof:${tgId}`);
  if (existing && existing !== code) {
    await safeDelete(env, `act:${existing}`);
  }
  await safePut(env, `act:${code}`,
    JSON.stringify({ tg_id: tgId, device_id: deviceId }));
  await safePut(env, `actof:${tgId}`, code);
  return code;
}

// 绑定状态对账（2026-12-14 用户报「鉴权状态显示还没绑定，
// 软件也进去了」）：面板只读 tg: 一条，半写（device: 写成
// tg: 没写成）/负缓存时显还没绑定，壳却凭 device:/凭证缓存
// 已放行，状态与实际不一致。面板带 device_id 时两条都查：
// device: 指向本人即已绑定，顺手补齐 tg: 自愈（保留原绑定
// 时间/设备名）；两条都查不到才真未绑定。哈希路本机验证
// 放行服务端无绑定记录，面板文案单独说明不冒充未绑定。
async function resolveBound(env, tgId, deviceId = '') {
  const bound = await boundRecord(env, tgId);
  if (bound) return { bound, source: 'tg' };
  if (!validDeviceId(deviceId)) return { bound: null, source: null };
  const raw = await safeGet(env, `device:${deviceId}`);
  if (!raw) return { bound: null, source: null };
  let dev = null;
  try { dev = JSON.parse(raw); } catch (_) { return { bound: null, source: null }; }
  if (String(dev.tg_id) !== String(tgId)) return { bound: null, source: null };
  const healed = {
    device_id: deviceId,
    bound_at: dev.bound_at ?? null,
    last_seen: dev.last_seen ?? dev.bound_at ?? null,
    device_name: dev.device_name || '',
  };
  await safePut(env, `tg:${tgId}`, JSON.stringify(healed));
  return { bound: healed, source: 'device' };
}

// 退群立即失效：删绑定+设备记录+未用注册 ID，凭证不能再续期，
// 壳下次复查 /check 回 unbound/not_member 立即锁死。
async function unbindTg(env, tgId) {
  const bound = await boundRecord(env, tgId);
  for (const d of boundDevices(bound)) {
    await env.TG_AUTH.delete(`device:${d.device_id}`);
  }
  if (bound) await env.TG_AUTH.delete(`tg:${tgId}`);
  const regId = await safeGet(env, `regof:${tgId}`);
  if (regId) {
    await env.TG_AUTH.delete(`reg:${regId}`);
    await env.TG_AUTH.delete(`regof:${tgId}`);
  }
  const actId = await safeGet(env, `actof:${tgId}`);
  if (actId) {
    await safeDelete(env, `act:${actId}`);
    await safeDelete(env, `actof:${tgId}`);
  }
  // 退群清新人邀请记录，重新进群再发注册邀请。
  await safeDelete(env, `welcome:${tgId}`);
  memberCache.get(env.TG_AUTH)?.delete(String(tgId));
}


// ---------------------------------------------------------------------------
// 每日签到保活（2026-12-14 用户令「机器人面板新增签到保活鉴权ID
// 签到完成显示在群里」+「没有签到提示群里签到才能进软件界面」）
// 版式照同类群签到卡参考（等级/连签/签到分/成就/积分榜），名称
// 文案用咱们自己的。口径：
// - 在鸿蒙群内才可签（群外不回口径不变，面板显不在群）；退群
//   照常锁，签到不复活已报废/已过期 ID、不绕过退群失效。
// - 签到保活：已绑定刷新最近验证（12 小时节流同 /check）；未绑定
//   且手里有未过期注册 ID 的，把 ID 有效期续满 24 小时（剩余
//   >12 小时不重写，节流）。
// - 节流：每人每天只写一次签到记录（+榜单一次），重复签到走
//   isolate 内存缓存/读记录回执，不重复写、不重复发群防刷屏。
// - /check 与 claim 成功回执带 checkin 今日状态供壳判定盖不盖
//   签到提示页；字段缺失（旧服务端）壳不盖，不把人锁死。
// - 抗限流：签到走 Vercel 主路、CF 只是兜底（tgauth 反代 Vercel，
//   同一份存储，签到记录只有一份、按天幂等不双记）；任一路限流/
//   连不上时壳签到门不锁人（状态未知不盖页，凭证有效期内放行）；
//   整天签不了漏签 1 天自动补签不断连签（见 checkinStreakAliveDay）。
// - 战绩卡停留 60 秒自动消失（2026-12-14 用户令）：只删签到信息，
//   新版通知/注册邀请等其他群通知不自动删。服务端无长驻进程，
//   双保险：发卡先落待删队列（防函数回收丢删），waitUntil 延时
//   60 秒删；waitUntil 被平台回收/额度满落不了队列时，后续任意
//   请求顺带清过期队列补删。删失败不重试、不刷屏。
// ---------------------------------------------------------------------------

const CHECKIN_TZ_OFFSET_SECONDS = 8 * 3600; // 按北京时间算「今天」。
const CHECKIN_LEVELS = [
  [2500, '👑 元老'],
  [1000, '🏆 核心'],
  [500, '⭐ 老友'],
  [200, '🌿 熟客'],
  [50, '🍃 常客'],
  [0, '🌱 新客'],
];

export function checkinDay(nowSeconds) {
  return new Date((nowSeconds + CHECKIN_TZ_OFFSET_SECONDS) * 1000)
    .toISOString().slice(0, 10);
}

function checkinPrevDay(day, back = 1) {
  const t = Date.parse(`${day}T00:00:00Z`) - back * 24 * 3600 * 1000;
  return new Date(t).toISOString().slice(0, 10);
}

// 抗限流宽限（2026-12-14 用户问「万一CF又限流别人签到不了呢」）：
// 任一路限流/故障整天签不了，不该把连签清零——漏签 1 天下次签到
// 自动补上、连签不断（makeup 标记）；漏 2 天及以上才清零重计。
// 服务端无法区分「故障漏签」与「忘了签」，宽限一视同仁只宽 1 天，
// 积分只给签到当天一份，补签不补发漏掉那天的积分。
function checkinStreakAliveDay(day, today) {
  return day === today || day === checkinPrevDay(today) ||
    day === checkinPrevDay(today, 2);
}

export function checkinLevel(points) {
  for (const [min, name] of CHECKIN_LEVELS) {
    if (points >= min) return name;
  }
  return '🌱 新客';
}

export function checkinPointsFor(streak) {
  return 10 + Math.min(streak, 10) * 2;
}

// 签到积分兑换保活天数（2026-12-20 用户令「新增签到积分兑换
// 保活天数」「24积分兑换一天」）：24 积分 = 1 天保活，档位
// 1/7/30 天（24/168/720 分，无折扣明示）。兑换扣可兑换余额
// balance，累计积分 points 不动（等级/积分榜不因兑换掉档）；
// 保活到期日 keepalive_until 顺延，覆盖期内不签到也放行进
// 界面；退群照常锁，兑换不绕群成员校验、不复活过期 ID。
// 防重复兑换：客户端带 request_id，流水 exchanges 留最近
// 20 笔，同 request_id 重放回原结果不重复扣分。
export const CHECKIN_EXCHANGE_POINTS_PER_DAY = 24;
export const CHECKIN_EXCHANGE_PACKS = [1, 7, 30];

function checkinBalance(rec) {
  if (!rec) return 0;
  return Math.max(0, rec.balance ?? rec.points ?? 0);
}

function checkinAddDays(day, n) {
  const t = Date.parse(`${day}T00:00:00Z`) + n * 24 * 3600 * 1000;
  return new Date(t).toISOString().slice(0, 10);
}

function keepaliveDaysLeft(rec, today) {
  const until = rec?.keepalive_until ?? '';
  if (!until || until < today) return 0;
  return Math.round(
    (Date.parse(`${until}T00:00:00Z`) -
      Date.parse(`${today}T00:00:00Z`)) / 86400000) + 1;
}

function exchangeView(rec, today) {
  const balance = checkinBalance(rec);
  return {
    balance,
    keepalive_until: rec?.keepalive_until ?? null,
    keepalive_days_left: keepaliveDaysLeft(rec, today),
    exchange: {
      points_per_day: CHECKIN_EXCHANGE_POINTS_PER_DAY,
      packs: CHECKIN_EXCHANGE_PACKS.map((days) => ({
        days, cost: days * CHECKIN_EXCHANGE_POINTS_PER_DAY,
      })),
      max_days: Math.floor(balance / CHECKIN_EXCHANGE_POINTS_PER_DAY),
    },
  };
}

function checkinAchievement(rec) {
  if (rec.streak >= 30) return '🔥 连签 30 天';
  if (rec.streak >= 7) return '🔥 连签一周';
  if (rec.total_days >= 30) return '📆 累计签到 30 天';
  if (rec.total_days >= 7) return '📆 累计签到一周';
  return '🌱 坚持签到攒积分';
}

// 重复签到回执缓存（isolate 内存，按 KV 绑定隔离）：当天已签的
// 人再点签到直接回缓存，不读不写 KV、不重发群。
const checkinCache = new WeakMap();

async function checkinRecord(env, tgId) {
  const raw = await safeGet(env, `checkin:${tgId}`);
  if (!raw) return null;
  try { return JSON.parse(raw); } catch (_) { return null; }
}

// 作者免签到（2026-12-20 用户令「我是作者要免签到」）：作者本人
// 绑定壳不盖签到门、不写签到记录、不发群战绩卡；他人签到保活
// 口径不变，退群失效不变（免签到不绕群成员校验）。
function checkinExempt(tgId) {
  return String(tgId) === FEEDBACK_ADMIN_ID;
}

async function checkinStatus(env, tgId, now, boundExempt = false) {
  const today = checkinDay(now());
  const rec = await checkinRecord(env, tgId);
  const exempt = checkinExempt(tgId);
  const keepaliveActive = keepaliveDaysLeft(rec, today) > 0;
  // 免签到（2027-01-02 用户令）：已绑定用户回执恒 signed_today
  // =true + checkin_required=false，旧壳也不盖签到门；绑定/
  // 在群校验在回执前已做，不受影响。面板未绑定口径不变，
  // 自愿签到攒积分照旧。
  const signedToday = boundExempt || exempt || rec?.day === today || keepaliveActive;
  const streakAlive = rec && checkinStreakAliveDay(rec.day, today);
  return {
    day: today,
    signed_today: signedToday,
    checkin_required: !boundExempt,
    actually_signed_today: rec?.day === today,
    exempt,
    keepalive_active: keepaliveActive,
    streak: streakAlive ? (rec.streak ?? 0) : 0,
    points: rec?.points ?? 0,
    total_days: rec?.total_days ?? 0,
    level: checkinLevel(rec?.points ?? 0),
    ...exchangeView(rec, today),
  };
}

// 给 /check、claim 成功回执附今日签到状态（壳据此盖签到提示页）
// + 最新版摘要（壳鉴权页/签到页有新版显「提示更新软件」入口），
// 并顺带查发新版群通知（防重复标记，见 maybeNotifyRelease）。
async function withCheckin(env, unlock, tgId, now, fetchImpl = fetch) {
  let out = unlock;
  try {
    out = { ...out, checkin: await checkinStatus(env, tgId, now, true) };
  } catch (_) {
    // 签到状态读不到不挡鉴权回执，壳字段缺失不盖页。
  }
  try {
    const release = await latestRelease(env, fetchImpl, now);
    const latest = latestSummary(release);
    if (latest) out = { ...out, latest };
    await maybeNotifyRelease(env, fetchImpl, now, release);
  } catch (_) {
    // 最新版读不到壳不显更新提示，不挡鉴权。
  }
  return out;
}

async function checkinBoard(env) {
  const raw = await safeGet(env, 'checkin:board');
  if (!raw) return {};
  try {
    const board = JSON.parse(raw);
    return board && typeof board.entries === 'object' && board.entries
      ? board.entries : {};
  } catch (_) { return {}; }
}

function boardSorted(entries) {
  return Object.entries(entries)
    .map(([tgId, e]) => ({ tg_id: tgId, ...e }))
    .sort((a, b) => (b.points ?? 0) - (a.points ?? 0) ||
      (b.streak ?? 0) - (a.streak ?? 0));
}

async function checkinBoardView(env, tgId) {
  const sorted = boardSorted(await checkinBoard(env));
  const idx = sorted.findIndex((e) => String(e.tg_id) === String(tgId));
  return {
    rank: idx >= 0 ? idx + 1 : null,
    top: sorted.slice(0, 10).map((e, i) => ({
      rank: i + 1,
      name: e.name || '群友',
      points: e.points ?? 0,
      streak: e.streak ?? 0,
      level: checkinLevel(e.points ?? 0),
    })),
  };
}

// 榜单只在签到成功时写一次，留前 100 名防单 key 膨胀。
async function updateCheckinBoard(env, tgId, name, rec) {
  const entries = await checkinBoard(env);
  entries[String(tgId)] = {
    name: name || entries[String(tgId)]?.name || '群友',
    points: rec.points,
    streak: rec.streak,
    day: rec.day,
  };
  const sorted = boardSorted(entries).slice(0, 100);
  const pruned = {};
  for (const e of sorted) {
    const { tg_id, ...rest } = e;
    pruned[tg_id] = rest;
  }
  await safePut(env, 'checkin:board', JSON.stringify({ entries: pruned }));
  const idx = sorted.findIndex((e) => String(e.tg_id) === String(tgId));
  return idx >= 0 ? idx + 1 : null;
}

// 签到保活鉴权 ID：已绑定刷最近验证（节流同 /check）；未绑定手里
// 有未过期注册 ID 的续满 24 小时。已过期/已作废的不复活。
async function keepaliveOnCheckin(env, tgId, now) {
  const bound = await boundRecord(env, tgId);
  if (bound) {
    const lastSeen = bound.last_seen ?? bound.bound_at ?? 0;
    if (now() - lastSeen >= LAST_SEEN_WRITE_SECONDS) {
      await safePut(env, `tg:${tgId}`, JSON.stringify({
        ...bound, last_seen: now(),
      }));
    }
    return 'bound';
  }
  const regId = await safeGet(env, `regof:${tgId}`);
  if (!regId) return 'none';
  const raw = await safeGet(env, `reg:${regId}`);
  if (raw) {
    try {
      const rec = JSON.parse(raw);
      if (rec.tg_id === tgId && rec.exp > now()) {
        if (rec.exp < now() + 12 * 3600) {
          await safePut(env, `reg:${regId}`,
            JSON.stringify({ tg_id: tgId, exp: now() + REG_TTL_SECONDS }),
            { expirationTtl: REG_KV_TTL_SECONDS });
          await safePut(env, `regof:${tgId}`, regId,
            { expirationTtl: REG_KV_TTL_SECONDS });
          return 'reg_extended';
        }
        return 'reg';
      }
    } catch (_) {}
    return 'none'; // 过期/对不上不复活。
  }
  // 预设池 ID：assigned 未过期才续，过期作废不复活。
  const meta = await presetMeta(env);
  if (meta) {
    const idx = presetShardOf(regId, Number(meta.shards));
    const shard = await presetShard(env, idx);
    const exp = shard?.assigned?.[regId] ?? 0;
    if (shard && shard.ids[regId] === tgId && exp > now()) {
      if (exp < now() + 12 * 3600) {
        shard.assigned[regId] = now() + REG_TTL_SECONDS;
        await safePut(env, `preset:shard:${idx}`, JSON.stringify(shard));
        await safePut(env, `regof:${tgId}`, regId,
          { expirationTtl: REG_KV_TTL_SECONDS });
        return 'reg_extended';
      }
      return 'reg';
    }
    return 'none';
  }
  const pool = await presetPool(env);
  const exp = pool?.assigned?.[regId] ?? 0;
  if (pool && pool.ids[regId] === tgId && exp > now()) {
    if (exp < now() + 12 * 3600) {
      pool.assigned[regId] = now() + REG_TTL_SECONDS;
      await safePut(env, 'preset:pool', JSON.stringify(pool));
      await safePut(env, `regof:${tgId}`, regId,
        { expirationTtl: REG_KV_TTL_SECONDS });
      return 'reg_extended';
    }
    return 'reg';
  }
  return 'none';
}

function checkinCardText(user, card) {
  const esc = (s) => String(s ?? '').replace(/&/g, '&amp;')
    .replace(/</g, '&lt;').replace(/>/g, '&gt;');
  const name = esc(user.first_name || user.username || '群友');
  return '📅 鸿蒙视界 · 今日签到\n' +
    `👤 <a href="tg://user?id=${user.id}">${name}</a>\n` +
    `🏅 等级：${card.level}（累计 ${card.points} 分）\n` +
    `🔥 连续签到：${card.streak} 天 · 今日 +${card.gained} 分\n` +
    `🎖 成就：${card.achievement}\n` +
    `📆 累计签到：${card.total_days} 天` +
    (card.rank ? ` · 积分榜第 ${card.rank} 名` : '') + '\n' +
    '✅ 鉴权 ID 已保活。已绑定免签到直接进软件，签到攒积分。';
}

// 战绩卡 60 秒自动消失：待删队列落存储 + waitUntil 延时删 +
// 后续请求顺带清过期。队列只装签到卡，其他群通知不进队列。
const CHECKIN_CARD_DELETE_SECONDS = 60;
const CHECKIN_PENDING_DELETE_KEY = 'checkin:pending_delete';
const CHECKIN_PENDING_DELETE_MAX = 500;
// 顺带清节流：同一 isolate 10 秒内只查一次队列，/check 等高频
// 请求不被拖慢；群里签到高峰请求密，过期卡最迟多停几秒。
const CHECKIN_SWEEP_THROTTLE_SECONDS = 10;
const checkinSweepAt = new WeakMap();
// 队列读写串行化（同 isolate 内）：入队与清队列并发不互相覆写丢条。
const checkinQueueLocks = new WeakMap();
function withCheckinQueueLock(env, fn) {
  const prev = checkinQueueLocks.get(env.TG_AUTH) ?? Promise.resolve();
  const run = prev.then(fn, fn);
  checkinQueueLocks.set(env.TG_AUTH, run.catch(() => {}));
  return run;
}

async function checkinPendingDeletes(env) {
  const raw = await safeGet(env, CHECKIN_PENDING_DELETE_KEY);
  if (!raw) return [];
  try {
    const list = JSON.parse(raw);
    return Array.isArray(list)
      ? list.filter((e) => e && e.chat_id != null && e.message_id != null)
      : [];
  } catch (_) { return []; }
}

// 发卡的机器人是哪台：删消息必须用发卡那台的 token（机器人删
// 自己消息不用管理员权限，跨机器人删要管理员且易失败）。
function checkinCardBotSlot(env) {
  return env.BOT_TOKEN_2 && env.BOT_TOKEN === env.BOT_TOKEN_2 ? '2' : '1';
}
function checkinDeleteEnv(env, entry) {
  const token = entry.bot === '2'
    ? (env.BOT_TOKEN_2 || env.BOT_TOKEN)
    : env.BOT_TOKEN;
  return token ? { ...env, BOT_TOKEN: token } : null;
}

async function deleteCheckinCard(env, fetchImpl, entry) {
  const denv = checkinDeleteEnv(env, entry);
  if (!denv) return false;
  try {
    const res = await tgApi(denv, 'deleteMessage', {
      chat_id: entry.chat_id,
      message_id: entry.message_id,
    }, fetchImpl);
    return res?.ok === true;
  } catch (_) { return false; }
}

// 清过期队列：到期的逐条删，成败都出队不重试（消息已被手动删/
// 超 48 小时删不掉时重试只会刷 API）。返回本轮处理过的 message_id
// 集合，供 waitUntil 路判断要不要直删兜底。
async function sweepCheckinCardDeletes(env, fetchImpl, now) {
  return withCheckinQueueLock(env, async () => {
    const queue = await checkinPendingDeletes(env);
    const due = queue.filter((e) => (e.delete_at ?? 0) <= now());
    if (!due.length) return new Set();
    const keep = queue.filter((e) => (e.delete_at ?? 0) > now());
    for (const entry of due) {
      await deleteCheckinCard(env, fetchImpl, entry);
    }
    if (keep.length) {
      await safePut(env, CHECKIN_PENDING_DELETE_KEY, JSON.stringify(keep));
    } else {
      await safeDelete(env, CHECKIN_PENDING_DELETE_KEY);
    }
    return new Set(due.map((e) => String(e.message_id)));
  });
}

// 后续请求顺带清：节流后查队列，过期即删。waitUntil 延时删被
// 平台回收时靠这条补删，群越活跃删得越准时。
async function maybeSweepCheckinCardDeletes(env, fetchImpl, now) {
  const last = checkinSweepAt.get(env.TG_AUTH) ?? 0;
  if (now() - last < CHECKIN_SWEEP_THROTTLE_SECONDS) return;
  checkinSweepAt.set(env.TG_AUTH, now());
  await sweepCheckinCardDeletes(env, fetchImpl, now).catch(() => {});
}

// 发卡后登记 60 秒自动删：先落队列（函数回收也不丢），再用
// waitUntil 延时删（平台支持时准时消失）；落队列失败（额度满）
// 仍靠 waitUntil 直删兜底，两条都丢才留卡，不假装已删。
async function scheduleCheckinCardDelete(env, fetchImpl, now, entry,
  { waitUntil = null, delay = null } = {}) {
  const queued = await withCheckinQueueLock(env, async () => {
    const queue = await checkinPendingDeletes(env);
    if (!queue.some((e) => String(e.message_id) === String(entry.message_id) &&
        String(e.chat_id) === String(entry.chat_id))) {
      queue.push(entry);
    }
    const trimmed = queue.slice(-CHECKIN_PENDING_DELETE_MAX);
    return safePut(env, CHECKIN_PENDING_DELETE_KEY, JSON.stringify(trimmed));
  }).catch(() => false);
  if (typeof waitUntil === 'function') {
    const wait = delay ??
      ((ms) => new Promise((resolve) => setTimeout(resolve, ms)));
    try {
      waitUntil((async () => {
        await wait(CHECKIN_CARD_DELETE_SECONDS * 1000);
        const done = await sweepCheckinCardDeletes(env, fetchImpl, now)
          .catch(() => new Set());
        if (!done.has(String(entry.message_id))) {
          await deleteCheckinCard(env, fetchImpl, entry);
        }
      })());
    } catch (_) {}
  }
  return queued;
}

async function sendCheckinCardToGroup(env, fetchImpl, user, card) {
  const chatId = await groupChatId(env);
  if (!chatId) return null;
  const res = await tgApi(env, 'sendMessage', {
    chat_id: chatId,
    parse_mode: 'HTML',
    text: checkinCardText(user, card),
    reply_markup: { inline_keyboard: [[
      { text: '打开面板签到',
        url: `https://t.me/${botUsernameOf(env)}?start=panel` },
      { text: '直接签到', callback_data: 'checkin' },
    ]] },
  }, fetchImpl);
  if (res?.ok !== true) return null;
  return {
    chat_id: res.result?.chat?.id ?? chatId,
    message_id: res.result?.message_id ?? null,
  };
}

// 签到主路：面板 /api/checkin 与机器人「直接签到」按钮共用。
// 返回 {ok, already, ...战绩卡} / {error}。
async function doCheckin(env, fetchImpl, now, user,
  { member: prefetched = null, waitUntil = null, delay = null } = {}) {
  // waitUntil/delay 由入口经 deps 注入 env（CF ctx / Vercel
  // request-context），面板与机器人两路签到共用。
  waitUntil = waitUntil ?? env.WAIT_UNTIL ?? null;
  delay = delay ?? env.BG_DELAY ?? null;
  const tgId = user.id;
  const today = checkinDay(now());
  if (checkinExempt(tgId)) {
    const prev = await checkinRecord(env, tgId);
    return {
      ok: true, already: true, exempt: true, day: today,
      streak: prev?.streak ?? 0, gained: 0,
      points: prev?.points ?? 0, total_days: prev?.total_days ?? 0,
      level: checkinLevel(prev?.points ?? 0),
      achievement: '作者免签到', rank: null, keepalive: 'exempt',
      ...exchangeView(prev, today),
    };
  }
  let perKv = checkinCache.get(env.TG_AUTH);
  const cached = perKv?.get(String(tgId));
  if (cached && cached.day === today) return { ...cached, already: true };
  // 实时查群不走正缓存：退群的人签到不许保活/复活。
  const member = prefetched ?? await checkMember(env, tgId, fetchImpl);
  if (!member.ok) return { error: 'lookup_failed' };
  if (!member.inGroup) return { error: 'not_member' };
  const prev = await checkinRecord(env, tgId);
  if (prev?.day === today) {
    // 已签过（另一 isolate/重启后）：读记录回执，不重写不重发群。
    const view = await checkinBoardView(env, tgId);
    const card = {
      ok: true, already: true, day: today,
      streak: prev.streak ?? 1, gained: prev.gained ?? 0,
      points: prev.points ?? 0, total_days: prev.total_days ?? 1,
      level: checkinLevel(prev.points ?? 0),
      achievement: checkinAchievement(prev), rank: view.rank,
      keepalive: 'already', ...exchangeView(prev, today),
    };
    if (!perKv) { perKv = new Map(); checkinCache.set(env.TG_AUTH, perKv); }
    perKv.set(String(tgId), card);
    return card;
  }
  const makeup = prev?.day === checkinPrevDay(today, 2);
  const streak = (prev?.day === checkinPrevDay(today) || makeup)
    ? (prev.streak ?? 0) + 1 : 1;
  const gained = checkinPointsFor(streak);
  const name = String(user.first_name || user.username || prev?.name || '')
    .slice(0, 40);
  const rec = {
    day: today,
    streak,
    gained,
    points: (prev?.points ?? 0) + gained,
    balance: checkinBalance(prev) + gained,
    keepalive_until: prev?.keepalive_until ?? null,
    exchanges: prev?.exchanges ?? [],
    total_days: (prev?.total_days ?? 0) + 1,
    makeup,
    last_at: now(),
    name,
  };
  // 签到记录写不进去（额度满）明示，不假装签到成功、不发群卡。
  if (!await safePut(env, `checkin:${tgId}`, JSON.stringify(rec))) {
    return { error: 'quota_exceeded' };
  }
  const keepalive = await keepaliveOnCheckin(env, tgId, now);
  const rank = await updateCheckinBoard(env, tgId, name, rec);
  const card = {
    ok: true, already: false, day: today, streak, gained, makeup,
    points: rec.points, total_days: rec.total_days,
    level: checkinLevel(rec.points),
    achievement: checkinAchievement(rec), rank, keepalive,
    ...exchangeView(rec, today),
  };
  if (!perKv) { perKv = new Map(); checkinCache.set(env.TG_AUTH, perKv); }
  perKv.set(String(tgId), card);
  // 签到完成显示在群里（用户令）；发群失败不回滚签到，
  // 重复签到不重发防刷屏。战绩卡停留 60 秒自动消失（用户令）：
  // 发卡拿到 message_id 即登记待删，拿不到 id 不登记不假装。
  const sentCard = await sendCheckinCardToGroup(env, fetchImpl, user, card)
    .catch(() => null);
  card.group_sent = Boolean(sentCard);
  if (sentCard?.message_id != null) {
    card.group_delete_at = now() + CHECKIN_CARD_DELETE_SECONDS;
    await scheduleCheckinCardDelete(env, fetchImpl, now, {
      chat_id: sentCard.chat_id,
      message_id: sentCard.message_id,
      delete_at: card.group_delete_at,
      bot: checkinCardBotSlot(env),
    }, { waitUntil, delay }).catch(() => false);
  }
  return card;
}

// 积分兑换保活天数主路：面板与 app 共用。实时查群（退群不
// 许兑换保活），作者免签到直接回 exempt 不扣分不写记录。
async function doCheckinExchange(env, fetchImpl, now, user, body,
  { member: prefetched = null } = {}) {
  const tgId = user.id;
  const today = checkinDay(now());
  const days = Number(body?.days);
  if (!CHECKIN_EXCHANGE_PACKS.includes(days)) {
    return { error: 'bad_days' };
  }
  const requestId = String(body?.request_id ?? '').slice(0, 64);
  if (checkinExempt(tgId)) {
    const prev = await checkinRecord(env, tgId);
    return { ok: true, exempt: true, days: 0, cost: 0,
      ...exchangeView(prev, today) };
  }
  const member = prefetched ?? await checkMember(env, tgId, fetchImpl);
  if (!member.ok) return { error: 'lookup_failed' };
  if (!member.inGroup) return { error: 'not_member' };
  const prev = await checkinRecord(env, tgId);
  const exchanges = Array.isArray(prev?.exchanges) ? prev.exchanges : [];
  if (requestId) {
    const dup = exchanges.find((e) => e.request_id === requestId);
    if (dup) {
      return { ok: true, already: true, days: dup.days, cost: dup.cost,
        ...exchangeView(prev, today) };
    }
  }
  const cost = days * CHECKIN_EXCHANGE_POINTS_PER_DAY;
  const balance = checkinBalance(prev);
  if (balance < cost) {
    return { error: 'insufficient_points', balance, cost,
      ...exchangeView(prev, today) };
  }
  // 到期顺延：覆盖期未过从到期日往后加，已过/没兑换过从
  // 今天起算（今天没签到兑换完今天也放行）。
  const base = (prev?.keepalive_until ?? '') >= today
    ? prev.keepalive_until : checkinAddDays(today, -1);
  const until = checkinAddDays(base, days);
  const rec = {
    day: prev?.day ?? '',
    streak: prev?.streak ?? 0,
    gained: prev?.gained ?? 0,
    points: prev?.points ?? 0,
    balance: balance - cost,
    keepalive_until: until,
    exchanges: [...exchanges, {
      request_id: requestId, days, cost, at: now(), until,
    }].slice(-20),
    total_days: prev?.total_days ?? 0,
    makeup: prev?.makeup ?? false,
    last_at: prev?.last_at ?? 0,
    name: userNameOf(user, prev?.name || ''),
  };
  if (!await safePut(env, `checkin:${tgId}`, JSON.stringify(rec))) {
    return { error: 'quota_exceeded' };
  }
  await keepaliveOnCheckin(env, tgId, now);
  return { ok: true, already: false, days, cost,
    ...exchangeView(rec, today) };
}

/// 现有未过期注册 ID 复用判定：分片池（现行 30 万池）→旧单
/// key 池→随机码记录，三路都认。旧 reuse 只查旧单 key 池，
/// 分片池下恒判无码，每开面板抽新码作废用户正在填的旧码
/// （2026-12-17 核查）。回 {regId, expiresIn} 或 null。
async function reuseCurrentRegId(env, tgId, oldId, now) {
  if (!oldId) return null;
  const meta = await presetMeta(env);
  if (meta) {
    const shard = await presetShard(
      env, presetShardOf(oldId, Number(meta.shards)));
    const exp = shard?.assigned?.[oldId] ?? 0;
    if (shard && shard.ids[oldId] === tgId && exp > now()) {
      return { regId: oldId, expiresIn: exp - now() };
    }
  } else {
    const pool0 = await presetPool(env);
    const exp = pool0?.assigned?.[oldId] ?? 0;
    if (pool0 && pool0.ids[oldId] === tgId && exp > now()) {
      return { regId: oldId, expiresIn: exp - now() };
    }
  }
  const raw = await safeGet(env, `reg:${oldId}`);
  if (raw) {
    try {
      const rec = JSON.parse(raw);
      if (rec.tg_id === tgId && rec.exp > now()) {
        return { regId: oldId, expiresIn: rec.exp - now() };
      }
    } catch (_) {}
  }
  return null;
}

// 发注册 ID：先查鸿蒙群成员，在鸿蒙群内才发（无需关注频道）；每人同时只留一个有效 ID（旧的作废）。
// 一次性注册：已绑定默认不发（already_bound），只有换设备重绑
// （rebind=true，面板/机器人二次确认后）才发，且发码即作废旧绑定
// ——旧设备凭证不能再续期，/check 回 unbound。
async function issueRegId(env, tgId, fetchImpl, now,
  { rebind = false, reuse = false, member: prefetched = null } = {}) {
  const member = prefetched ?? await checkMember(env, tgId, fetchImpl);
  if (!member.ok) return { error: 'lookup_failed' };
  if (!member.inGroup) return { error: 'not_member' };
  const bound = await boundRecord(env, tgId);
  // 已绑一槽可再发码绑第二版；两槽满才 already_bound。
  if (bound && !rebind &&
      boundDevices(bound).length >= MAX_BOUND_DEVICES) {
    return { error: 'already_bound' };
  }
  if (bound && rebind) {
    for (const d of boundDevices(bound)) {
      await env.TG_AUTH.delete(`device:${d.device_id}`);
    }
    await env.TG_AUTH.delete(`tg:${tgId}`);
  }
  const oldId = await safeGet(env, `regof:${tgId}`);
  // 面板自动发码：已有未过期码直接复用同一串，重开面板不作废
  // 用户正在软件里填的码；手动领取/重绑仍发新码作废旧码。
  if (reuse && oldId) {
    const reused = await reuseCurrentRegId(env, tgId, oldId, now);
    if (reused) return { ...reused, rebound: false };
  }
  if (oldId) await env.TG_AUTH.delete(`reg:${oldId}`);
  // 预设池优先：随机抽一个未用 ID 私发本人（用户令「用户注册从帖子
  // 上随机发ID」），抽中即绑定 tg、用过作废不重复；池空/无池回落
  // 原随机生成。旧预设码同时作废，防一人数码。
  const presetId = await drawPresetId(env, tgId, oldId, now);
  if (presetId) {
    await env.TG_AUTH.put(`regof:${tgId}`, presetId, {
      expirationTtl: REG_KV_TTL_SECONDS,
    });
    return { regId: presetId, expiresIn: REG_TTL_SECONDS, rebound: Boolean(bound && rebind) };
  }
  const regId = randomRegId();
  await env.TG_AUTH.put(
    `reg:${regId}`,
    JSON.stringify({ tg_id: tgId, exp: now() + REG_TTL_SECONDS }),
    { expirationTtl: REG_KV_TTL_SECONDS },
  );
  await env.TG_AUTH.put(`regof:${tgId}`, regId, {
    expirationTtl: REG_KV_TTL_SECONDS,
  });
  return { regId, expiresIn: REG_TTL_SECONDS, rebound: Boolean(bound && rebind) };
}


// ---------------------------------------------------------------------------
// 预设注册 ID 池（2026-12-13 用户令：预设扩 300000 条）
// 口径：机器人从池里随机抽一个未用 ID 私发本人，抽中即绑 tg_id、
// 用过作废不重复，未发放的 ID 填了也不认（防抢用）。claim 后绑
// 真实 tg，退群失效/一号一设备口径与正常注册完全一致。池抽空
// 回落原随机生成发码。ids 值：0 未用 / tg_id 已发放 / -1 已用
// 或作废；assigned 记发放过期时间（24 小时，同正常码）。
// 节流（30 万条单 key 约 4.5MB，每次抽发/claim 全量读+全量写
// 必爆存储额度）：分片存 preset:meta + preset:shard:<n>（每片
// 约 1000 条/15KB），ID 按 FNV 哈希定片，claim 只读一片、抽发
// 随机试片只写中片。无 meta 时回落旧单 key preset:pool（3000
// 条存量口径不变，迁移后旧 key 只作备份不再读）。
// ---------------------------------------------------------------------------

export function presetShardOf(id, shards) {
  let h = 0x811c9dc5;
  for (let i = 0; i < id.length; i++) {
    h ^= id.charCodeAt(i);
    h = Math.imul(h, 0x01000193) >>> 0;
  }
  return h % shards;
}

let presetMetaCache = { at: 0, meta: null };
async function presetMeta(env) {
  // 只缓存正结果节流；无 meta 不缓存，迁移写入后立即生效。
  if (presetMetaCache.meta && Date.now() - presetMetaCache.at < 60000) {
    return presetMetaCache.meta;
  }
  let meta = null;
  try {
    const raw = await safeGet(env, 'preset:meta');
    if (raw) {
      const m = JSON.parse(raw);
      if (m && Number(m.shards) > 0) meta = m;
    }
  } catch (_) { meta = null; }
  presetMetaCache = { at: Date.now(), meta };
  return meta;
}

async function presetShard(env, idx) {
  let raw;
  try { raw = await safeGet(env, `preset:shard:${idx}`); }
  catch (_) { return null; }
  if (!raw) return null;
  try {
    const shard = JSON.parse(raw);
    if (!shard || typeof shard.ids !== 'object' || !shard.ids) return null;
    return shard;
  } catch (_) { return null; }
}

async function presetPool(env) {
  // 池只是预设通道、不是核心注册路：读不到按无池处理（发码
  // 回落随机生成、claim 回 invalid_reg 明示重领），绝不把可选
  // 通道的存储故障放大成全线额度满（2026-12-13 Blob 定根）。
  let raw;
  try { raw = await safeGet(env, 'preset:pool'); }
  catch (_) { return null; }
  if (!raw) return null;
  try {
    const pool = JSON.parse(raw);
    if (!pool || typeof pool.ids !== 'object' || !pool.ids) return null;
    return pool;
  } catch (_) { return null; }
}

function randomBelow(n) {
  const buf = new Uint32Array(1);
  crypto.getRandomValues(buf);
  return buf[0] % n;
}

// 随机抽一个未用预设 ID 发给 tgId；无池/池空/池过期回 null 走原路。
export async function drawPresetId(env, tgId, oldId, now) {
  // 三路鉴权单抽口径：Vercel 主路抽池，CF 兜底设 PRESET_DRAW=0
  // 不抽（两边各存一份池、都抽会同 ID 双发两人）。
  if (env.PRESET_DRAW === '0') return null;
  const meta = await presetMeta(env);
  if (meta) {
    if (meta.exp && meta.exp < now()) return null;
    const shards = Number(meta.shards);
    const tried = new Set();
    // 随机试片至多 12 片节流；30 万池未用率极高，首片即中。
    for (let attempt = 0; attempt < Math.min(shards, 12); attempt++) {
      const idx = randomBelow(shards);
      if (tried.has(idx)) continue;
      tried.add(idx);
      const shard = await presetShard(env, idx);
      if (!shard) continue;
      const free = Object.keys(shard.ids).filter((id) => shard.ids[id] === 0);
      if (!free.length) continue;
      const regId = free[randomBelow(free.length)];
      shard.ids[regId] = tgId;
      shard.assigned = shard.assigned || {};
      shard.assigned[regId] = now() + REG_TTL_SECONDS;
      if (oldId && oldId !== regId) {
        const oldIdx = presetShardOf(oldId, shards);
        if (oldIdx === idx) {
          if (shard.ids[oldId] === tgId) {
            shard.ids[oldId] = -1;
            delete shard.assigned[oldId];
          }
        } else {
          const oldShard = await presetShard(env, oldIdx);
          if (oldShard && oldShard.ids[oldId] === tgId) {
            oldShard.ids[oldId] = -1;
            if (oldShard.assigned) delete oldShard.assigned[oldId];
            await safePut(env, `preset:shard:${oldIdx}`,
              JSON.stringify(oldShard));
          }
        }
      }
      // 分片写失败不能把抽中的 ID 发出去（claim 时没记账必拒），
      // 回落随机发码；存储故障不挡核心注册路。
      if (!await safePut(env, `preset:shard:${idx}`,
        JSON.stringify(shard))) return null;
      return regId;
    }
    return null;
  }
  const pool = await presetPool(env);
  if (!pool || (pool.exp && pool.exp < now())) return null;
  const free = Object.keys(pool.ids).filter((id) => pool.ids[id] === 0);
  if (!free.length) return null;
  const regId = free[randomBelow(free.length)];
  pool.ids[regId] = tgId;
  pool.assigned = pool.assigned || {};
  pool.assigned[regId] = now() + REG_TTL_SECONDS;
  if (oldId && pool.ids[oldId] === tgId) {
    pool.ids[oldId] = -1;
    delete pool.assigned[oldId];
  }
  if (!await safePut(env, 'preset:pool', JSON.stringify(pool))) return null;
  return regId;
}

// 返回 null=不是预设 ID（走原 invalid 口径）；否则 {ok,tgId} / {error}
async function claimPreset(env, deviceId, regId, deviceName, now, fetchImpl,
  secretHash = '') {
  const meta = await presetMeta(env);
  let holder = null; // {ids, assigned, save()}
  if (meta) {
    if (meta.exp && meta.exp < now()) return null;
    const idx = presetShardOf(regId, Number(meta.shards));
    const shard = await presetShard(env, idx);
    if (!shard || !(regId in shard.ids)) return null;
    holder = {
      ids: shard.ids, assigned: shard.assigned,
      save: async () => {
        if (shard.assigned) delete shard.assigned[regId];
        await safePut(env, `preset:shard:${idx}`, JSON.stringify(shard));
      },
    };
  } else {
    const pool = await presetPool(env);
    if (!pool || !(regId in pool.ids)) return null;
    holder = {
      ids: pool.ids, assigned: pool.assigned,
      save: async () => {
        if (pool.assigned) delete pool.assigned[regId];
        await safePut(env, 'preset:pool', JSON.stringify(pool));
      },
    };
  }
  const v = holder.ids[regId];
  if (v === -1) return { error: 'used_reg' };
  if (v === 0) return { error: 'invalid_reg' }; // 未发放不可抢填
  const tgId = v;
  if ((holder.assigned?.[regId] ?? 0) < now()) return { error: 'expired_reg' };
  const member = await checkMember(env, tgId, fetchImpl);
  if (!member.ok) return { error: 'lookup_failed' };
  if (!member.inGroup) return { error: 'not_member', tg_id: tgId };
  await safePut(env, `regdone:${regId}`,
    JSON.stringify({ device_id: deviceId, tg_id: tgId }),
    { expirationTtl: REG_KV_TTL_SECONDS });
  const wrote = await bindDevice(env, deviceId, tgId, now, deviceName,
    secretHash);
  if (!wrote) return { error: 'quota_exceeded' };
  holder.ids[regId] = -1;
  await holder.save();
  await safeDelete(env, `regof:${tgId}`);
  return { ok: true, tgId };
}

// ---------------------------------------------------------------------------
// Mini App initData 验签（Telegram 官方算法，BOT_TOKEN 只在 secret）
// ---------------------------------------------------------------------------

async function hmacSha256(keyBytes, text) {
  const key = await crypto.subtle.importKey(
    'raw',
    keyBytes,
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const sig = await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(text));
  return new Uint8Array(sig);
}

function hex(bytes) {
  return [...bytes].map((b) => b.toString(16).padStart(2, '0')).join('');
}

/// 验 initData：secret = HMAC("WebAppData", BOT_TOKEN)，
/// hash = HMAC(secret, 排序后的 k=v\n 串)。通过回 user 对象，
/// 伪造/过期回 null。
/// 2026-12-13 深定根：新版客户端 initData 带 Ed25519 `signature`
/// 字段，官方 data-check-string 须同时排除 hash 与 signature；
/// 此前只排 hash，带 signature 的客户端验签恒失败、面板恒显
/// 「没拿到 TG 身份」（initData 明明有）。一并回细分原因供面板
/// 诊断显因（empty/no_hash/bad_signature/expired/no_user），
/// 分清「真没带身份」与「带了但验不过」。
export async function verifyInitDataDetailed(initData, botToken, nowSeconds) {
  if (typeof initData !== 'string' || !initData) {
    return { user: null, reason: 'empty' };
  }
  // 2026-12-13 bad_signature 定根：官方算法自构造 initData 线上实测
  // 验通（排除 signature），用户真机 hash 来源 initData 长度 544 却
  // bad_signature——个别客户端 hash 里 tgWebAppData 多一层编码，
  // 前端解一层后仍是 %3D/%26 形态，或旧客户端 hash 把 signature
  // 计入 data-check-string。服务端多路兜底：原文/再解一层 ×
  // 排除/计入 signature，任一验通即认；伪造仍全路拒。
  const candidates = [initData];
  try {
    const decoded = decodeURIComponent(initData);
    if (decoded !== initData) candidates.push(decoded);
  } catch (_) { /* 非法编码只走原文 */ }
  let sawHash = false;
  for (const candidate of candidates) {
    const params = new URLSearchParams(candidate);
    const hash = params.get('hash');
    if (!hash) continue;
    sawHash = true;
    for (const excludeSignature of [true, false]) {
      const pairs = [];
      for (const [k, v] of params.entries()) {
        if (k === 'hash') continue;
        if (excludeSignature && k === 'signature') continue;
        pairs.push(`${k}=${v}`);
      }
      pairs.sort();
      const secret = await hmacSha256(
        new TextEncoder().encode('WebAppData'),
        botToken,
      );
      const expected = hex(await hmacSha256(secret, pairs.join('\n')));
      if (expected !== hash.toLowerCase()) continue;
      const authDate = Number(params.get('auth_date') ?? 0);
      if (!authDate || nowSeconds - authDate > INITDATA_MAX_AGE_SECONDS) {
        return { user: null, reason: 'expired' };
      }
      try {
        const user = JSON.parse(params.get('user') ?? 'null');
        if (!user || typeof user.id !== 'number') {
          return { user: null, reason: 'no_user' };
        }
        return { user, reason: null };
      } catch (_) {
        return { user: null, reason: 'no_user' };
      }
    }
  }
  return { user: null, reason: sawHash ? 'bad_signature' : 'no_hash' };
}

export async function verifyInitData(initData, botToken, nowSeconds) {
  return (await verifyInitDataDetailed(initData, botToken, nowSeconds)).user;
}

// ---------------------------------------------------------------------------
// 最新 Release（动态读 GitHub，KV 缓存防限流，不写死版本）
// 以后每版发布面板自动最新，用户在面板软件下载页签找下载。
// ---------------------------------------------------------------------------

export function releaseNotesExcerpt(body, tag) {
  if (typeof body !== 'string') return '';
  // Stale-notes guard (2026-12-15): releases up to .135 carried the
  // frozen 2026.12.117 notes, and the group notice repeated them as
  // this version's 更新要点. If the notes name a version that is not
  // this release's, drop them instead of announcing another
  // version's changes.
  const tagVer = String(tag ?? '').replace(/^v/, '');
  const named = body.match(/20\d\d\.\d\d\.\d+/);
  if (tagVer && named && named[0] !== tagVer) return '';
  const lines = body.split(/\r?\n/)
    .map((l) => l.replace(/^#+\s*/, '').replace(/^[-*]\s*/, '')
      .replace(/\*\*/g, '').trim())
    .filter((l) => l && !/^https?:\/\//.test(l))
    .filter((l) => !/换签名|不能覆盖|须先卸载|自动注册|ID 自动填|旧绑定作废/.test(l));
  return lines.slice(0, 6).join('\n').slice(0, 600);
}

/// 壳更新提示用的最新版摘要（/check、claim 回执带 latest）：
/// 壳拿 tag 与本机版本比，有新版在鉴权页/签到页显「提示更新
/// 软件」入口（2026-12-14 用户令）。拉不到回 null，壳不显不锁。
function latestSummary(release) {
  if (!release?.tag) return null;
  // 2026-12-18 用户令：整包下载链接只在机器人网页面板里点
  // 「下载最新版」时弹窗给出；壳更新提示/机器人私聊/群里都
  // 不带下载链接，只引导打开面板。故摘要不再下发 apk_url/
  // page_url，壳侧「直接下载安装包」按钮随之为 null 自动隐藏，
  // 只剩「打开面板下载最新版」。
  return {
    tag: release.tag,
    published_at: release.published_at ?? null,
  };
}

/// 面板载荷里的 release：只给版本/包名/大小/要点，不带任何
/// 下载链接（打开面板不等于点下载）；链接只在点下载后经
/// /api/download-personal 验 initData+查在群才回，面板弹窗显。
function publicReleaseView(release) {
  if (!release) return release;
  return {
    tag: release.tag ?? null,
    published_at: release.published_at ?? null,
    notes: release.notes ?? '',
    sha256: release.sha256 ?? null,
    dynamic: !!release.dynamic,
    apk: release.apk
      ? { name: release.apk.name, size: release.apk.size ?? null }
      : null,
  };
}

/// 安装提示（2026-12-19 用户令纠正）：149 起换新钥，150 与
/// 149 同钥可直接覆盖不用卸载、数据保留；只有 148 及以前
/// 旧钥用户升 149/150 才须卸载重装。鉴权全手动：面板复制
/// ID 回软件粘贴绑定，不自动注册不自动填。面板点下载直接
/// 弹窗给下载链接，文案按此口径。
const RESIGN_FROM_TAG = 'v2026.12.149';
function tagVersionNum(tag) {
  const m = String(tag ?? '').match(/v?(\d+)\.(\d+)\.(\d+)/);
  return m ? Number(m[1]) * 1000000 + Number(m[2]) * 1000 + Number(m[3]) : 0;
}
function installNotice(tag) {
  if (tagVersionNum(tag) >= tagVersionNum(RESIGN_FROM_TAG)) {
    return {
      resign: false,
      lines: [
        '✅ 已装 149-152 的直接覆盖安装本版，不用卸载，书架/历史/收藏/已装站点/网盘登录态数据保留。',
        '⚠ 还在 148 及以前旧版的：149 起换了签名，须先卸载旧版再装本版（卸载清数据，装前先导出备份到 MYTV/db，装后导回）。',
        '鉴权全手动：装完打开软件，在面板复制鉴权 ID，回软件粘贴点验证绑定（一号一台）；不会自动注册、不会自动填 ID。',
        '点下面按钮直接下载安装包。',
      ],
    };
  }
  return {
    resign: false,
    lines: [
      '官方签名整包，覆盖安装数据保留。',
      '鉴权全手动：面板复制鉴权 ID，回软件粘贴验证绑定。',
    ],
  };
}

/// 发新版自动群通知（2026-12-14 用户令「每次发新版本机器人群里
/// 发通知」）：面板打开/软件 /check/机器人下载命令时顺带查最新
/// Release（10 分钟缓存），tag 与已通知标记不同才发；先落标记
/// 再发，标记写失败（额度满）就不发——宁可下次补发，不许同一
/// 版在群里刷屏。文案明示老版本装最新版、面板自动注册（群里
/// 鉴权进不去的是旧版本用户，截图还写频道鉴权，不查服务端）。
async function maybeNotifyRelease(env, fetchImpl, now, release) {
  try {
    if (!release?.tag) return false;
    const chatId = await groupChatId(env);
    if (!chatId) return false;
    if (notifiedMemCache.get(env.TG_AUTH) === release.tag) return false;
    const raw = await safeGet(env, 'notified:release');
    let notifiedTag = null;
    try { notifiedTag = raw ? JSON.parse(raw).tag : null; } catch (_) {}
    if (notifiedTag === release.tag) {
      notifiedMemCache.set(env.TG_AUTH, release.tag);
      return false;
    }
    const marked = await safePut(env, 'notified:release',
      JSON.stringify({ tag: release.tag, at: now() }));
    if (!marked) return false;
    notifiedMemCache.set(env.TG_AUTH, release.tag);
    const lines = [
      `📦 鸿蒙视界新版本 ${release.tag} 已发布`,
    ];
    if (release.notes) lines.push('', '更新要点：', release.notes);
    // 2026-12-18 用户令：群里只通知有新版，不发包、不带下载
    // 直链；下载链接只在网页面板点「下载最新版」时弹窗给出，
    // 群通知只引导打开面板（覆盖安装/手动绑定提示在面板弹窗内）。
    lines.push('',
      '点下面「打开面板」进软件下载页签，点「下载最新版」弹窗里拿下载链接；' +
      '群里不发安装包和下载链接。');
    const rows = [[
      { text: '打开面板', url: `https://t.me/${botUsernameOf(env)}?start=panel` },
    ]];
    await tgApi(env, 'sendMessage', {
      chat_id: chatId,
      text: lines.join('\n'),
      reply_markup: { inline_keyboard: rows },
    }, fetchImpl);
    return true;
  } catch (_) {
    return false;
  }
}

/// 面板访问计数+首次开户（面板改版个人中心）：每人每天只记
/// 一次（visits.ids 今日名单判重），新访客才写一次 visits；
/// 首次打开面板落 profile 一次。写失败不挡面板（计数显旧值）。
async function panelVisitStats(env, tgId, now) {
  const today = checkinDay(now());
  let visits = { day: today, today: 0, total: 0, ids: [] };
  const raw = await safeGet(env, 'visits');
  if (raw) {
    try {
      const rec = JSON.parse(raw);
      if (rec && typeof rec.total === 'number') visits = rec;
    } catch (_) {}
  }
  if (visits.day !== today) {
    visits = { day: today, today: 0, total: visits.total || 0, ids: [] };
  }
  const id = String(tgId);
  if (!visits.ids.includes(id)) {
    visits.ids.push(id);
    if (visits.ids.length > 5000) visits.ids = visits.ids.slice(-5000);
    visits.today += 1;
    visits.total += 1;
    await safePut(env, 'visits', JSON.stringify(visits));
  }
  const prof = await profileRecord(env, tgId);
  let firstAt = prof.first_at ?? null;
  if (!firstAt) {
    firstAt = now();
    prof.first_at = firstAt;
    await saveProfile(env, tgId, prof);
  }
  return { today: visits.today, total: visits.total, first_at: firstAt };
}

export async function latestRelease(env, fetchImpl, now, opts = {}) {
  const repo = env.RELEASE_REPO || DEFAULT_RELEASE_REPO;
  const fallback = {
    repo,
    tag: null,
    name: null,
    published_at: null,
    page_url: `https://github.com/${repo}/releases/latest`,
    apk: null,
    sha256: null,
    sha256_url: null,
    dynamic: false,
  };
  const mem = releaseMemCache.get(env.TG_AUTH);
  if (mem && now() - mem.at < RELEASE_CACHE_SECONDS) return mem.data;
  let stale = mem?.data ?? null;
  const cached = await safeGet(env, 'cache:release');
  if (cached) {
    try {
      const rec = JSON.parse(cached);
      if (rec.data?.direct === true && rec.data.tag) stale = rec.data;
      if (rec.data?.direct === true &&
          now() - rec.at < RELEASE_CACHE_SECONDS) {
        releaseMemCache.set(env.TG_AUTH, rec);
        return rec.data;
      }
    } catch (_) {
      // 缓存坏了就现拉。
    }
  }
  // 失败负缓存内直接回旧缓存/兜底，不现拉（见 releaseFailCache）。
  const failAt = releaseFailCache.get(env.TG_AUTH) ?? 0;
  if (now() - failAt < RELEASE_FAIL_CACHE_SECONDS) {
    return stale ?? fallback;
  }
  try {
    // opts.fromList：releaseList 兜底回调本函数时禁止再走列表路，
    // 否则列表拉不到→兜底→列表→兜底无限递归锤 GitHub，接口挂
    // 到面板超时、令牌限流自我维持（2026-12-17 群反馈下不了、
    // 面板下载接口超时其它接口好定根，本地 mock 403 已复现）。
    if (env.GH_BUILD_TOKEN && !opts.fromList) {
      // 最新版停草稿不发布时 releases/latest 读不到：带令牌读
      // 列表第一条带 APK 的（含草稿）作最新版。
      const list = await releaseList(env, fetchImpl, now);
      if (list.length) {
        const first = list[0];
        const data = { ...first, dynamic: true, direct: true,
          sha256: null, sha256_url: null };
        releaseMemCache.set(env.TG_AUTH, { at: now(), data });
        return data;
      }
      // 列表路已试过且兜底也失败（负缓存已落）：不再重复拉
      // releases/latest，一次失败总共最多两次 GitHub 调用。
      if (now() - (releaseFailCache.get(env.TG_AUTH) ?? 0) <
          RELEASE_FAIL_CACHE_SECONDS) {
        return stale ?? fallback;
      }
    }
    const res = await fetchImpl(
      `https://api.github.com/repos/${repo}/releases/latest`,
      {
        headers: {
          'user-agent': 'hongmeng-tg-auth-worker',
          accept: 'application/vnd.github+json',
        },
        signal: timeoutSignal(8000),
      },
    );
    if (res.status !== 200) {
      releaseFailCache.set(env.TG_AUTH, now());
      return stale ?? fallback; // GitHub 限流/抽风先显旧缓存，不显读取失败
    }
    const rel = await res.json();
    const assets = Array.isArray(rel.assets) ? rel.assets : [];
    const apk = pickOfficialApk(assets);
    const shaAsset = assets.find((a) => /\.sha256$/i.test(a.name ?? ''));
    const data = {
      repo,
      tag: rel.tag_name ?? null,
      name: rel.name ?? null,
      published_at: rel.published_at ?? null,
      page_url: rel.html_url ?? fallback.page_url,
      apk: apk
        ? {
            name: apk.name,
            url: apk.browser_download_url,
            size: apk.size ?? null,
          }
        : null,
      // GitHub 资产 digest（sha256:…）与 .sha256 附件二选一同显。
      sha256:
        typeof apk?.digest === 'string' && apk.digest.startsWith('sha256:')
          ? apk.digest.slice('sha256:'.length)
          : null,
      sha256_url: shaAsset?.browser_download_url ?? null,
      // 更新要点摘录（发版群通知+面板下载页用）：发布说明前几行，
      // 去 markdown 标记截断，不编造。
      notes: releaseNotesExcerpt(rel.body, rel.tag_name),
      dynamic: true,
      direct: true,
    };
    releaseMemCache.set(env.TG_AUTH, { at: now(), data });
    // KV 缓存写失败（写额度满）不抛错：内存缓存+旧缓存够用。
    try {
      await env.TG_AUTH.put(
        'cache:release',
        JSON.stringify({ at: now(), data }),
        { expirationTtl: 86400 },
      );
    } catch (_) {}
    return data;
  } catch (_) {
    releaseFailCache.set(env.TG_AUTH, now());
    return stale ?? fallback;
  }
}

// ---------------------------------------------------------------------------
// 下载选择（2026-12-16 用户令照截图视频可选择）：机器人私聊依次
// 选版本 → 选手机/电视 → 选架构 → 下载须知同意 → 生成注入个人
// 包。版本与安装包全从 GitHub Release 列表真读（资产名判设备/
// 架构），没包的组合明示暂无、绝不拿别的包冒充（不能漏）。
// 选择状态存 KV dl:sel:<tg_id>，30 分钟过期重选。
// ---------------------------------------------------------------------------
const DL_SEL_TTL_SECONDS = 30 * 60;
const DL_DEVICES = [
  { id: 'phone', label: '手机版' },
  { id: 'tv', label: '电视版' },
];
const DL_ARCHES = ['arm64-v8a', 'armeabi-v7a', 'x86_64'];
const dlDeviceLabel = (id) =>
  DL_DEVICES.find((d) => d.id === id)?.label ?? '手机版';

// 专属签名证书（2026-12-17 用户令取代预设100选签名）：不预设
// 签名、领取不选证书，机器人按 TG 账号自动分发 30 万池里的一张
// 专属证书绑定本人（assignCert），未签名基础包注入后用本人证书
// 签名私发。覆盖装口径：本人证书包覆盖装不上官方签名旧版，须
// 卸载重装、数据不保留；以后领取同一证书可覆盖装保留数据。
const CERT_CLAIM_TEXT =
  '机器人分发你的专属签名证书，一人一证书绑定TG账号，用你的证书签名注入。';
const CERT_COVER_TEXT =
  '本人证书包覆盖装不上官方签名旧版，须先卸载旧版再装、数据不保留；' +
  '以后领取同一证书可覆盖装保留数据。';

/// 资产名判设备/架构：名带 tv/leanback 是电视版，其余手机版；
/// 架构认 arm64-v8a/armeabi-v7a/x86_64/universal，名里没写架构
/// 的按现行唯一构建 arm64-v8a（只出 v8a 单架构）。
function classifyApkAsset(name) {
  const n = String(name ?? '').toLowerCase();
  const device = /(^|[-_.])tv([-_.]|$)|television|leanback/.test(n)
    ? 'tv' : 'phone';
  let arch = 'arm64-v8a';
  if (/armeabi|arm[-_]?v7/.test(n)) arch = 'armeabi-v7a';
  else if (/x86[-_]64/.test(n)) arch = 'x86_64';
  else if (/universal|[-_.]all[-_.]/.test(n)) arch = 'universal';
  return { device, arch };
}

/// 官方签名包挑选（2026-12-17 核查：旧口径资产取第一个 APK，
/// Release 里混入测试版/未签名基础包/debug 包且排在前面时
/// 直下会把错包发给用户）。测试/未签名/debug 资产一律不作
/// 官方包；其余按 hmfq 前缀+arm64+手机版打分取最高。
export function pickOfficialApk(apks) {
  let best = null;
  let bestScore = -Infinity;
  for (const a of apks ?? []) {
    const n = String(a?.name ?? '').toLowerCase();
    if (!n.endsWith('.apk')) continue;
    if (/unsigned|hmys|yingshi|test|debug/.test(n)) continue;
    let score = 0;
    if (n.startsWith('hmfq-')) score += 10;
    if (n.includes('arm64')) score += 5;
    if (/(^|[-_.])tv([-_.]|$)|leanback/.test(n)) score -= 3;
    if (/armeabi|arm[-_]?v7|x86/.test(n)) score -= 3;
    if (score > bestScore) { bestScore = score; best = a; }
  }
  return best;
}

function parseReleaseItem(rel, repo) {
  const assets = Array.isArray(rel.assets) ? rel.assets : [];
  const apks = assets
    .filter((a) => /\.apk$/i.test(a.name ?? ''))
    .map((a) => ({
      name: a.name,
      url: a.browser_download_url,
      size: a.size ?? null,
      ...classifyApkAsset(a.name),
    }));
  return {
    repo,
    tag: rel.tag_name ?? null,
    name: rel.name ?? null,
    published_at: rel.published_at ?? null,
    page_url: rel.html_url ??
      `https://github.com/${repo}/releases/latest`,
    notes: releaseNotesExcerpt(rel.body, rel.tag_name),
    draft: !!rel.draft,
    prerelease: !!rel.prerelease,
    apks,
    apk: pickOfficialApk(apks),
  };
}

/// 可下载版本只认最新版一条（2026-12-17 用户令：出新版历史版
/// 不要出现）。列表只取带 APK 的第一条，历史版不进选择、旧消息
/// 点历史版回调也查不到该版被拦回最新版；列表拉不到退回最新版
/// 一条兜底。
async function releaseList(env, fetchImpl, now) {
  const mem = releaseListMemCache.get(env.TG_AUTH);
  if (mem && now() - mem.at < RELEASE_CACHE_SECONDS) return mem.data;
  const repo = env.RELEASE_REPO || DEFAULT_RELEASE_REPO;
  try {
    const res = await fetchImpl(
      `https://api.github.com/repos/${repo}/releases?per_page=10`,
      {
        headers: {
          'user-agent': 'hongmeng-tg-auth-worker',
          accept: 'application/vnd.github+json',
          // 只读公开正式版：草稿/未签名基础包绝不进下载列表。
          ...(env.GH_BUILD_TOKEN
            ? { authorization: `Bearer ${env.GH_BUILD_TOKEN}` } : {}),
        },
        signal: timeoutSignal(8000),
      },
    );
    if (res.status === 200) {
      const arr = await res.json();
      if (Array.isArray(arr)) {
        // 直下只认正式版：草稿/预发布（热补丁、测试预发）不进
        // 下载，tag 须是整包版本号形，资产须有官方签名包。
        const list = arr.filter((r) => !r.draft && !r.prerelease)
          .map((r) => parseReleaseItem(r, repo))
          .filter((r) => /^v\d+\.\d+\.\d+$/.test(r.tag ?? '') && r.apk)
          .slice(0, 1);
        if (list.length) {
          releaseListMemCache.set(env.TG_AUTH, { at: now(), data: list });
          return list;
        }
      }
    }
  } catch (_) { /* 落到最新版兜底 */ }
  // fromList 防与 latestRelease 互相递归（2026-12-17 定根）。
  const latest = await latestRelease(env, fetchImpl, now,
    { fromList: true });
  if (!latest?.tag || !latest.apk?.url) return [];
  return [{
    ...latest,
    apks: [{ ...latest.apk, ...classifyApkAsset(latest.apk.name) }],
  }];
}

async function getDownloadSel(env, tgId, now) {
  const raw = await safeGet(env, `dl:sel:${tgId}`);
  if (!raw) return null;
  try {
    const sel = JSON.parse(raw);
    return sel && sel.exp > now() ? sel : null;
  } catch (_) { return null; }
}

async function putDownloadSel(env, tgId, now, patch) {
  const sel = {
    ...(await getDownloadSel(env, tgId, now) ?? {}),
    ...patch,
    exp: now() + DL_SEL_TTL_SECONDS,
  };
  delete sel.sign; // 选签名步已摘，旧选择残留 sign 一并清掉
  await safePut(env, `dl:sel:${tgId}`, JSON.stringify(sel),
    { expirationTtl: DL_SEL_TTL_SECONDS });
  return sel;
}

/// 选的组合对应的真资产；universal 包通吃架构，其余须全对上。
function findSelAsset(release, sel) {
  if (!release || !sel?.device || !sel?.arch) return null;
  return release.apks.find((a) => a.device === sel.device &&
    (a.arch === sel.arch || a.arch === 'universal')) ?? null;
}

// 观看排行口径：env.SITES_JSON 可覆盖（[{name,desc,url?}]），
// 未配时给壳内分区清单（不编造站址），接口状态/线路测速面板实测。
function siteHall(env) {
  if (env.SITES_JSON) {
    try {
      const parsed = JSON.parse(env.SITES_JSON);
      if (Array.isArray(parsed)) return parsed;
    } catch (_) {
      // 配置坏了退回默认清单。
    }
  }
  return [
    { name: '影视区', desc: '内置影视站点，验证通过后在软件内打开' },
    { name: '短剧区', desc: '短剧与成人短剧档' },
    { name: '直播区', desc: '直播源安装后在软件内观看' },
    { name: '演员库', desc: '导入数据库后解锁女优库与影片榜' },
    { name: '插件市场', desc: '站点合集与插件在软件市场内安装' },
  ];
}

// ---------------------------------------------------------------------------
// 面板全量对齐（2026-12-14 用户发 8 张同类面板截图令「机器人面板」
// 「改成一样的」）：版式/卡片/页签/配色形态照截图，名称文案内容
// 用咱们自己的。接口状态/线路测速/观看排行/下载列表/等级进度/
// 今日任务/每日答题/补签卡/成就徽章/我的关注/邀请好友/添加到
// 桌面/主题色，数据全走真实存储，拿不到显 — 不编造。站点列表
// 用户令「等我更新」：大厅留搜索/分类/推荐/动态接口与占位，
// 站点数据等用户更新再填，不自行编站点列表。
// 存储（profile:<tg_id> 扩展，写只在状态变化时，每人每天限写）：
//   {first_at, tasks:{day,claimed:{}}, quiz:{day,answers,correct},
//    quiz_correct_total, makeup_cards, badges:[], follow:[],
//    notify_new, invite_count, invite_points, invited_by,
//    invite_awarded, desktop_claimed, fetched, reports, theme}
//   probe:log → {items:[{at,ok:{vercel,cf,panel,download}}]}
//    接口探活记录（5 分钟节流一写，算近 24 小时可用率）
// 积分总账在 checkin:<tg_id>.points（签到+任务+答题+徽章+邀请
// 同账，等级/积分榜同口径），addPoints 是唯一加分入口。
// ---------------------------------------------------------------------------

async function profileRecord(env, tgId) {
  const raw = await safeGet(env, `profile:${tgId}`);
  try {
    const p = raw ? JSON.parse(raw) : null;
    return p && typeof p === 'object' ? p : {};
  } catch (_) { return {}; }
}

async function saveProfile(env, tgId, prof) {
  return safePut(env, `profile:${tgId}`, JSON.stringify(prof));
}

function userNameOf(user, fallback = '') {
  return String(user?.first_name || user?.username || fallback || '')
    .slice(0, 40);
}

/// 积分加减唯一入口：落 checkin 记录 points + 同步积分榜。
/// 没签过到的人先建空记录（day 空不算签到），任务/答题分照记。
async function addPoints(env, tgId, name, amount) {
  const prev = await checkinRecord(env, tgId);
  const rec = {
    day: prev?.day ?? '',
    streak: prev?.streak ?? 0,
    gained: prev?.gained ?? 0,
    points: Math.max(0, (prev?.points ?? 0) + amount),
    balance: Math.max(0, checkinBalance(prev) + amount),
    keepalive_until: prev?.keepalive_until ?? null,
    exchanges: prev?.exchanges ?? [],
    total_days: prev?.total_days ?? 0,
    makeup: prev?.makeup ?? false,
    last_at: prev?.last_at ?? 0,
    name: name || prev?.name || '',
  };
  await safePut(env, `checkin:${tgId}`, JSON.stringify(rec));
  await updateCheckinBoard(env, tgId, rec.name, rec);
  return rec.points;
}

function levelProgress(points) {
  const sorted = [...CHECKIN_LEVELS].sort((a, b) => a[0] - b[0]);
  let cur = sorted[0];
  let next = null;
  for (const lv of sorted) {
    if (points >= lv[0]) cur = lv;
    else { next = lv; break; }
  }
  return {
    level: cur[1],
    points,
    next_level: next ? next[1] : null,
    next_at: next ? next[0] : null,
    remain: next ? next[0] - points : 0,
    percent: next
      ? Math.min(100, Math.round(
        (points - cur[0]) / (next[0] - cur[0]) * 100))
      : 100,
  };
}

// 每日答题题库（自有题目，讲咱们软件用法；按天轮换 3 题）。
const QUIZ_POOL = [
  { q: '鸿蒙视界注册要在哪个群里？', options: ['鸿蒙群', '任意群', '不用进群', '频道评论区'], answer: 0 },
  { q: '每天签到保活在哪里签？', options: ['软件设置', '机器人面板个人中心', '插件市场', '直播页'], answer: 1 },
  { q: '已绑定没签到打开软件会怎样？', options: ['直接进界面', '提示去群里签到', '自动卸载', '锁死账号'], answer: 0 },
  { q: '换手机重新绑定后旧设备凭证会怎样？', options: ['继续能用', '作废', '自动同步', '变成注册 ID'], answer: 1 },
  { q: '注册 ID 有效期多久？', options: ['10 分钟', '1 小时', '24 小时', '永久'], answer: 2 },
  { q: '反馈问题找哪个机器人？', options: ['@wodepachon_bot 段德', '任意机器人', '群管理员私聊', '不用反馈'], answer: 0 },
  { q: '直播内置源装插件后没了怎么办？', options: ['删插件市场直播源', '升级最新版进直播页自动恢复', '重装软件', '换账号'], answer: 1 },
  { q: '磁力点开在哪里播放？', options: ['直播区', '外部浏览器', '软件播放器点播', '不能播'], answer: 2 },
  { q: '老版本鉴权进不去先做什么？', options: ['反复换注册 ID', '装最新版打开面板自动注册', '退群重进', '清数据'], answer: 1 },
];

export function quizForDay(day) {
  let seed = 0;
  for (const ch of String(day)) seed = (seed * 31 + ch.charCodeAt(0)) >>> 0;
  const picked = [];
  for (let i = 0; picked.length < 3 && i < QUIZ_POOL.length * 2; i++) {
    const idx = (seed + i * 4) % QUIZ_POOL.length;
    if (!picked.includes(idx)) picked.push(idx);
  }
  return picked;
}

function quizView(prof, today) {
  const idxs = quizForDay(today);
  const done = prof.quiz?.day === today;
  return {
    questions: idxs.map((i) => ({
      q: QUIZ_POOL[i].q, options: QUIZ_POOL[i].options,
    })),
    answered: done,
    correct: done ? (prof.quiz.correct ?? 0) : null,
    answers: done ? (prof.quiz.answers ?? []) : null,
    right: done ? idxs.map((i) => QUIZ_POOL[i].answer) : null,
  };
}

const TASK_DEFS = [
  ['quiz', '完成每日答题（3 题）', 5],
  ['hall', '打开观看排行', 5],
];

function tasksView(prof, today, signedToday) {
  const claimed = prof.tasks?.day === today
    ? (prof.tasks.claimed ?? {}) : {};
  const doneMap = {
    quiz: prof.quiz?.day === today,
    hall: !!claimed.hall,
  };
  const tasks = TASK_DEFS.map(([key, name, points]) => ({
    key, name, points,
    done: !!doneMap[key],
    claimed: !!claimed[key],
  }));
  const allClaimed = tasks.every((t) => t.claimed);
  return {
    tasks,
    all_done: tasks.every((t) => t.done),
    all_claimed: !!claimed.all,
    all_points: 20,
    can_claim_all: allClaimed && !claimed.all,
  };
}

function badgeDefs(stats) {
  return [
    ['report', '🛠 报障达人', '反馈被收录 10 次', stats.reports, 10],
    ['streak7', '📅 连签一周', '连签达到 7 天', stats.streak, 7],
    ['streak30', '🗓 连签一月', '连签达到 30 天', stats.streak, 30],
    ['streak100', '💯 百日连签', '连签达到 100 天', stats.streak, 100],
    ['quiz30', '🧠 答题全对王', '每日答题累计答对 30 题', stats.quiz_correct, 30],
    ['invite5', '🎁 邀请达人', '成功邀请 5 人开户', stats.invite_count, 5],
    ['lv50', '🍃 常客纪念', '积分达到 50 分', stats.points, 50],
    ['lv200', '🌿 熟客纪念', '积分达到 200 分', stats.points, 200],
    ['lv500', '⭐ 老友纪念', '积分达到 500 分', stats.points, 500],
  ];
}

/// 成就徽章墙：达成自动结算 +20 分（每枚只奖一次，落 profile）。
async function badgesView(env, user, prof, stats) {
  const claimed = new Set(prof.badges ?? []);
  let gained = 0;
  const badges = badgeDefs(stats).map(([key, name, desc, progress, target]) => {
    const done = progress >= target;
    if (done && !claimed.has(key)) {
      claimed.add(key);
      gained += 20;
    }
    return {
      key, name, desc, target,
      progress: Math.min(progress, target),
      percent: Math.min(100, Math.round(progress / target * 100)),
      done,
    };
  });
  if (gained > 0) {
    prof.badges = [...claimed];
    await saveProfile(env, user.id, prof);
    stats.points = await addPoints(env, user.id, userNameOf(user), gained);
  }
  return { badges, gained, claimed_count: claimed.size };
}

function inviteCodeOf(tgId) {
  return 'inv_' + Number(tgId).toString(36);
}

function inviteeOfCode(code) {
  const m = /^inv_([0-9a-z]+)$/.exec(String(code ?? ''));
  if (!m) return null;
  const id = parseInt(m[1], 36);
  return Number.isFinite(id) && id > 0 ? id : null;
}

/// 邀请好友：好友进鸿蒙群并开户（绑定/拿到注册 ID）双方各 +50。
/// 只奖一次；邀请人计数/积分落其 profile 并私发通知。
async function maybeAwardInvite(env, fetchImpl, now, user, code,
  member, opened) {
  try {
    const inviterId = inviteeOfCode(code);
    const prof = await profileRecord(env, user.id);
    if (inviterId && inviterId !== Number(user.id) && !prof.invited_by) {
      prof.invited_by = inviterId;
      await saveProfile(env, user.id, prof);
    }
    if (!prof.invited_by || prof.invite_awarded) return false;
    if (!member?.ok || !member.inGroup || !opened) return false;
    prof.invite_awarded = true;
    await saveProfile(env, user.id, prof);
    await addPoints(env, user.id, userNameOf(user), 50);
    const inviterProf = await profileRecord(env, prof.invited_by);
    inviterProf.invite_count = (inviterProf.invite_count ?? 0) + 1;
    inviterProf.invite_points = (inviterProf.invite_points ?? 0) + 50;
    await saveProfile(env, prof.invited_by, inviterProf);
    await addPoints(env, prof.invited_by, inviterProf.name || '', 50);
    try {
      await tgApi(env, 'sendMessage', {
        chat_id: prof.invited_by,
        text: '🎁 你邀请的好友已进鸿蒙群开户，双方各 +50 积分。',
      }, fetchImpl);
    } catch (_) {}
    return true;
  } catch (_) {
    return false;
  }
}

// 接口状态探活：Vercel 主路/CF 兜底/面板/下载四线真实探活，
// 5 分钟节流落一条记录算近 24 小时可用率（截图形态）。
const lineProbeCache = new WeakMap();
async function probeLines(env, fetchImpl, now, release) {
  const mem = lineProbeCache.get(env.TG_AUTH);
  if (mem && now() - mem.at < 300) return mem.data;
  const targets = [
    ['vercel', 'Vercel 主路',
      env.LINE_VERCEL_URL || 'https://hongmeng-tg-auth.vercel.app/api/ping'],
    ['cf', 'CF 兜底路',
      env.LINE_CF_URL || 'https://tgauth.ystv.top/api/ping'],
    ['panel', '鸿蒙面板', panelUrlOf(env)],
    // 下载分发探活只探面板本身，不带安装包/Release 链接
    // （2026-12-18：链接只在面板点下载时弹窗给出）。
    ['download', '下载分发', panelUrlOf(env)],
  ];
  const lines = await Promise.all(targets.map(async ([key, name, url]) => {
    const t0 = Date.now();
    try {
      const res = await fetchImpl(url, { method: 'GET' });
      const ok = res && (res.status == null || res.status < 400);
      return { key, name, ok: !!ok, ms: ok ? Date.now() - t0 : null };
    } catch (_) {
      return { key, name, ok: false, ms: null };
    }
  }));
  let items = [];
  const raw = await safeGet(env, 'probe:log');
  try { items = raw ? (JSON.parse(raw).items ?? []) : []; } catch (_) {}
  if (!Array.isArray(items)) items = [];
  const last = items[items.length - 1];
  if (!last || now() - last.at >= 300) {
    const okMap = {};
    for (const l of lines) okMap[l.key] = l.ok ? 1 : 0;
    items.push({ at: now(), ok: okMap });
    items = items.filter((it) => now() - it.at < 24 * 3600).slice(-288);
    await safePut(env, 'probe:log', JSON.stringify({ items }));
  }
  const recent = items.filter((it) => now() - it.at < 24 * 3600);
  for (const l of lines) {
    const samples = recent.filter((it) => it.ok && l.key in it.ok);
    l.availability = samples.length
      ? Math.round(samples.reduce((s, it) => s + it.ok[l.key], 0) /
        samples.length * 1000) / 10
      : null;
  }
  const data = { at: now(), lines };
  lineProbeCache.set(env.TG_AUTH, { at: now(), data });
  return data;
}

/// 面板动作接口（任务/答题/补签/关注/邀请桌面/主题）：initData
/// 验签在入口做，这里只认已验 user；群外不回口径同反馈。
async function panelAction(env, fetchImpl, now, user, body) {
  const today = checkinDay(now());
  const prof = await profileRecord(env, user.id);
  const name = userNameOf(user);
  const action = String(body.action ?? '');
  const member = await checkMember(env, user.id, fetchImpl,
    {});
  if (!member.ok) return { error: 'lookup_failed' };
  if (!member.inGroup) return { error: 'not_member' };
  if (!prof.tasks || prof.tasks.day !== today) {
    prof.tasks = { day: today, claimed: {} };
  }
  const claimed = prof.tasks.claimed;
  let gained = 0;
  const claim = async (key, points) => {
    if (claimed[key]) return false;
    claimed[key] = true;
    gained += points;
    return true;
  };
  if (action === 'quiz') {
    if (prof.quiz?.day === today) {
      return { ok: true, already: true, quiz: quizView(prof, today) };
    }
    const idxs = quizForDay(today);
    const answers = Array.isArray(body.answers)
      ? body.answers.slice(0, 3).map((a) => Number(a)) : [];
    if (answers.length < 3) return { error: 'incomplete' };
    const correct = idxs.filter(
      (qi, i) => answers[i] === QUIZ_POOL[qi].answer).length;
    prof.quiz = { day: today, answers, correct };
    prof.quiz_correct_total = (prof.quiz_correct_total ?? 0) + correct;
    gained += correct * 5;
    await claim('quiz', 5);
  } else if (action === 'task') {
    const key = String(body.key ?? '');
    const ck = await checkinStatus(env, user.id, now);
    if (key === 'hall') {
      await claim('hall', 5);
    } else if (key === 'quiz') {
      if (prof.quiz?.day !== today) return { error: 'not_done' };
      await claim('quiz', 5);
    } else {
      return { error: 'bad_action' };
    }
  } else if (action === 'buy_makeup') {
    const rec = await checkinRecord(env, user.id);
    if ((rec?.points ?? 0) < 100) return { error: 'points_low' };
    gained -= 100;
    prof.makeup_cards = (prof.makeup_cards ?? 0) + 1;
  } else if (action === 'use_makeup') {
    if (!(prof.makeup_cards > 0)) return { error: 'no_card' };
    const rec = await checkinRecord(env, user.id);
    if (!rec || rec.day === today) return { error: 'not_needed' };
    if (rec.day > checkinPrevDay(today, 2)) return { error: 'not_needed' };
    // 补昨天：连签不断，今天签到接着算；补签不补发积分。
    rec.day = checkinPrevDay(today);
    rec.total_days = (rec.total_days ?? 0) + 1;
    rec.makeup = true;
    await safePut(env, `checkin:${user.id}`, JSON.stringify(rec));
    prof.makeup_cards -= 1;
  } else if (action === 'follow') {
    const site = String(body.site ?? '').trim().slice(0, 64);
    if (!site) return { error: 'bad_action' };
    const follow = new Set(prof.follow ?? []);
    if (follow.has(site)) follow.delete(site);
    else follow.add(site);
    prof.follow = [...follow].slice(0, 100);
  } else if (action === 'notify_new') {
    prof.notify_new = body.on === true;
  } else if (action === 'desktop') {
    if (!prof.desktop_claimed) {
      prof.desktop_claimed = true;
      gained += 20;
    }
  } else if (action === 'theme') {
    const theme = String(body.theme ?? '');
    if (!['rose', 'green', 'blue', 'purple', 'black'].includes(theme)) {
      return { error: 'bad_action' };
    }
    prof.theme = theme;
  } else {
    return { error: 'bad_action' };
  }
  // 今日任务全完成额外 +20（三项都领过自动结算，只奖一次）。
  if (TASK_DEFS.every(([k]) => claimed[k]) && !claimed.all) {
    claimed.all = true;
    gained += 20;
  }
  await saveProfile(env, user.id, prof);
  const points = gained !== 0
    ? await addPoints(env, user.id, name, gained)
    : (await checkinRecord(env, user.id))?.points ?? 0;
  const ck = await checkinStatus(env, user.id, now);
  return {
    ok: true,
    gained,
    points,
    level: levelProgress(points),
    tasks: tasksView(prof, today, ck.signed_today),
    quiz: quizView(prof, today),
    makeup_cards: prof.makeup_cards ?? 0,
    follow: prof.follow ?? [],
    notify_new: !!prof.notify_new,
    desktop_claimed: !!prof.desktop_claimed,
    theme: prof.theme || 'rose',
  };
}

// ---------------------------------------------------------------------------
// 机器人按钮面板
// ---------------------------------------------------------------------------


// ---------------------------------------------------------------------------
// 反馈/bug 收集（2026-12-14 用户令「让段德接收反馈问题 给你 你收集
// bug 来改善」）：共用代码，/bot 与 /bot2（段德，接线即生效）同路；
// 群外不回口径不变，只认鸿蒙群成员。反馈落 feedback:log（最近 200
// 条），管理员（用户本人）/bugs 拉可读清单，主代理照清单派工改善；
// 每条新反馈同时私发管理员一份（管理员没跟该机器人私聊过则发不到，
// 清单仍在存储里不丢）。
// ---------------------------------------------------------------------------

const FEEDBACK_ADMIN_ID = '8670231448';
const FEEDBACK_DAILY_LIMIT = 5;
const FEEDBACK_LOG_CAP = 200;
const FEEDBACK_PENDING_SECONDS = 10 * 60;
// 同人同内容短时重复提交（面板连点/重试）只收一条：10 分钟内
// 同 tg_id + 同文本 + 同截图视为重复，不重复落账、不重复私发
// 管理员、不占每日条数（2026-12-14 实报同一条私发 3 遍）。
const FEEDBACK_DEDUP_SECONDS = 10 * 60;

function feedbackVersionOf(text, given) {
  const g = String(given ?? '').trim().slice(0, 32);
  if (g) return g;
  const m = String(text ?? '').match(/(?:v?20\d{2}\.)?12\.\d{2,3}/);
  return m ? m[0] : '';
}

async function feedbackLog(env) {
  const raw = await safeGet(env, 'feedback:log');
  try {
    const items = raw ? JSON.parse(raw).items : [];
    return Array.isArray(items) ? items : [];
  } catch (_) { return []; }
}

/// 收一条反馈：查在群（群外静默不收）+ 每人每天限 5 条防刷。
/// 返回 {ok} / {error:'not_member'|'lookup_failed'|'rate_limited'|'empty'|'quota_exceeded'}
async function submitFeedback(env, fetchImpl, now, user,
  { text = '', photoFileId = '', version = '', source = 'bot' } = {}) {
  const clean = String(text ?? '').trim().slice(0, 2000);
  if (!clean && !photoFileId) return { error: 'empty' };
  const member = await checkMember(env, user.id, fetchImpl,
    { cachePositive: true });
  if (!member.ok) return { error: 'lookup_failed' };
  if (!member.inGroup) return { error: 'not_member' };
  const day = checkinDay(now());
  const rateKey = `feedback:rate:${user.id}:${day}`;
  const used = Number(await safeGet(env, rateKey)) || 0;
  // 去重先于限流判定：重复提交回执照常（ok+duplicate），不占
  // 条数、不再私发管理员。内容归一（空白折叠）后比对。
  const norm = clean.replace(/\s+/g, ' ');
  const existing = await feedbackLog(env);
  const dup = existing.some((it) =>
    String(it.tg_id) === String(user.id) &&
    String(it.text ?? '').replace(/\s+/g, ' ') === norm &&
    String(it.photo_file_id ?? '') === String(photoFileId || '') &&
    now() - (it.at ?? 0) >= 0 &&
    now() - (it.at ?? 0) <= FEEDBACK_DEDUP_SECONDS);
  if (dup) {
    return { ok: true, duplicate: true,
      left: Math.max(0, FEEDBACK_DAILY_LIMIT - used) };
  }
  if (used >= FEEDBACK_DAILY_LIMIT) return { error: 'rate_limited' };
  const bound = await boundRecord(env, user.id);
  const item = {
    id: `${now()}-${user.id}`,
    tg_id: String(user.id),
    name: [user.first_name, user.last_name].filter(Boolean).join(' ')
      .slice(0, 64),
    username: String(user.username ?? '').slice(0, 64),
    text: clean,
    photo_file_id: photoFileId || '',
    version: feedbackVersionOf(clean, version),
    device: bound?.device_name || '',
    source,
    at: now(),
  };
  const items = existing;
  items.push(item);
  const kept = items.slice(-FEEDBACK_LOG_CAP);
  if (!await safePut(env, 'feedback:log', JSON.stringify({ items: kept }))) {
    return { error: 'quota_exceeded' };
  }
  await safePut(env, rateKey, String(used + 1),
    { expirationTtl: 2 * 24 * 3600 });
  // 报障贡献计数（成就徽章墙）：写失败不挡反馈已收录。
  try {
    const prof = await profileRecord(env, user.id);
    prof.reports = (prof.reports ?? 0) + 1;
    await saveProfile(env, user.id, prof);
  } catch (_) {}
  // 私发管理员一份（收集出口）：发不到不影响已落存储。
  if (String(user.id) !== FEEDBACK_ADMIN_ID) {
    try {
      await tgApi(env, 'sendMessage', {
        chat_id: FEEDBACK_ADMIN_ID,
        text: '🐞 新反馈\n' + feedbackLine(item),
      }, fetchImpl);
    } catch (_) {}
  }
  return { ok: true, item, left: FEEDBACK_DAILY_LIMIT - used - 1 };
}

/// 清单一行（管理员 /bugs 与私发通知同格式，主代理照此派工）。
function feedbackLine(item) {
  const when = new Date((item.at ?? 0) * 1000).toISOString()
    .slice(0, 16).replace('T', ' ');
  const who = item.username ? `@${item.username}` : (item.name || '-');
  const bits = [`[${when} UTC] ${who} (TG ${item.tg_id})`];
  if (item.version) bits.push(`版本 ${item.version}`);
  if (item.device) bits.push(`设备 ${item.device}`);
  bits.push(`来源 ${item.source || 'bot'}`);
  let line = bits.join(' · ') + '\n' + (item.text || '（只有截图）');
  if (item.photo_file_id) line += `\n截图 file_id: ${item.photo_file_id}`;
  return line;
}

async function feedbackListText(env, limit = 20) {
  const items = await feedbackLog(env);
  if (!items.length) return '反馈清单：暂无反馈。';
  const shown = items.slice(-Math.max(1, Math.min(limit, 50))).reverse();
  return `反馈清单（共 ${items.length} 条，显示最近 ${shown.length} 条）：\n\n` +
    shown.map((it, i) => `${i + 1}. ${feedbackLine(it)}`).join('\n\n');
}

/// 管理员只读反馈清单（收集轮读 feedback:log 用）：只读不写，
/// since 为秒级时间戳增量拉，limit 上限 200，最新在前。
async function feedbackListView(env, { limit = 50, since = 0 } = {}) {
  const items = await feedbackLog(env);
  const sinceSec = Number(since) || 0;
  const filtered = sinceSec
    ? items.filter((it) => (it.at ?? 0) > sinceSec) : items;
  const n = Math.max(1, Math.min(Number(limit) || 50, FEEDBACK_LOG_CAP));
  return { ok: true, total: items.length,
    items: filtered.slice(-n).reverse() };
}

const FEEDBACK_PROMPT =
  '把问题发给我就行：文字说明 + 截图都可以，写上软件版本号更好定位' +
  '（如 12.122）。\n例如：/feedback 直播页黄按钮字体看不见，12.121\n' +
  '也可以直接发下一条消息（10 分钟内），我按反馈收。每天最多 5 条。';

/// deleteMsg：群里反馈收集落账后删原消息（2026-12-14 用户令
/// 「机器人收集的反馈要拉取消消息」，不留在群里）；只在真收录
/// （r.ok）时删，限流/额度满没收录的不删，用户还能改发。私聊
/// 不传 deleteMsg，不删用户消息。删失败（无管理员权限/消息已删）
/// 不重试不报错刷屏，回执照常发。
async function feedbackReply(env, fetchImpl, now, user, chatId, payload,
  deleteMsg = null) {
  const r = await submitFeedback(env, fetchImpl, now, user, payload);
  if (r.error === 'not_member' || r.error === 'lookup_failed') return false;
  if (r.ok && deleteMsg?.message_id != null) {
    try {
      await tgApi(env, 'deleteMessage', {
        chat_id: deleteMsg.chat_id ?? chatId,
        message_id: deleteMsg.message_id,
      }, fetchImpl);
    } catch (_) {}
  }
  const text = r.ok
    ? `✅ 反馈收到了，谢谢！已记入 bug 清单排队改善（今天还能再发 ${r.left} 条）。`
    : r.error === 'rate_limited'
      ? `今天反馈已达 ${FEEDBACK_DAILY_LIMIT} 条上限，明天再发，谢谢。`
      : r.error === 'quota_exceeded'
        ? '服务器今日额度满了，明早 8 点恢复后再发反馈。'
        : FEEDBACK_PROMPT;
  await tgApi(env, 'sendMessage', { chat_id: chatId, text }, fetchImpl);
  return true;
}

/// 私聊底部按键键盘（2026-12-14 用户令「2个机器人都要这种按键
/// 签到 注册」）：/bot 与 /bot2 共用代码同路，私聊回复带 reply
/// keyboard 常驻底部，点按键把按键文字当消息发回来，下方
/// KEYBOARD_ACTIONS 精确分流走对应命令同路。「🏠 打开面板」是
/// web_app 按键，点开直接进面板带身份，不发消息。群里不发
/// reply keyboard（会给全群换键盘），群菜单仍走内联按钮。
/// zaka 每日补给（2026-12-21 用户发邀请链接令「这个」）：全员点
/// 按钮打开 zaka 聊天，链接带作者邀请参数 start=ref_gyDBe5Cq，
/// 输入框预填 /checkin，点一次发送即领取每日补给。机器人感知不到
/// 全员打开 zaka 聊天、也不能替全员发消息，预填点发送是全员
/// 可行口径；作者本人另有每天 12 点会话自动签到。
export const ZAKA_CHECKIN_URL =
  'https://t.me/zakadeep_bot?start=ref_gyDBe5Cq&text=%2Fcheckin';

const KEYBOARD_ACTIONS = {
  '📅 每日签到': 'checkin',
  '🎁 领取zaka每日补给': 'zaka',
  '📝 注册': 'reg',
  '🐞 反馈问题': 'feedback',
  '📦 软件下载': 'download',
  '🏠 打开面板': 'panel',
  '📊 鉴权状态': 'status',
  '📖 使用说明': 'help',
};

function replyKeyboard(env) {
  return {
    keyboard: [
      [{ text: '📅 每日签到' }, { text: '📝 注册' }],
      [{ text: '🐞 反馈问题' }, { text: '📦 软件下载' }],
      [{ text: '🏠 打开面板', web_app: { url: panelUrlOf(env) } },
        { text: '📊 鉴权状态' }],
      [{ text: '📖 使用说明' }, { text: '🎁 领取zaka每日补给' }],
    ],
    resize_keyboard: true,
    is_persistent: true,
  };
}

/// 群里菜单键盘：web_app 按钮 Telegram 只让私聊发，群里「打开
/// 面板」走 t.me 深链进私聊再点 web_app 按钮（带身份）。
function groupKeyboard(env) {
  return { inline_keyboard: [
    [
      { text: '打开面板', url: `https://t.me/${botUsernameOf(env)}?start=panel` },
      { text: '直接注册', callback_data: 'reg' },
    ],
    [
      { text: '📅 签到保活', callback_data: 'checkin' },
      { text: '软件下载', callback_data: 'download' },
    ],
    [
      { text: '🐞 反馈问题', callback_data: 'feedback' },
      { text: '使用说明', callback_data: 'help' },
    ],
    [
      { text: '🎁 领取zaka每日补给', url: ZAKA_CHECKIN_URL },
    ],
  ] };
}

const MENU_TEXT =
  '鸿蒙视界 · 鸿蒙群菜单\n' +
  '点「打开面板」手动复制鉴权 ID/签到/下载最新版；' +
  '点「直接注册」注册 ID 私发本人；每天签到保活鉴权 ID，' +
  '没签到软件提示去群里签到。\n' +
  '老版本鉴权进不去的装最新版，面板手动复制 ID 回软件粘贴绑定。\n' +
  '有问题发 /feedback 加说明（可带截图），@wodepachon_bot 收进 bug 清单改善。\n' +
  '点「🎁 领取zaka每日补给」打开 zaka 聊天，输入框已预填 /checkin，点发送领取每日补给。';

const HELP_TEXT =
  '使用说明：\n' +
  '1. 在鸿蒙群内即可，无需关注频道；\n' +
  '2. 点底部「📝 注册」（群里点「直接注册」），在鸿蒙群内直接发一串一次性注册 ID（24 小时有效），不在群不发码；\n' +
  '3. 点底部「🏠 打开面板」进软件下载页签，点「下载最新版」弹窗里拿下载链接（机器人私聊/群里不发下载链接）；装完打开软件，面板复制鉴权 ID 回软件粘贴验证绑定（全手动，不自动注册）；\n' +
  '4. 验证通过正常使用；没验证软件 2 分钟后自动退出。\n' +
  '5. 已绑定免签到直接进软件；想攒积分可每天打开面板点「签到保活」自愿签到，战绩卡发群里。\n' +
  '6. 有问题发 /feedback 加文字说明（可发截图、写版本号），收进 bug 清单排队改善；面板个人中心也能反馈。\n' +
  '7. 点底部「🎁 领取zaka每日补给」打开 zaka 聊天，输入框已预填 /checkin，点发送领取每日补给（首次打开先点开始）。\n' +
  '面板里还能看绑定状态、观看排行和最新版软件下载。';

/// 私聊回复统一带底部按键键盘（一条消息只能带一种 reply_markup，
/// 按键覆盖签到/注册/反馈/下载/面板/状态/说明，私聊不再挂内联
/// 按钮；换设备二次确认等专属内联按钮不走这里）。withPanel=false
/// 的反馈提示不带键盘，免得点按键被当反馈内容（分流处另有拦截）。
async function botReply(env, fetchImpl, chatId, text, withPanel = true) {
  const payload = { chat_id: chatId, text };
  if (withPanel) payload.reply_markup = replyKeyboard(env);
  return tgApi(env, 'sendMessage', payload, fetchImpl);
}

/// 2026-12-13 用户令「群里进新人机器人要发注册邀请」：鸿蒙群进
/// 新人（chat_member 进群事件或群消息 new_chat_members，两路都
/// 可能到）机器人自动在群里 @新人 发注册邀请，点「直接注册」
/// 注册 ID 私发本人。同一新人 7 天内只发一次防双事件重复刷屏，
/// 退群清记录重进再发；机器人账号不发。
async function sendWelcomeInvite(env, fetchImpl, now, chatId, users) {
  const fresh = [];
  const seen = new Set();
  for (const u of users ?? []) {
    if (!u?.id || u.is_bot || seen.has(String(u.id))) continue;
    seen.add(String(u.id));
    const last = Number(await safeGet(env, `welcome:${u.id}`)) || 0;
    if (now() - last < 7 * 24 * 3600) continue;
    fresh.push(u);
  }
  if (!fresh.length) return false;
  for (const u of fresh) await safePut(env, `welcome:${u.id}`, String(now()));
  const esc = (s) => String(s ?? '').replace(/&/g, '&amp;')
    .replace(/</g, '&lt;').replace(/>/g, '&gt;');
  const mentions = fresh.map((u) =>
    `<a href="tg://user?id=${u.id}">${esc(u.first_name || '新朋友')}</a>`)
    .join(' ');
  await tgApi(env, 'sendMessage', {
    chat_id: chatId,
    parse_mode: 'HTML',
    text: `欢迎 ${mentions} 加入鸿蒙群！\n` +
      '注册邀请：点下面「直接注册」，注册 ID 会私发给你' +
      '（24 小时内有效、一个 TG 号只领一个），回软件「TG 鉴权」页填好验证即可。\n' +
      '也可以点「打开面板」自动检测注册。退群鉴权立即失效。',
    reply_markup: { inline_keyboard: [[
      { text: '直接注册', callback_data: 'reg' },
      { text: '打开面板', url: `https://t.me/${botUsernameOf(env)}?start=panel` },
    ]] },
  }, fetchImpl);
  return true;
}

/// 备选注册路（2026-12-13 用户新号面板恒没身份）：不依赖 Mini App
/// initData，机器人私聊直接查鸿蒙群成员发注册 ID。/start、/start
/// panel、/start dev_、私聊任意消息、群里点「直接注册」全走这里，
/// 面板只作展示/下载。未过期码复用同一串省 KV 写；额度满明示
/// 明早 8 点恢复，不再静默/假装忙。
async function directRegReply(env, fetchImpl, now, tgId,
  { rebind = false, member = null } = {}) {
  let issued;
  try {
    issued = await issueRegId(env, tgId, fetchImpl, now,
      { rebind, reuse: !rebind, member });
  } catch (_) {
    return {
      kind: 'quota',
      text: '服务器今日注册额度满了，明早 8 点恢复后再发 /start 领取。\n' +
        '已绑定的设备不受影响，照常使用。',
    };
  }
  if (issued.error === 'already_bound') {
    const bound = await boundRecord(env, tgId);
    const dev = bound?.device_name || '已绑定设备';
    return {
      kind: 'already_bound',
      text: `你已经绑定满两个版本/设备了（${dev} 等），不用重复注册。\n` +
        '换手机/重装要换设备重新绑定：点下面确认后发新注册 ID，' +
        '同时旧绑定作废、旧凭证不能再续期。',
      reply_markup: { inline_keyboard: [[
        { text: '换设备重新绑定', callback_data: 'reg_confirm' },
        { text: '不用了', callback_data: 'reg_cancel' },
      ]] },
    };
  }
  if (issued.error === 'not_member') {
    return {
      kind: 'not_member',
      text: '你还不在鸿蒙群里，先点「进鸿蒙群」进群，再发 /start 直接领取注册 ID（无需关注频道）。',
    };
  }
  if (issued.error) {
    return { kind: 'lookup_failed', text: '暂时查不到鸿蒙群状态，稍后再发 /start 试。' };
  }
  const mins = Math.max(1, Math.ceil((issued.expiresIn ?? REG_TTL_SECONDS) / 60));
  return {
    kind: 'issued',
    regId: issued.regId,
    text: `你的注册 ID：${issued.regId}\n` +
      `${Math.round(mins/60)} 小时内有效、只能用一次，同一 ID 最多绑新旧两个版本。回软件「TG 鉴权」页填好点验证。` +
      (issued.rebound ? '\n旧设备绑定已作废。' : ''),
  };
}

/// 最新版官方签名包资产（只认公开正式版，草稿/未签名基础包
/// 绝不发；只提供最新版一条，149 发布后自动指向新版）。
/// 调用方只有面板点下载接口，链接只回面板弹窗。
async function latestDownloadAsset(env, fetchImpl, now) {
  const rel = await latestRelease(env, fetchImpl, now);
  await maybeNotifyRelease(env, fetchImpl, now, rel);
  const list = await releaseList(env, fetchImpl, now);
  const release = list[0] ?? rel;
  const asset = release?.apks?.find((a) =>
      a.device === 'phone' && (a.arch === 'arm64-v8a' || a.arch === 'universal')) ??
    release?.apk ?? null;
  if (!release?.tag || !asset?.url) return null;
  return { release, asset };
}

/// 机器人自动发安装包（2026-12-21 用户令「登入tg发安装包」
/// 「机器人自动登入tg发安装包」）：91MB 包超 Bot API 上传/URL
/// 上限，作者登入 TG 账号把整包发给机器人私聊，机器人存
/// file_id（apk:file）；之后面板点下载/机器人点下载，机器人
/// 用 file_id 自动私发安装包文件到本人，TG 内置下载不跳
/// 浏览器。存档包名与最新版资产名不一致不发旧包，回面板
/// 链接兜底。
async function storedApkFile(env) {
  try {
    const raw = await safeGet(env, 'apk:file');
    const rec = raw ? JSON.parse(raw) : null;
    return rec?.file_id && rec?.file_name ? rec : null;
  } catch (_) { return null; }
}
async function sendApkDocument(env, fetchImpl, now, tgId) {
  const got = await latestDownloadAsset(env, fetchImpl, now);
  if (!got) return { sent: false, got: null };
  const rec = await storedApkFile(env);
  if (!rec || rec.file_name !== got.asset.name) {
    return { sent: false, got };
  }
  const res = await tgApi(env, 'sendDocument', {
    chat_id: tgId,
    document: rec.file_id,
    caption: `鸿蒙视界 ${got.release.tag} 安装包，点文件用 TG 内置下载，` +
      '可覆盖旧版不用卸载。',
  }, fetchImpl);
  return { sent: !!res?.ok, got };
}

/// 机器人下载引导（2026-12-18 用户令覆盖私发口径）：不用弹窗
/// 私发，下载链接只在机器人网页面板里点下载时弹出；机器人
/// 私聊/群里不发下载链接，只引导打开面板。私聊给 web_app
/// 按钮直达面板，群里 web_app 发不了走 t.me 深链进私聊再点
/// 面板按钮（带身份）。不选版本/设备/架构、不派云构建、
/// 不签名注入、不排队——不是恢复已取消的个人包路线。
async function sendDownloadPanelGuide(env, fetchImpl, now, tgId,
  { fromGroup = false } = {}) {
  // 只取版本号展示，链接不进机器人消息；与面板同源选包
  // （只认公开正式版最新一条，草稿不展示）。
  const got = await latestDownloadAsset(env, fetchImpl, now);
  const rel = got?.release ?? null;
  const ver = rel?.tag ? `最新版 ${rel.tag}。\n` : '';
  const text = ver +
    '下载链接只在机器人网页面板里弹出：打开面板进「软件下载」' +
    '页签，点「下载最新版」，弹窗里就是官方签名包下载链接' +
    '（覆盖安装/手动绑定提示也在弹窗里）。\n' +
    '机器人私聊和群里不发安装包、不发下载链接。';
  const button = fromGroup
    ? { text: '打开面板', url: `https://t.me/${botUsernameOf(env)}?start=panel` }
    : { text: '🏠 打开面板', web_app: { url: panelUrlOf(env) } };
  const sent = await tgApi(env, 'sendMessage', {
    chat_id: fromGroup ? tgId : tgId,
    text,
    reply_markup: { inline_keyboard: [[button]] },
  }, fetchImpl);
  return { rel, sent };
}

/// 选择第二步：选手机/电视（该版没包的明示暂无）。
async function sendDeviceSelection(env, fetchImpl, now, tgId, sel) {
  const list = await releaseList(env, fetchImpl, now);
  const release = list.find((r) => r.tag === sel?.tag);
  if (!release) {
    await botReply(env, fetchImpl, tgId,
      '只提供最新版下载，已为你切到最新版。');
    return sendDownloadPanelGuide(env, fetchImpl, now, tgId);
  }
  const rows = DL_DEVICES.map((d) => [{
    text: `${d.label}${release.apks.some((a) => a.device === d.id)
      ? '' : '（暂无）'}`,
    callback_data: `dl_dev:${d.id}`,
  }]);
  const sent = await tgApi(env, 'sendMessage', {
    chat_id: tgId,
    text: `最新版 ${release.tag}\n` +
      CERT_CLAIM_TEXT + '一人一包、安装打开自动绑定免输入。\n' +
      '选择设备类型：',
    reply_markup: { inline_keyboard: rows },
  }, fetchImpl);
  return { rel: release, sent };
}

/// 选择第三步：选架构（该设备没包的架构明示暂无）。
async function sendArchSelection(env, fetchImpl, now, tgId, sel) {
  const list = await releaseList(env, fetchImpl, now);
  const release = list.find((r) => r.tag === sel?.tag);
  if (!release) return sendDownloadPanelGuide(env, fetchImpl, now, tgId);
  const rows = DL_ARCHES.map((arch) => [{
    text: `${arch}${findSelAsset(release, { ...sel, arch })
      ? '' : '（暂无）'}`,
    callback_data: `dl_arch:${arch}`,
  }]);
  rows.push([{ text: '↩ 重选设备', callback_data: 'dl_back_dev' }]);
  await tgApi(env, 'sendMessage', {
    chat_id: tgId,
    text: `已选 ${release.tag} · ${dlDeviceLabel(sel.device)}\n选择架构：`,
    reply_markup: { inline_keyboard: rows },
  }, fetchImpl);
  return { rel: release };
}


/// 个人版下载须知（机器人私发）：选完最新版/设备/架构且组合有
/// 真包才发须知（不选签名，证书机器人自动分发），同意后生成。
async function sendDownloadNotice(env, fetchImpl, now, tgId, sel, release) {
  const bound = await boundRecord(env, tgId);
  const sent = await tgApi(env, 'sendMessage', {
    chat_id: tgId,
    text: '下载须知\n' +
      `鸿蒙视界 ${release.tag} · ${dlDeviceLabel(sel.device)} · ${sel.arch} · 专属签名证书\n` +
      CERT_CLAIM_TEXT + '\n' +
      '签名口径：' + CERT_COVER_TEXT + '\n' +
      '个人版本采用云端授权注入：生成时把你本人的鉴权写入安装包，' +
      '一人一包、证书各不相同，安装打开自动绑定，免输入注册 ID。' +
      '该机制仅为了防止被大量分发。\n\n' +
      '个人分发包限制如下：\n' +
      '1. 一个 TG 号只绑一台设备；\n' +
      '2. 个人包转发给别人装不上你的账号（绑过即失效），' +
      '超过设备限制请先换设备重新绑定；\n' +
      '3. 退鸿蒙群鉴权立即失效；\n' +
      '4. 只有在鸿蒙群内私聊机器人才能分发，不在群不发包。' +
      (bound
        ? `\n\n你已绑定（${bound.device_name || '已绑定设备'}）：` +
          '这台设备若装的是官方签名旧版，须先卸载再装本人证书包、' +
          '数据不保留；已装本人证书版可直接覆盖装免输入保留数据；' +
          '换新手机先点「换设备重新绑定」再下载。'
        : '') +
      '\n\n如不接受上述说明，请点击拒绝按钮。',
    reply_markup: { inline_keyboard: [[
      { text: '同意，下载个人版', callback_data: 'dl_agree' },
      { text: '拒绝', callback_data: 'dl_refuse' },
    ], [
      { text: '↩ 重新选择', callback_data: 'dl_back_ver' },
    ], ...(bound ? [[
      { text: '换设备重新绑定', callback_data: 'reg_confirm' },
    ]] : [])] },
  }, fetchImpl);
  return { rel: release, sent };
}

/// 139 及以前旧壳读不了包内个人标识（壳侧读标识随下一整包），
/// 个人包虽真注入，装上仍须填注册 ID；下一整包起免输入。
function packageShellNote(tag) {
  const m = String(tag ?? '').match(/v?(\d+)\.(\d+)\.(\d+)/);
  if (!m) return '';
  const ver = Number(m[1]) * 1000000 + Number(m[2]) * 1000 + Number(m[3]);
  return ver <= 2026012139
    ? '\n注意：本版壳还读不了包内个人标识，安装打开后仍须填一次注册 ID；' +
      '下一整包起个人包安装打开免输入自动绑定。'
    : '';
}

/// 个人版生成节奏（2026-12-16 用户截图令「你这生成太快了，
/// 仔细看看录屏」）：照参考机器人录屏实测——选完架构先发一条
/// 「正在准备个人版本」进度消息（引用块步骤+任务号），同一条
/// 消息逐步编辑打勾：检查用户与任务队列停最久（录屏约 26 秒，
/// 真排队/云端编译），中间校验/生成/整理/签名/写入标识每约
/// 1 秒一步，检查安装包完整性约 8 秒，约 38 秒后发文件。
/// 我们令牌签发本身快，但瞬间全生成用户不信是真注入；照节奏
/// 分步推进，签发真活在队列步内做。总时长压到约 25 秒内：
/// CF waitUntil 后台约 30 秒上限，超了会被回收丢最终消息。
const DL_GEN_STEPS = [
  '检查用户与任务队列',
  '校验基础版本',
  '分发专属签名证书',
  '频道取基础包',
  '本人证书签名',
  '注入个人标识',
  '整理安装文件',
  '检查安装包完整性',
];
const DL_GEN_DELAYS_MS = [14000, 1100, 1100, 1100, 1100, 1100, 1100, 5000];

function dlGenProgressText(rel, done, taskId) {
  const esc = (s) => String(s ?? '').replace(/&/g, '&amp;')
    .replace(/</g, '&lt;').replace(/>/g, '&gt;');
  const lines = DL_GEN_STEPS.slice(0, done).map((s) => `✓ ${s}`);
  if (done < DL_GEN_STEPS.length) lines.push(`… ${DL_GEN_STEPS[done]}`);
  return '<b>正在准备个人版本</b>\n' +
    `${esc(rel.tag)} · ${esc(dlDeviceLabel(rel.device))} · ${esc(rel.arch)} · 专属签名证书\n` +
    `<blockquote>${lines.join('\n')}</blockquote>\n` +
    `任务： ${taskId}`;
}

/// 同意后生成个人版：先发进度消息，后台逐步编辑打勾，全部
/// 打勾后私发注入包下载按钮+更新要点。生成失败编辑进度明示
/// 并回话，绝不发普通包。waitUntil 在就后台跑不堵 webhook，
/// 没有就当场跑完（节奏不变）。
async function runDownloadGeneration(env, fetchImpl, now, tgId, chatId, rel) {
  const taskId = crypto.randomUUID().replace(/-/g, '').slice(0, 8);
  const sent = await tgApi(env, 'sendMessage', {
    chat_id: chatId,
    parse_mode: 'HTML',
    text: dlGenProgressText(rel, 0, taskId),
  }, fetchImpl);
  const messageId = sent?.result?.message_id ?? null;
  const delay = env.BG_DELAY ??
    ((ms) => new Promise((resolve) => setTimeout(resolve, ms)));
  const edit = async (done) => {
    if (!messageId) return;
    try {
      await tgApi(env, 'editMessageText', {
        chat_id: chatId,
        message_id: messageId,
        parse_mode: 'HTML',
        text: dlGenProgressText(rel, done, taskId),
      }, fetchImpl);
    } catch (_) { /* 编辑失败不挡生成，最终消息照发 */ }
  };
  const run = (async () => {
    // 真活（签个人令牌）在队列步内做，队列步等满节奏再打勾。
    const issued = createPersonalBuildJob(env, fetchImpl, now, tgId, chatId, rel, taskId)
      .then((v) => ({ v }), (e) => ({ e }));
    let tokens = null;
    for (let i = 0; i < DL_GEN_STEPS.length; i++) {
      await delay(DL_GEN_DELAYS_MS[i]);
      if (i === 0) {
        const res = await issued;
        if (res.e) {
          await edit(0);
          await botReply(env, fetchImpl, chatId,
            res.e?.message === 'cert_pool_exhausted'
              ? '专属签名证书池已满（300000 张已分发完），暂时没法生成' +
                '个人版，没发普通包。联系管理员扩池后再点「软件下载」。'
              : '个人版本生成失败（服务器忙），没发普通包。' +
                '稍后再点「软件下载」重新生成。');
          return;
        }
        tokens = res.v; // build job 已派发云构建
      }
      await edit(i + 1);
    }
    // 不发下载链接：云构建最后一步注入后，机器人把安装包文件
    // 本体私发到本私聊（personal-package.yml 本地 Bot API 发文件）。
    await tgApi(env, 'sendMessage', {
      chat_id: chatId,
      text: `✅ 鉴权已绑定，机器人从预设频道取包注入：鸿蒙视界 ${rel.tag} · ${dlDeviceLabel(rel.device)} · ${rel.arch} · 专属签名证书${tokens?.cert_id ? ` #${tokens.cert_id}` : ''}\n` +
        '✓ 检查用户与任务队列\n✓ 校验基础版本\n✓ 分发专属签名证书\n' +
        '✓ 频道取基础包\n' +
        '… 用你的专属证书签名并注入个人标识生成安装包\n' +
        CERT_COVER_TEXT + '\n\n' +
        '机器人马上把安装包文件发到本私聊，请等文件消息，' +
        '不用点任何链接。个人包勿转发，转发装不上你的账号。' +
        packageShellNote(rel.tag) +
        (rel.notes ? `\n\n更新要点：\n${rel.notes}` : ''),
    }, fetchImpl);
    await safeDelete(env, `dl:sel:${tgId}`);
  })();
  if (typeof env.WAIT_UNTIL === 'function') env.WAIT_UNTIL(run);
  else await run;
}

async function handleBotAction(env, fetchImpl, now, action, tgId, chatId, user = null) {
  // 2026-12-13 用户令「不在鸿蒙群里通过搜索联系方式和机器人发注册
  // 一律不回信息」：机器人只回确认在鸿蒙群内的人。群外私聊/搜索
  // 联系/点旧按钮一律静默（不发邀请链接、不提示进群、不回任何
  // 信息）；查不到在群状态同样不回，稍后再发。返回是否回了话，
  // callback 据此决定要不要 answerCallbackQuery。
  const member = await checkMember(env, tgId, fetchImpl,
    { cachePositive: true });
  if (!member.ok || !member.inGroup) return false;
  // 群里点按钮：注册 ID 等个人信息一律私发本人，绝不发群里防抢用；
  // 群里只回一句去私聊看的提示（不带码）。
  const originChat = chatId;
  const fromGroup = String(chatId) !== String(tgId);
  if (fromGroup) chatId = tgId;
  if (action === 'reg' || action === 'reg_confirm') {
    const reply = await directRegReply(env, fetchImpl, now, tgId,
      { rebind: action === 'reg_confirm', member });
    if (reply.kind === 'already_bound') {
      // 一次性注册：已绑定不常驻发码，换设备须二次确认。
      await tgApi(env, 'sendMessage', {
        chat_id: chatId,
        text: reply.text,
        reply_markup: reply.reply_markup,
      }, fetchImpl);
    } else {
      const sent = await botReply(env, fetchImpl, chatId, reply.text);
      if (fromGroup) {
        await tgApi(env, 'sendMessage', {
          chat_id: originChat,
          text: sent?.ok
            ? `注册 ID 已私发给你，打开与 @${botUsernameOf(env)} 的私聊查看（24 小时内有效）。`
            : `注册 ID 私发不到你：先私聊 @${botUsernameOf(env)} 点「开始」，再回群里点「直接注册」。`,
        }, fetchImpl);
      }
    }
    return true;
  }
  if (action === 'checkin') {
    // 群里点「直接签到」/私聊点「签到保活」：签到保活鉴权 ID，
    // 战绩卡发鸿蒙群显示（doCheckin 内发，重复签到不重发）；
    // 私聊回执本人，群里不再另发提示防刷屏。
    const card = await doCheckin(env, fetchImpl, now,
      user?.id ? user : { id: tgId }, { member });
    if (card.error) {
      await botReply(env, fetchImpl, chatId,
        card.error === 'quota_exceeded'
          ? '服务器今日额度满了，明早 8 点恢复后再签到（已绑定的不受影响）。'
          : '暂时查不到鸿蒙群状态，稍后再签到。');
      return true;
    }
    await botReply(env, fetchImpl, chatId,
      (card.already ? '今天已经签到过了，不用重复签。\n' : '签到成功，战绩卡已发到鸿蒙群。\n') +
      `🏅 等级：${card.level}（累计 ${card.points} 分）\n` +
      `🔥 连续签到：${card.streak} 天 · 今日 +${card.gained} 分\n` +
      `📆 累计签到：${card.total_days} 天` +
      (card.rank ? ` · 积分榜第 ${card.rank} 名` : '') + '\n' +
      '✅ 鉴权 ID 已保活，回软件即可进界面。');
    return true;
  }
  if (action === 'zaka') {
    // 私聊底部按键点进来：回一条带内联 url 按钮的消息，点按钮
    // 打开 zaka 聊天（邀请链接+预填 /checkin），点发送领取。
    // 群里走 groupKeyboard 直达 url 按钮，不经这里。
    await tgApi(env, 'sendMessage', {
      chat_id: chatId,
      text: '🎁 领取 zaka 每日补给\n' +
        '点下面按钮打开 zaka 聊天，输入框已预填 /checkin，' +
        '点一次发送就能领取每日补给。首次打开先点「开始」再发送。',
      reply_markup: { inline_keyboard: [[{
        text: '🎁 打开zaka领取每日补给',
        url: ZAKA_CHECKIN_URL,
      }]] },
    }, fetchImpl);
    return true;
  }
  if (action === 'feedback') {
    // 点反馈按钮：记 pending，下一条私聊文字/截图按反馈收；
    // 群里点则私发提示（反馈内容不发群里）。
    await safePut(env, `feedback:pending:${tgId}`,
      JSON.stringify({ exp: now() + FEEDBACK_PENDING_SECONDS }),
      { expirationTtl: FEEDBACK_PENDING_SECONDS });
    await botReply(env, fetchImpl, chatId, FEEDBACK_PROMPT, false);
    if (fromGroup) {
      await tgApi(env, 'sendMessage', {
        chat_id: originChat,
        text: '反馈入口已私发给你，打开与机器人的私聊发问题（文字+截图都行）。',
      }, fetchImpl);
    }
    return true;
  }
  if (action === 'reg_cancel') {
    await botReply(env, fetchImpl, chatId, '好，保持现在的绑定不变。');
    return true;
  }
  if (action === 'status') {
    const boundRaw = await safeGet(env, `tg:${tgId}`);
    const lines = [
      `TG ID：${tgId}`,
      `鸿蒙群状态：${!member.ok ? '查不到' : member.inGroup ? '在鸿蒙群内' : '不在鸿蒙群内'}`,
      `绑定状态：${boundRaw ? '已绑定一台设备' : '还没绑定'}`,
    ];
    await botReply(env, fetchImpl, chatId, lines.join('\n'));
    return true;
  }
  if (action === 'help') {
    await botReply(env, fetchImpl, chatId, HELP_TEXT);
    return true;
  }
  if (action === 'mydev') {
    const boundRaw = await safeGet(env, `tg:${tgId}`);
    if (!boundRaw) {
      await botReply(env, fetchImpl, chatId,
        '我的设备：还没绑定。点底部「📝 注册」拿到注册 ID，回软件填好验证即绑定本机。');
    } else {
      const rec = JSON.parse(boundRaw);
      const tail = maskDeviceUid(rec.device_id);
      const fmt = (t) => t
        ? new Date(t * 1000).toISOString().slice(0, 16).replace('T', ' ')
        : '-';
      await botReply(env, fetchImpl, chatId,
        `我的设备：${rec.device_name || '已绑定设备'}（手机 UID ${tail}）\n` +
        `绑定时间：${fmt(rec.bound_at)}（UTC）\n` +
        `最近验证：${fmt(rec.last_seen ?? rec.bound_at)}（UTC）\n` +
        '一号一设备：换手机走「换设备重新绑定」，旧设备凭证作废。');
    }
    return true;
  }
  if (action === 'download' || action.startsWith('dl_')) {
    // 2026-12-18 用户令：机器人私聊/群里不发下载链接，只引导
    // 打开面板，链接在面板点下载时弹窗给出。旧消息的选设备/
    // 架构/签名/须知同意按钮同样只引导面板，不再派个人包任务、
    // 不签名注入。群里点下载：引导发群里（不带链接），不私发。
    if (fromGroup) {
      const got = await latestDownloadAsset(env, fetchImpl, now);
      const rel = got?.release ?? null;
      await tgApi(env, 'sendMessage', {
        chat_id: originChat,
        text: (rel?.tag ? `最新版 ${rel.tag}。\n` : '') +
          '下载链接只在机器人网页面板里弹出：点下面「打开面板」' +
          '进软件下载页签，点「下载最新版」弹窗里拿链接；' +
          '群里不发安装包和下载链接。',
        reply_markup: { inline_keyboard: [[
          { text: '打开面板',
            url: `https://t.me/${botUsernameOf(env)}?start=panel` },
        ]] },
      }, fetchImpl);
    } else {
      const r = await sendApkDocument(env, fetchImpl, now, tgId);
      if (!r.sent) await sendDownloadPanelGuide(env, fetchImpl, now, tgId);
    }
    return true;
  }
  if (action === 'menu') {
    await botReply(env, fetchImpl, chatId, MENU_TEXT);
    return true;
  }
  if (action === 'panel') {
    await botReply(env, fetchImpl, chatId,
      '点底部「🏠 打开面板」进面板：订阅中心 / 观看排行 / 软件下载 / 个人中心。');
    return true;
  }
  if (action === 'channel') {
    await botReply(env, fetchImpl, chatId,
      '鸿蒙群鉴权：在鸿蒙群内即可，无需关注频道；点底部「📝 注册」领取注册 ID。');
    return true;
  }
  // /start 与面板入口：欢迎语 + 按钮面板。
  await botReply(env, fetchImpl, chatId,
    '欢迎使用鸿蒙视界鉴权机器人（鸿蒙群鉴权）。\n' +
    '点底部「📝 注册」：在鸿蒙群内直接发注册 ID，回软件填好验证即可；' +
    '点底部「🏠 打开面板」看绑定状态、观看排行和最新版下载，' +
    '「📅 每日签到」每天签到保活。');
  return true;
}

// 额度满/存储异常兜底：KV 写超免费额度时 put 抛错，此前整接口
// 500，壳重试+Telegram webhook 重投把请求/KV 读越打越多。
// 改回 200 明示 quota_exceeded 止重试风暴；webhook 回 ok 止重投。
// 鉴权不放行：失败仍是失败，只是不再用 500 制造风暴。

// 网盘刮削新入库私发通知（2026-12-14 用户令「网盘+刮削做
// tg 机器人通知入库」「发群里」）：壳带绑定凭证上报新入库
// 作品，服务端验凭证签名（双公钥，与壳内嵌同源，公钥
// 公开不怕泄）+ 绑定对账 + 查在群，三关全过才由机器人
// 私发绑定本人不发群。伪造凭证/未绑定/退群一律不发。每部一条带封面
// 入库卡（2026-12-14 20:28 用户令：番号/标题/年份/标签#/
// 演员#/时长/字幕/资源版本大小，取不到隐藏不编造；20:29
// 刮削成功与磁力离线成功两路都报，壳侧同番号已合并，服务
// 端再按番号并版本兜底）；每人每天限发条数防刷屏。
const CREDENTIAL_PUBLIC_KEYS = [
  { kty: 'EC', crv: 'P-256',
    x: '9fM-vePdGIqX-JrG-_sN3CE8q6_wnyZOi4VJ176aF58',
    y: 'nhGsbXoFGJXphcoQjqGqQrn6LTKxU0Fq1MaaGV8z1Yw' },
  { kty: 'EC', crv: 'P-256',
    x: 'wtk-gK4fGSAxLnilRllOZw4uVZpmZMroY51zYHr-8QI',
    y: 've1Tr8jNVkWCE06yfCYPkvegU27oqORHf5EKWkcrSUc' },
];
const SCRAPE_NOTIFY_DAILY_CAP = 100;

function b64urlDecode(text) {
  const b64 = text.replace(/-/g, '+').replace(/_/g, '/') +
    '='.repeat((4 - (text.length % 4)) % 4);
  const bin = atob(b64);
  return Uint8Array.from(bin, (c) => c.charCodeAt(0));
}

// 验绑定凭证：签名过 + 未过期 + 设备对得上才回 payload。
async function verifyCredential(env, credential, deviceId, now) {
  const payload = await verifySignedPayload(env, credential, now);
  if (!payload || payload.device_id !== deviceId) return null;
  return payload;
}

const scrapeEsc = (v) => String(v ?? '').replace(/&/g, '&amp;')
  .replace(/</g, '&lt;').replace(/>/g, '&gt;');

function cleanScrapeItems(raw) {
  if (!Array.isArray(raw)) return [];
  const strList = (v, cap, len) => (Array.isArray(v) ? v : [])
    .map((a) => String(a).trim().slice(0, len)).filter(Boolean).slice(0, cap);
  const byKey = new Map();
  for (const e of raw.slice(0, 20)) {
    if (!e || typeof e !== 'object') continue;
    const title = String(e.title ?? '').trim().slice(0, 160);
    const code = String(e.code ?? '').trim().slice(0, 40);
    if (!title && !code) continue;
    const cover = String(e.cover ?? '').trim();
    const year = Number(e.year) | 0;
    const duration = Number(e.durationMinutes) | 0;
    const sizes = [...(Array.isArray(e.sizes) ? e.sizes : []),
      ...(Number(e.sizeBytes) > 0 ? [e.sizeBytes] : [])]
      .map(Number).filter((n) => n > 0 && n < 1e13).slice(0, 20);
    const item = {
      title: title || code,
      code,
      actresses: strList(e.actresses, 6, 30),
      cover: /^https:\/\//.test(cover) && cover.length <= 600 ? cover : '',
      pan: String(e.pan ?? '').trim().slice(0, 20),
      year: year >= 1900 && year <= 2100 ? year : 0,
      tags: strList(e.tags, 8, 24),
      durationMinutes: duration > 0 && duration < 100000 ? duration : 0,
      sizes,
      subtitles: strList(e.subtitles, 4, 12),
    };
    // 同番号多版本/两路同作并成一条：名单并集、大小并列。
    const key = code.toUpperCase().replace(/[^A-Z0-9]/g, '') || title;
    const prev = byKey.get(key);
    if (!prev) { byKey.set(key, item); continue; }
    const union = (a, b) => [...new Set([...a, ...b])];
    prev.actresses = union(prev.actresses, item.actresses).slice(0, 6);
    prev.tags = union(prev.tags, item.tags).slice(0, 8);
    prev.subtitles = union(prev.subtitles, item.subtitles).slice(0, 4);
    prev.sizes = [...new Set([...prev.sizes, ...item.sizes])].slice(0, 20);
    if (!prev.cover) prev.cover = item.cover;
    if (!prev.year) prev.year = item.year;
    if (!prev.durationMinutes) prev.durationMinutes = item.durationMinutes;
    if (item.title.length > prev.title.length) prev.title = item.title;
  }
  return [...byKey.values()];
}

// 入库卡文案（自己的口径）：字段取不到整行隐藏，绝不编造。
function scrapeNotifyCaption(it, who) {
  const tag = (v) => '#' + scrapeEsc(
    String(v).replace(/^[#\s]+/, '').replace(/\s+/g, ''));
  const fmtSize = (n) => n >= 1e9
    ? `${(n / 1e9).toFixed(2)} GB`
    : `${Math.max(1, Math.round(n / 1e6))} MB`;
  let title = it.title;
  if (it.code && title.toUpperCase().startsWith(it.code.toUpperCase())) {
    title = title.slice(it.code.length).replace(/^[\s\-_:：]+/, '') || title;
  }
  const lines = ['🎬 新入库'];
  if (it.code) lines.push(`番号：${scrapeEsc(it.code)}`);
  lines.push(`标题：${scrapeEsc(title.slice(0, 120))}`);
  if (it.year) lines.push(`年份：${it.year}`);
  if (it.tags.length) lines.push(`标签：${it.tags.map(tag).join(' ')}`);
  if (it.actresses.length) {
    lines.push(`演员：${it.actresses.map(tag).join(' ')}`);
  }
  if (it.durationMinutes) {
    const h = Math.floor(it.durationMinutes / 60);
    const m = it.durationMinutes % 60;
    lines.push(`时长：${h ? `${h} 小时 ` : ''}${m} 分`);
  }
  if (it.subtitles.length) {
    lines.push(`字幕：${scrapeEsc(it.subtitles.join(' / '))}`);
  }
  if (it.sizes.length) {
    const shown = it.sizes.slice(0, 5).map(fmtSize).join(' / ');
    const more = it.sizes.length > 5
      ? ` / … 还有 ${it.sizes.length - 5} 个视频` : '';
    lines.push(`资源：已入库 ${it.sizes.length} 个版本（${shown}${more}）`);
  }
  if (it.pan) lines.push(`来源：${scrapeEsc(it.pan)}`);
  lines.push(`入库人：${who}`);
  // 封面图注上限 1024，先保番号/标题在内整体截断。
  return lines.join('\n').slice(0, 1000);
}


// ---------------------------------------------------------------------------
// 云端自动化观影（MoviePilot 改 CF 版，2026-12-14 用户令）。
// 诚实边界：CF Worker 跑不了 Docker/qBittorrent/本地文件刮削，
// 原版 MP 的本地下载、转移、做种、辅种、Emby 入库在云端没有
// 对应物，不假装。云端能真做的：资源搜索聚合（env 配置的搜索源
// 服务端抓取解析磁力）、订阅追更（CF cron 定时查新资源建任务）、
// 磁力/ED2K/迅雷任务队列（壳拉走落用户已登录的 115/PikPak 离线，
// 凭证只在用户手机里、服务器不存网盘账号）、入库状态回报、
// TG 通知；刮削走咱们软件网盘刮削+私发通知。
// 免填服务器：面板打开即用，身份走 initData 验签+查鸿蒙群。
// ---------------------------------------------------------------------------
const MP_MAX_SUBS = 50;
const MP_MAX_TASKS = 100;
const MP_PANS = ['auto', '115', 'pikpak'];

function mpCleanTitle(v) {
  return String(v ?? '').trim().replace(/\s+/g, ' ').slice(0, 160);
}
function mpCleanLink(v) {
  const u = String(v ?? '').trim().slice(0, 2000);
  if (/^magnet:\?xt=urn:btih:[A-Za-z0-9]{32,64}/i.test(u)) return u;
  if (/^ed2k:\/\/\|file\|/i.test(u)) return u;
  if (/^thunder:\/\//i.test(u)) return u;
  if (/^ftp:\/\/\S+$/i.test(u)) return u;
  if (/^https?:\/\/\S+$/i.test(u)) return u;
  return '';
}
function mpLinkKey(u) {
  const m = String(u).match(/btih:([A-Za-z0-9]{32,64})/i);
  if (m) return 'bt:' + m[1].toLowerCase();
  return 'u:' + String(u).toLowerCase().slice(0, 300);
}
function mpMagnetName(u) {
  const m = String(u).match(/[?&]dn=([^&]+)/);
  if (!m) return '';
  try { return mpCleanTitle(decodeURIComponent(m[1].replace(/\+/g, ' '))); }
  catch (_) { return ''; }
}
async function mpLoad(env, tgId) {
  try {
    const raw = await safeGet(env, `mp:${tgId}`);
    if (raw) {
      const d = JSON.parse(raw);
      return { subs: Array.isArray(d.subs) ? d.subs : [],
        tasks: Array.isArray(d.tasks) ? d.tasks : [],
        rss: Array.isArray(d.rss) ? d.rss : [] };
    }
  } catch (_) {}
  return { subs: [], tasks: [], rss: [] };
}
async function mpSave(env, tgId, data) {
  data.subs = data.subs.slice(0, MP_MAX_SUBS);
  data.tasks = data.tasks.slice(0, MP_MAX_TASKS);
  const ok = await safePut(env, `mp:${tgId}`, JSON.stringify(data));
  if (ok && (data.subs.length || (data.rss || []).length)) {
    try {
      const raw = await safeGet(env, 'mp:index');
      const idx = raw ? JSON.parse(raw) : [];
      if (Array.isArray(idx) && !idx.includes(String(tgId))) {
        idx.push(String(tgId));
        await safePut(env, 'mp:index', JSON.stringify(idx.slice(-500)));
      }
    } catch (_) {}
  }
  return ok;
}
function mpView(data) {
  return { subs: data.subs, tasks: data.tasks, rss: data.rss || [],
    note: '云端版：搜索/订阅/任务在服务器，下载落你已登录的网盘离线，刮削在软件里自动入库私发通知你' };
}
// 搜索源：env MP_SEARCH_SOURCES = JSON [{name,url}]，url 里 {q}
// 换关键词，服务端抓页面/JSON 解析磁力链聚合。没配源不编结果，
// 明示未配源，订阅与贴磁力建任务照常用。
function mpSearchSources(env) {
  try {
    const arr = JSON.parse(env.MP_SEARCH_SOURCES || '[]');
    if (!Array.isArray(arr)) return [];
    return arr.filter((e) => e && e.url && String(e.url).includes('{q}'))
      .slice(0, 5)
      .map((e) => ({ name: String(e.name || '搜索源').slice(0, 30),
        url: String(e.url).slice(0, 500) }));
  } catch (_) { return []; }
}
async function mpSearch(env, fetchImpl, keyword) {
  const kw = mpCleanTitle(keyword);
  const sources = mpSearchSources(env);
  const results = [];
  const seen = new Set();
  for (const src of sources) {
    try {
      const res = await fetchImpl(
        src.url.replace('{q}', encodeURIComponent(kw)),
        { headers: { 'user-agent': 'Mozilla/5.0 HongmengVision' } });
      const text = (await res.text()).slice(0, 600000);
      const links = text.match(/magnet:\?xt=urn:btih:[A-Za-z0-9]{32,64}[^"'<>\s\\]*/gi) || [];
      for (const rawLink of links.slice(0, 60)) {
        const link = mpCleanLink(rawLink.replace(/&amp;/g, '&'));
        if (!link) continue;
        const key = mpLinkKey(link);
        if (seen.has(key)) continue;
        seen.add(key);
        results.push({ title: mpMagnetName(link) || kw, link,
          source: src.name });
        if (results.length >= 30) break;
      }
    } catch (_) {}
    if (results.length >= 30) break;
  }
  return { keyword: kw, sources: sources.map((e) => e.name), results };
}
function mpAddTask(data, now, { title, link, pan, from, kind, code }) {
  const key = link ? mpLinkKey(link)
    : (kind || 'link') + ':' + String(code || '');
  const dup = data.tasks.find((t) => t.status !== 'failed' &&
    (link ? mpLinkKey(t.link) === key
      : !t.link && (t.kind || 'link') === (kind || 'link') &&
        String(t.code || '') === String(code || '')));
  if (dup) return { task: dup, dup: true };
  const task = {
    id: 't' + now() + Math.floor(Math.random() * 1e6),
    title: mpCleanTitle(title) || mpMagnetName(link) || '未命名资源',
    link, pan: MP_PANS.includes(pan) ? pan : 'auto',
    status: 'pending', from: from || 'panel', kind: kind || 'link',
    code: String(code || '').slice(0, 40),
    created_at: now(), updated_at: now(), note: '',
  };
  data.tasks.unshift(task);
  return { task, dup: false };
}
async function mpCheckSub(env, fetchImpl, now, tgId, data, sub) {
  const found = await mpSearch(env, fetchImpl, sub.keyword);
  let added = 0;
  for (const r of found.results) {
    const key = mpLinkKey(r.link);
    if (sub.seen.includes(key)) continue;
    sub.seen.push(key);
    const { dup } = mpAddTask(data, now,
      { title: r.title, link: r.link, pan: sub.pan, from: 'subscribe' });
    if (!dup) added += 1;
  }
  sub.seen = sub.seen.slice(-200);
  sub.last_check = now();
  sub.last_found = found.results.length;
  if (added > 0) {
    await tgApi(env, 'sendMessage', {
      chat_id: tgId,
      text: `🎬 自动化观影：订阅「${sub.keyword}」找到 ${added} 个新资源，` +
        '已建离线任务，打开软件自动落网盘离线，刮削入库会通知到群里。',
    }, fetchImpl).catch(() => null);
  }
  return added;
}
async function mpAction(env, fetchImpl, now, user, body) {
  const tgId = user.id;
  const data = await mpLoad(env, tgId);
  const action = String(body.action || 'state');
  if (action === 'state') {
    return { ok: true, ...mpView(data),
      sources: mpSearchSources(env).map((e) => e.name) };
  }
  if (action === 'search') {
    const kw = mpCleanTitle(body.keyword);
    if (!kw) return { ok: false, reason: 'empty_keyword' };
    const r = await mpSearch(env, fetchImpl, kw);
    return { ok: true, ...r,
      hint: r.sources.length ? '' :
        '云端还没配搜索源，不编结果：可先订阅这个词，或贴磁力直接建离线任务' };
  }
  if (action === 'subscribe') {
    const kw = mpCleanTitle(body.keyword);
    if (!kw) return { ok: false, reason: 'empty_keyword' };
    if (data.subs.some((e) => e.keyword.toLowerCase() === kw.toLowerCase())) {
      return { ok: true, dup: true, ...mpView(data) };
    }
    if (data.subs.length >= MP_MAX_SUBS) {
      return { ok: false, reason: 'too_many_subs' };
    }
    const sub = { id: 's' + now() + Math.floor(Math.random() * 1e6),
      keyword: kw, pan: MP_PANS.includes(body.pan) ? body.pan : 'auto',
      seen: [], created_at: now(), last_check: 0, last_found: 0 };
    data.subs.unshift(sub);
    const added = await mpCheckSub(env, fetchImpl, now, tgId, data, sub);
    if (!await mpSave(env, tgId, data)) {
      return { ok: false, reason: 'quota_exceeded' };
    }
    return { ok: true, added, ...mpView(data) };
  }
  if (action === 'unsubscribe') {
    data.subs = data.subs.filter((e) => e.id !== body.id);
    await mpSave(env, tgId, data);
    return { ok: true, ...mpView(data) };
  }
  if (action === 'check') {
    let added = 0;
    for (const sub of data.subs.slice(0, 10)) {
      added += await mpCheckSub(env, fetchImpl, now, tgId, data, sub);
    }
    await mpSave(env, tgId, data);
    return { ok: true, added, ...mpView(data) };
  }
  if (action === 'add_task') {
    const link = mpCleanLink(body.link);
    if (!link) return { ok: false, reason: 'bad_link' };
    const { task, dup } = mpAddTask(data, now,
      { title: body.title, link, pan: body.pan, from: 'panel' });
    if (!await mpSave(env, tgId, data)) {
      return { ok: false, reason: 'quota_exceeded' };
    }
    if (!dup) {
      await tgApi(env, 'sendMessage', {
        chat_id: tgId,
        text: `🎬 自动化观影：已建离线任务「${task.title}」，` +
          '打开软件自动落网盘离线。',
      }, fetchImpl).catch(() => null);
    }
    return { ok: true, dup, task, ...mpView(data) };
  }
  if (action === 'delete_task') {
    data.tasks = data.tasks.filter((e) => e.id !== body.id);
    await mpSave(env, tgId, data);
    return { ok: true, ...mpView(data) };
  }
  if (action === 'retry_task') {
    const t = data.tasks.find((e) => e.id === body.id);
    if (t) { t.status = 'pending'; t.note = ''; t.updated_at = now(); }
    await mpSave(env, tgId, data);
    return { ok: true, ...mpView(data) };
  }
  if (action === 'add_rss') {
    const url = String(body.url || '').trim();
    if (!/^https?:\/\/\S+$/.test(url)) return { ok: false, reason: 'bad_url' };
    data.rss = data.rss || [];
    if (!data.rss.some((r) => r.url === url)) {
      data.rss.unshift({ id: 'r' + now(), url: url.slice(0, 500),
        seen: [], created_at: now(), last_check: 0 });
    }
    const added = await mpCheckRss(env, fetchImpl, now, data);
    await mpSave(env, tgId, data);
    return { ok: true, added, ...mpView(data) };
  }
  if (action === 'delete_rss') {
    data.rss = (data.rss || []).filter((e) => e.id !== body.id);
    await mpSave(env, tgId, data);
    return { ok: true, ...mpView(data) };
  }
  if (action === 'sync') {
    mpAddTask(data, now, { title: '目录同步', link: '', pan: 'auto',
      from: 'panel', kind: 'sync' });
    await mpSave(env, tgId, data);
    return { ok: true, ...mpView(data) };
  }
  if (action === 'retry_all') {
    let n = 0;
    for (const t of data.tasks) {
      if (t.status === 'failed') { t.status = 'pending'; t.note = ''; n++; }
    }
    await mpSave(env, tgId, data);
    return { ok: true, retried: n, ...mpView(data) };
  }
  return { ok: false, reason: 'bad_action' };
}
// 壳侧：带绑定凭证拉待离线任务、回报状态。网盘凭证只在手机里，
// 服务器只发任务收状态；done/failed 私发本人通知。
async function mpTasksForShell(env, fetchImpl, now, body) {
  if (!validDeviceId(body.device_id)) {
    return { ok: false, reason: 'bad_credential' };
  }
  const payload = await verifyCredential(
    env, body.credential, body.device_id, now);
  if (!payload) return { ok: false, reason: 'bad_credential' };
  const tgId = payload.tg_id;
  const bound = await boundRecord(env, tgId);
  if (!bound || !boundHasDevice(bound, body.device_id)) {
    return { ok: false, reason: 'unbound' };
  }
  const data = await mpLoad(env, tgId);
  if (body.action === 'report') {
    const t = data.tasks.find((e) => e.id === body.id);
    if (!t) return { ok: false, reason: 'not_found' };
    const st = ['submitted', 'done', 'failed'].includes(body.status)
      ? body.status : '';
    if (!st) return { ok: false, reason: 'bad_status' };
    t.status = st;
    t.note = String(body.note ?? '').slice(0, 200);
    t.updated_at = now();
    await mpSave(env, tgId, data);
    if (st === 'done' || st === 'failed') {
      await tgApi(env, 'sendMessage', {
        chat_id: tgId,
        text: st === 'done'
          ? `✅ 自动化观影入库：「${t.title}」已落网盘，刮削后在软件里看。`
          : `⚠ 自动化观影失败：「${t.title}」${t.note || '离线没成功'}，面板里可重试。`,
      }, fetchImpl).catch(() => null);
    }
    return { ok: true, task: t };
  }
  return { ok: true,
    tasks: data.tasks.filter((e) => e.status === 'pending') };
}

// 段德收磁力（用户确认方案：发磁力给段德→115离线→分类入库→
// 通知，不用填服务器）：私聊/鸿蒙群发磁力/ed2k/迅雷/FTP/HTTPS
// 链接建云端任务，壳拉走落已登录 115/PikPak 离线，清广告+
// 刮削分类+STRM+TG 私发通知在壳侧既有链。/av 番号下载、/rss
// 订阅、/sync 目录同步、/rl 任务重试列表同路（115bot 全集）。
function mpExtractLinks(text) {
  const t = String(text || '');
  const found = t.match(/(magnet:\?xt=urn:btih:[A-Za-z0-9]{32,64}[^\s<>"']*|ed2k:\/\/\|file\|[^\s<>"']+|thunder:\/\/[A-Za-z0-9+/=]+|ftp:\/\/\S+|https?:\/\/\S+\.(?:torrent|mp4|mkv|avi|mov)(?:\?\S*)?)/gi) || [];
  const out = []; const seen = new Set();
  for (const raw of found) {
    const link = mpCleanLink(raw.replace(/[，。；、）】\]]+$/, ''));
    if (!link) continue;
    const key = mpLinkKey(link);
    if (seen.has(key)) continue;
    seen.add(key); out.push(link);
  }
  return out.slice(0, 10);
}
async function mpBotIntake(env, fetchImpl, now, user, chatId, text) {
  const member = await checkMember(env, user.id, fetchImpl);
  if (!member.ok || !member.inGroup) return false; // 群外不回
  const data = await mpLoad(env, user.id);
  const reply = async (msg) => tgApi(env, 'sendMessage',
    { chat_id: chatId, text: msg }, fetchImpl).catch(() => null);
  const cmd = text.split(/\s+/)[0].toLowerCase().replace(/@\w+$/, '');
  const arg = text.slice(text.split(/\s+/)[0].length).trim();
  if (cmd === '/av') {
    const code = arg.toUpperCase().replace(/\s+/g, '');
    if (!/^[A-Z]{2,}-?\d{2,}$/.test(code)) {
      await reply('用法：/av 番号，如 /av SONE-351');
      return true;
    }
    const { dup } = mpAddTask(data, now, { title: code, link: '',
      pan: 'auto', from: 'bot', kind: 'code', code });
    await mpSave(env, user.id, data);
    await reply(dup ? `番号 ${code} 已在任务里`
      : `🎬 番号下载已建任务 ${code}，打开软件自动找磁力落网盘离线，入库私发通知你`);
    return true;
  }
  if (cmd === '/rss') {
    if (!/^https?:\/\/\S+$/.test(arg)) {
      const list = (data.rss || []).map((r, i) =>
        `${i + 1}. ${r.url}`).join('\n');
      await reply(list ? `RSS 订阅：\n${list}\n加订阅：/rss 链接`
        : '用法：/rss 订阅链接（自动抓磁力建离线任务）');
      return true;
    }
    data.rss = data.rss || [];
    if (!data.rss.some((r) => r.url === arg)) {
      data.rss.unshift({ id: 'r' + now(), url: arg.slice(0, 500),
        seen: [], created_at: now(), last_check: 0 });
    }
    const added = await mpCheckRss(env, fetchImpl, now, data);
    await mpSave(env, user.id, data);
    await reply(`📡 RSS 已订阅，本轮抓到 ${added} 个新资源建离线任务`);
    return true;
  }
  if (cmd === '/sync') {
    mpAddTask(data, now, { title: '目录同步', link: '', pan: 'auto',
      from: 'bot', kind: 'sync' });
    await mpSave(env, user.id, data);
    await reply('🔄 目录同步已建任务，打开软件重扫刮削生成 STRM（不删文件）');
    return true;
  }
  if (cmd === '/rl') {
    const failed = data.tasks.filter((t) => t.status === 'failed');
    if (!failed.length) { await reply('没有失败任务'); return true; }
    for (const t of failed) { t.status = 'pending'; t.note = ''; }
    await mpSave(env, user.id, data);
    await reply(`↻ 已重试 ${failed.length} 条失败任务：\n` +
      failed.map((t) => '· ' + t.title).join('\n'));
    return true;
  }
  const links = mpExtractLinks(text);
  if (!links.length) return false;
  let added = 0;
  for (const link of links) {
    const { dup } = mpAddTask(data, now,
      { title: '', link, pan: 'auto', from: 'bot' });
    if (!dup) added += 1;
  }
  await mpSave(env, user.id, data);
  await reply(added
    ? `🎬 已收 ${added} 条链接建离线任务，打开软件自动落 115/PikPak 离线，清广告刮削入库私发通知你`
    : '这条链接已在任务里，不重复离线');
  return true;
}
async function mpCheckRss(env, fetchImpl, now, data) {
  let added = 0;
  for (const r of (data.rss || []).slice(0, 10)) {
    try {
      const res = await fetchImpl(r.url,
        { headers: { 'user-agent': 'Mozilla/5.0 HongmengVision' } });
      const text = (await res.text()).slice(0, 600000);
      for (const link of mpExtractLinks(text.replace(/&amp;/g, '&'))) {
        const key = mpLinkKey(link);
        if (r.seen.includes(key)) continue;
        r.seen.push(key);
        const { dup } = mpAddTask(data, now,
          { title: '', link, pan: 'auto', from: 'rss' });
        if (!dup) added += 1;
      }
      r.seen = r.seen.slice(-200);
      r.last_check = now();
    } catch (_) {}
  }
  return added;
}
// CF cron 追更：wrangler [triggers] 定时触发，逐个有订阅的用户
// 查新资源建任务+TG 通知。没配搜索源直接空跑不烧额度。
export async function mpCron(env, fetchImpl = fetch,
    now = () => Math.floor(Date.now() / 1000)) {
  const hasSources = mpSearchSources(env).length > 0;
  let idx = [];
  try { idx = JSON.parse(await safeGet(env, 'mp:index') || '[]'); }
  catch (_) {}
  if (!Array.isArray(idx)) return { checked: 0, added: 0 };
  let added = 0;
  for (const tgId of idx.slice(0, 20)) {
    const data = await mpLoad(env, tgId);
    if (!data.subs.length && !(data.rss || []).length) continue;
    if (hasSources) for (const sub of data.subs.slice(0, 10)) {
      added += await mpCheckSub(env, fetchImpl, now, tgId, data, sub);
    }
    added += await mpCheckRss(env, fetchImpl, now, data);
    await mpSave(env, tgId, data);
  }
  return { checked: Math.min(idx.length, 20), added };
}

// app 内自动签到（2026-12-18 用户令「新增在 app 里面自动
// 签到」）：打开软件带绑定凭证自动签，不用去群/面板手动签。
// 身份只认凭证 payload 的 tg_id（不信壳上报身份字段），绑定
// 记录须指向本机（换绑后旧凭证拒），doCheckin 内实时查群
// （退群不保活）+连签/积分/保活/群战绩卡与面板签到同路；
// 已签过回 already 不重写不重发群，壳重试幂等。
async function appCheckin(env, fetchImpl, now, body) {
  if (!validDeviceId(body.device_id)) {
    return { ok: false, reason: 'bad_credential' };
  }
  const payload = await verifyCredential(
    env, body.credential, body.device_id, now);
  if (!payload) return { ok: false, reason: 'bad_credential' };
  const tgId = payload.tg_id;
  const bound = await boundRecord(env, tgId);
  if (!bound || !boundHasDevice(bound, body.device_id)) {
    return { ok: false, reason: 'unbound' };
  }
  const prev = await checkinRecord(env, tgId);
  // 先实时查群拿真实姓名给战绩卡，查群结果喂 doCheckin 不重复查。
  const member = await checkMember(env, tgId, fetchImpl);
  if (!member.ok) return { ok: false, reason: 'lookup_failed' };
  if (!member.inGroup) return { ok: false, reason: 'not_member' };
  const card = await doCheckin(env, fetchImpl, now,
    { id: tgId, first_name: member.user?.first_name || prev?.name || '' },
    { member });
  if (card.error) return { ok: false, reason: card.error };
  return { ok: true, checkin: card };
}

// app 内积分兑换保活天数：验凭证+绑定对账+实时查群后走兑换
// 主路（24 积分=1 天），与面板兑换同账同流水防重复。
async function appCheckinExchange(env, fetchImpl, now, body) {
  if (!validDeviceId(body.device_id)) {
    return { ok: false, reason: 'bad_credential' };
  }
  const payload = await verifyCredential(
    env, body.credential, body.device_id, now);
  if (!payload) return { ok: false, reason: 'bad_credential' };
  const tgId = payload.tg_id;
  const bound = await boundRecord(env, tgId);
  if (!bound || !boundHasDevice(bound, body.device_id)) {
    return { ok: false, reason: 'unbound' };
  }
  const prev = await checkinRecord(env, tgId);
  const member = await checkMember(env, tgId, fetchImpl);
  if (!member.ok) return { ok: false, reason: 'lookup_failed' };
  if (!member.inGroup) return { ok: false, reason: 'not_member' };
  const r = await doCheckinExchange(env, fetchImpl, now,
    { id: tgId, first_name: member.user?.first_name || prev?.name || '' },
    body, { member });
  if (r.error) return { ok: false, reason: r.error, ...r };
  return { ok: true, exchange: r };
}

// 源检测统一日志（2026-12-19 用户令）：壳跑完检测把统一日志
// 发机器人，服务端落 detect:log（最近 20 份）并私发管理员
// 分片全文，助手经 /api/detect-log-list（管理员 token）或
// 机器人消息拿来分析哪个站域名哪步取不到。
const DETECT_LOG_CAP = 20;
const DETECT_LOG_MAX_CHARS = 200000;

// 观看排行（2026-12-20 用户令：机器人面板观看排行改为用户观看
// 某某女优某某作品来排行，面板支持播放器播放；自动化观影自动
// 接口是数据库可以在面板上播放）：壳真出画后带绑定凭证上报
// 女优/作品/库内播放线路，服务端按观看次数排行，面板点作品
// 用库内线路在面板播放器直接播。单键 watch:board 聚合，
// 女优/作品各封顶修剪，线路只留最近一条真播成的。
const WATCH_BOARD_CAP = 500;
// 库内榜单兜底种子（yk83 现行库生成）：观看记录还没攒起来时
// 女优榜/作品榜先显库内榜，有真观看记录排前面、种子补位。
const WATCH_SEED = {"actresses":[{"name":"波多野結衣","avatar":"https://c0.jdbstatic.com/avatars/r2/R2Vg.jpg","count":3045,"seed":1},{"name":"大槻ひびき","avatar":"https://v.hersav.me/actress/avatar/524e43026fc04f2d742c87944d3aa5d8_hd.jpg","count":1876,"seed":1},{"name":"風間ゆみ","avatar":"https://v.hersav.me/actress/avatar/b2c036d389baddbcd7f5140b7da27613_hd.jpg","count":1715,"seed":1},{"name":"川上ゆう","avatar":"https://c0.jdbstatic.com/avatars/46/46BR.jpg","count":1567,"seed":1},{"name":"浜崎真緒","avatar":"https://c0.jdbstatic.com/avatars/6v/6v9D.jpg","count":1554,"seed":1},{"name":"篠田ゆう","avatar":"https://v.hersav.me/actress/avatar/bbebce215cba08fbbdf239e1b1e22312_hd.jpg","count":1433,"seed":1},{"name":"澤村レイコ","avatar":"https://c0.jdbstatic.com/avatars/ak/Ak6e.jpg","count":1300,"seed":1},{"name":"AIKA","avatar":"https://c0.jdbstatic.com/avatars/rx/RXbR.jpg","count":1228,"seed":1},{"name":"翔田千里","avatar":"https://c0.jdbstatic.com/avatars/re/REr7.jpg","count":1220,"seed":1},{"name":"つぼみ","avatar":"https://v.hersav.me/actress/avatar/3a2d452910dcf0ed8f3f68b90a0e1086_hd.jpg","count":1208,"seed":1},{"name":"小早川怜子","avatar":"https://c0.jdbstatic.com/avatars/z9/z964.jpg","count":1192,"seed":1},{"name":"森沢かな","avatar":"https://c0.jdbstatic.com/avatars/a0/A0Qy.jpg","count":1175,"seed":1},{"name":"蓮実クレア","avatar":"https://c0.jdbstatic.com/avatars/b0/B0nG.jpg","count":1162,"seed":1},{"name":"新村あかり","avatar":"https://v.hersav.me/actress/avatar/d5476c9796a7b8463f5779781864a25c_hd.jpg","count":1121,"seed":1},{"name":"松本いちか","avatar":"https://v.hersav.me/actress/avatar/d83be1bf752efdbd22056ba59b84bd93_hd.jpg","count":1099,"seed":1},{"name":"北条麻妃","avatar":"https://v.hersav.me/actress/avatar/88d9236fda4ba86382d5944cb944f5b5_hd.jpg","count":1025,"seed":1},{"name":"渚みつき","avatar":"https://v.hersav.me/actress/avatar/ce4d8504eef81e01d0f4db00ed61946c_hd.jpg","count":1010,"seed":1},{"name":"弥生みづき","avatar":"https://v.hersav.me/actress/avatar/156a4f1320b0000e31d40fea10b564d3_hd.jpg","count":970,"seed":1},{"name":"水野朝陽","avatar":"https://c0.jdbstatic.com/avatars/35/35re.jpg","count":949,"seed":1},{"name":"美園和花","avatar":"https://c0.jdbstatic.com/avatars/qa/qA0N.jpg","count":949,"seed":1},{"name":"JULIA","avatar":"https://c0.jdbstatic.com/avatars/1k/1KBW.jpg","count":930,"seed":1},{"name":"吉沢明歩","avatar":"https://c0.jdbstatic.com/avatars/0y/0yVv.jpg","count":912,"seed":1},{"name":"木下ひまり","avatar":"https://c0.jdbstatic.com/avatars/mw/MW44.jpg","count":892,"seed":1},{"name":"あおいれな","avatar":"https://c0.jdbstatic.com/avatars/k5/K5EM.jpg","count":880,"seed":1},{"name":"結城みさ","avatar":"https://c0.jdbstatic.com/avatars/nr/NRp3.jpg","count":879,"seed":1},{"name":"佐々木あき","avatar":"https://v.hersav.me/actress/avatar/ade94a97cd6686d8eeff84354c1f4d28_hd.jpg","count":873,"seed":1},{"name":"美谷朱里","avatar":"https://c0.jdbstatic.com/avatars/gy/gyRE.jpg","count":859,"seed":1},{"name":"枢木あおい","avatar":"https://v.hersav.me/actress/avatar/c64c097c47105545058a5ae405fd35ae_hd.jpg","count":850,"seed":1},{"name":"皆月ひかる","avatar":"https://v.hersav.me/actress/avatar/dfb721b26c8f689c8955eb4292fbffd9_hd.jpg","count":837,"seed":1},{"name":"春菜はな","avatar":"https://c0.jdbstatic.com/avatars/0j/0J0q.jpg","count":836,"seed":1},{"name":"村上涼子","avatar":"https://c0.jdbstatic.com/avatars/ry/RYXD.jpg","count":822,"seed":1},{"name":"篠田あゆみ","avatar":"https://c0.jdbstatic.com/avatars/5r/5R56.jpg","count":820,"seed":1},{"name":"推川ゆうり","avatar":"https://c0.jdbstatic.com/avatars/zq/ZqB6.jpg","count":813,"seed":1},{"name":"北川エリカ","avatar":"https://c0.jdbstatic.com/avatars/9w/9wE.jpg","count":802,"seed":1},{"name":"君島みお","avatar":"https://v.hersav.me/actress/avatar/de57d88922c65a592b85c5597f7afef8_hd.jpg","count":792,"seed":1},{"name":"乙アリス","avatar":"https://v.hersav.me/actress/avatar/3e89fff01c376624f84c58b2dc46d174_hd.jpg","count":787,"seed":1},{"name":"加藤ツバキ","avatar":"https://c0.jdbstatic.com/avatars/g4/g4by.jpg","count":785,"seed":1},{"name":"沙月恵奈","avatar":"https://c0.jdbstatic.com/avatars/zk/zKKN7.jpg","count":772,"seed":1},{"name":"羽月希","avatar":"https://c0.jdbstatic.com/avatars/q8/Q88p.jpg","count":771,"seed":1},{"name":"倉多まお","avatar":"https://v.hersav.me/actress/avatar/1515b0873838312fc8b606bc555aee4b_hd.jpg","count":770,"seed":1},{"name":"真木今日子","avatar":"https://c0.jdbstatic.com/avatars/y3/Y3MD.jpg","count":769,"seed":1},{"name":"吉根ゆりあ","avatar":"https://v.hersav.me/actress/avatar/382acc167c972f950d30d7c26d796a78_hd.jpg","count":759,"seed":1},{"name":"八乃つばさ","avatar":"https://v.hersav.me/actress/avatar/5aafedafc259881c02a63378843ddd91_hd.jpg","count":750,"seed":1},{"name":"田中ねね","avatar":"https://v.hersav.me/actress/avatar/8369de6667cccb1f7dea651c8e50b761_hd.jpg","count":731,"seed":1},{"name":"友田彩也香","avatar":"https://c0.jdbstatic.com/avatars/de/dENv.jpg","count":725,"seed":1},{"name":"春原未来","avatar":"https://c0.jdbstatic.com/avatars/x5/X5AJ.jpg","count":718,"seed":1},{"name":"阿部乃みく","avatar":"https://v.hersav.me/actress/avatar/f088f490776e8f7ddbd7351fac66dbbd_hd.jpg","count":714,"seed":1},{"name":"みひな","avatar":"https://v.hersav.me/actress/avatar/8ef306d99e8b8372ec518f622eeb3bb5_hd.jpg","count":710,"seed":1},{"name":"姫咲はな","avatar":"https://v.hersav.me/actress/avatar/f80fa43be64621d6aba0143b367f1b9d_hd.jpg","count":709,"seed":1},{"name":"広瀬奈々美","avatar":"https://c0.jdbstatic.com/avatars/6x/6x57.jpg","count":709,"seed":1},{"name":"通野未帆","avatar":"https://c0.jdbstatic.com/avatars/05/05OX.jpg","count":699,"seed":1},{"name":"倉本すみれ","avatar":"https://c0.jdbstatic.com/avatars/9d/9DeMq.jpg","count":691,"seed":1},{"name":"紺野ひかる","avatar":"https://v.hersav.me/actress/avatar/7f14b34a5d0a75df8c2825cfececbda7_hd.jpg","count":691,"seed":1},{"name":"加藤ももか","avatar":"https://v.hersav.me/actress/avatar/53e73e4b9223bdb7cf133518f5e08593_hd.jpg","count":687,"seed":1},{"name":"さとう遥希","avatar":"https://c0.jdbstatic.com/avatars/k7/k794.jpg","count":685,"seed":1},{"name":"成瀬心美","avatar":"https://v.hersav.me/actress/avatar/f91283c49b4869ce100f38030cbad475_hd.jpg","count":676,"seed":1},{"name":"天馬ゆい","avatar":"https://c0.jdbstatic.com/avatars/m0/M0xA.jpg","count":672,"seed":1},{"name":"本真ゆり","avatar":"https://v.hersav.me/actress/avatar/218cc88b11e66271f415da81972c3231_hd.jpg","count":671,"seed":1},{"name":"塚田詩織","avatar":"https://c0.jdbstatic.com/avatars/pn/pN8k.jpg","count":668,"seed":1},{"name":"晶エリー","avatar":"https://c0.jdbstatic.com/avatars/1q/1QVd.jpg","count":668,"seed":1},{"name":"さつき芽衣","avatar":"https://v.hersav.me/actress/avatar/218620b83b4b79b1a6df1570e550b8e6_hd.jpg","count":663,"seed":1},{"name":"水城奈緒","avatar":"https://c0.jdbstatic.com/avatars/vw/Vw23.jpg","count":659,"seed":1},{"name":"稲場るか","avatar":"https://v.hersav.me/actress/avatar/aeb43412c3c06fe35d5426e007fbbdfe_hd.jpg","count":656,"seed":1},{"name":"有村のぞみ","avatar":"https://v.hersav.me/actress/avatar/0435e69da7bca6018e123774d3f758df_hd.jpg","count":653,"seed":1},{"name":"有村千佳","avatar":"https://c0.jdbstatic.com/avatars/5d/5dAB.jpg","count":649,"seed":1},{"name":"初美沙希","avatar":"https://c0.jdbstatic.com/avatars/j6/J6Rx.jpg","count":645,"seed":1},{"name":"麻里梨夏","avatar":"https://c0.jdbstatic.com/avatars/g9/G9P5.jpg","count":645,"seed":1},{"name":"冬愛ことね","avatar":"https://v.hersav.me/actress/avatar/7bad21f8823dd8f76fda10fc5f0377cb_hd.jpg","count":640,"seed":1},{"name":"羽生アリサ","avatar":"https://c0.jdbstatic.com/avatars/bk/BkVd.jpg","count":637,"seed":1},{"name":"宝田もなみ","avatar":"https://c0.jdbstatic.com/avatars/gw/GWkD.jpg","count":635,"seed":1},{"name":"佐山愛","avatar":"https://c0.jdbstatic.com/avatars/po/PO5v.jpg","count":632,"seed":1},{"name":"美咲かんな","avatar":"https://v.hersav.me/actress/avatar/9ce18ecdb40252bfa6143eb907f637d9_hd.jpg","count":632,"seed":1},{"name":"椎名ゆな","avatar":"https://v.hersav.me/actress/avatar/a434f1763c3e67181fcd68f27697a4c8_hd.jpg","count":626,"seed":1},{"name":"星奈あい","avatar":"https://v.hersav.me/actress/avatar/14039976bbff6889bc693713d19d7b52_hd.jpg","count":625,"seed":1},{"name":"浜崎りお","avatar":"https://v.hersav.me/actress/avatar/bc2506d3483598917272e926c5dbd472_hd.jpg","count":619,"seed":1},{"name":"森日向子","avatar":"https://c0.jdbstatic.com/avatars/bk/bkxd.jpg","count":609,"seed":1},{"name":"あべみかこ","avatar":"https://v.hersav.me/actress/avatar/6cb576ad341467611614cb9b16a5a96c_hd.jpg","count":604,"seed":1},{"name":"麻美ゆま","avatar":"https://c0.jdbstatic.com/avatars/ex/ex3z.jpg","count":604,"seed":1},{"name":"深田えいみ","avatar":"https://v.hersav.me/actress/avatar/2fd34baece824ef87768d30884578518_hd.jpg","count":603,"seed":1},{"name":"向井藍","avatar":"https://c0.jdbstatic.com/avatars/og/OgK.jpg","count":602,"seed":1},{"name":"優梨まいな","avatar":"https://c0.jdbstatic.com/avatars/ez/EZJ2.jpg","count":597,"seed":1},{"name":"辻井ほのか","avatar":"https://v.hersav.me/actress/avatar/1e0f2516094debe2c09a9ea40a8e530f_hd.jpg","count":597,"seed":1},{"name":"東條なつ","avatar":"https://v.hersav.me/actress/avatar/8118bedf6736092c0b130ccf3ccb72a2_hd.jpg","count":592,"seed":1},{"name":"上原亜衣","avatar":"https://c0.jdbstatic.com/avatars/2d/2D6w.jpg","count":591,"seed":1},{"name":"永瀬ゆい","avatar":"https://v.hersav.me/actress/avatar/6a3d848b620c64f10053f80af0da9aa1_hd.jpg","count":591,"seed":1},{"name":"藤森里穂","avatar":"https://c0.jdbstatic.com/avatars/8p/8pk9.jpg","count":588,"seed":1},{"name":"椿りか","avatar":"https://v.hersav.me/actress/avatar/f44c3e6b0e928b3e5e93d07f5c6e87aa_hd.jpg","count":576,"seed":1},{"name":"今井夏帆","avatar":"https://c0.jdbstatic.com/avatars/vn/vNZ8.jpg","count":570,"seed":1},{"name":"黒川すみれ","avatar":"https://v.hersav.me/actress/avatar/8139370f5b349ac31d56a084c039acd2_hd.jpg","count":565,"seed":1},{"name":"松本菜奈実","avatar":"https://c0.jdbstatic.com/avatars/yz/YZyp.jpg","count":564,"seed":1},{"name":"栄川乃亜","avatar":"https://c0.jdbstatic.com/avatars/5r/5rkM.jpg","count":553,"seed":1},{"name":"桜井あゆ","avatar":"https://c0.jdbstatic.com/avatars/pp/PP4J.jpg","count":550,"seed":1},{"name":"一条みお","avatar":"https://v.hersav.me/actress/avatar/d85283e1b21343ee6fe617b4f61c0ae8_hd.jpg","count":548,"seed":1},{"name":"北野未奈","avatar":"https://c0.jdbstatic.com/avatars/zx/ZXy46.jpg","count":543,"seed":1},{"name":"末広純","avatar":"https://c0.jdbstatic.com/avatars/me/meyAY.jpg","count":542,"seed":1},{"name":"椎名そら","avatar":"https://v.hersav.me/actress/avatar/ec4d0b132e5087688d94bce7f1fa4d4d_hd.jpg","count":541,"seed":1},{"name":"神納花","avatar":"https://c0.jdbstatic.com/avatars/v9/V9yX.jpg","count":541,"seed":1},{"name":"澁谷果歩","avatar":"https://imgcdn10.vcwinford.cc/actress/1027409-t.jpg","count":538,"seed":1},{"name":"中森玲子","avatar":"https://c0.jdbstatic.com/avatars/x4/x43Q.jpg","count":532,"seed":1},{"name":"宮沢ちはる","avatar":"https://v.hersav.me/actress/avatar/6ee2d18003d69869468d33b0556739bc_hd.jpg","count":521,"seed":1}],"works":[{"code":"SMA-438","title":"SMA-438 美脚×ローライズ短パン×露出デート 大槻ひびき","cover":"https://v.hersav.me/images/av/e569f5faddb234dfcd426cb58f62b7db.jpg","actresses":["大槻ひびき"],"play_url":"https://c.surrit.com/e03f77e5-c9fb-4063-b8b5-fca8b53b09ec/playlist.m3u8","play_from":"MissAV","count":0,"seed":1},{"code":"DMBC-001","title":"DMBC-001 きまぐれ☆ボンテージクイーンのM男調教 大槻ひびき","cover":"https://v.hersav.me/images/av/094ffcbcb7793a75c194432847d35e1e.jpg","actresses":["大槻ひびき"],"play_url":"https://surrit.com/e68baac2-6f68-4b3d-af6a-05ca6bfa6f65/playlist.m3u8","play_from":"MissAV","count":0,"seed":1},{"code":"UPSM-082","title":"UPSM-082 Vanilla Body ひびき - 大槻ひびき","cover":"https://v.hersav.me/images/av/fe167eb921d27a1800bc889a9fa32bfb.jpg","actresses":["大槻ひびき"],"play_url":"https://c.surrit.com/2bdfffa0-ab5a-4ef3-8106-b850e56c8f6c/playlist.m3u8","play_from":"MissAV","count":0,"seed":1},{"code":"NPS-087","title":"NPS-087 女監督ハルナの素人レズナンパ49 - 大槻ひびき","cover":"https://v.hersav.me/images/av/7a22cdc78a2417f00d747023ba5bf461.jpg","actresses":["大槻ひびき"],"play_url":"https://c.surrit.com/cadfaae3-5222-425f-9638-726ad8fc65ae/playlist.m3u8","play_from":"MissAV","count":0,"seed":1},{"code":"DIGI-151","title":"DIGI-151 VS. 大槻ひびき","cover":"https://v.hersav.me/images/av/1cacbf618bc068ec6ec0b38d796c8f9f.jpg","actresses":["大槻ひびき"],"play_url":"https://c.surrit.com/d6328146-3bb7-42bb-8311-cfd3aef18c80/playlist.m3u8","play_from":"MissAV","count":0,"seed":1},{"code":"ZZZD-04","title":"ZZZD-04 ベスト・オブ・実録出版 4 - 飯島夏希","cover":"https://v.hersav.me/images/av/14826766b64b64372cf06e042df17b93.jpg","actresses":["彩花ゆめ","春風えみ","有沢りさ","永瀬あき","稲森ケイト","篠原絵梨香","葉月奈穂","辻さき","飯島夏希","麻生梨奈"],"play_url":"https://v.hersav.me/14826766b64b64372cf06e042df17b93/14826766b64b64372cf06e042df17b93.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"","title":"可爱的女高中生的高潮 不间断4小时","cover":"https://v.hersav.me/images/av/bf224da170635216e15d5f3ffeb9a146.jpg","actresses":[],"play_url":"https://v.hersav.me/bf224da170635216e15d5f3ffeb9a146/bf224da170635216e15d5f3ffeb9a146.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZZR-048","title":"ZZR-048 首都圈 圆光 48","cover":"https://v.hersav.me/images/av/e4e7acdcf3ea1df36e585b77d6a94709.jpg","actresses":["素人"],"play_url":"https://v.hersav.me/e4e7acdcf3ea1df36e585b77d6a94709/e4e7acdcf3ea1df36e585b77d6a94709.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZZR-042","title":"ZZR-042 首都圈 圆光 42","cover":"https://v.hersav.me/images/av/d79d5a1efedbea6c60bf7f2d701b8abb.jpg","actresses":["素人"],"play_url":"https://v.hersav.me/d79d5a1efedbea6c60bf7f2d701b8abb/d79d5a1efedbea6c60bf7f2d701b8abb.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZZ-002","title":"ZZ-002 生女子校生 …顔射マニアに贈る…ザ ぶっかけ33人","cover":"https://v.hersav.me/images/av/0a186a414456249aad6e112434d86848.jpg","actresses":[],"play_url":"https://v.hersav.me/0a186a414456249aad6e112434d86848/0a186a414456249aad6e112434d86848.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZZ-001","title":"ZZ-001 生女子校生 四つん這いになってまんこ見せて36人","cover":"https://v.hersav.me/images/av/27600baeea865c76654bd2675caa55c7.jpg","actresses":[],"play_url":"https://v.hersav.me/27600baeea865c76654bd2675caa55c7/27600baeea865c76654bd2675caa55c7.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZYON-008","title":"ZYON-008 都心で働くロリ社長 連続ごほうびエッチ4時間 - 佳苗るか","cover":"https://v.hersav.me/images/av/014916107139f2a70ac3fff0dd59d067.jpg","actresses":["佳苗るか","柊木なな","楓ゆうか","水沢みゆ"],"play_url":"https://v.hersav.me/014916107139f2a70ac3fff0dd59d067/014916107139f2a70ac3fff0dd59d067.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"","title":"说到底，一切都是为了身体。4小时专注于风格的表演","cover":"https://v.hersav.me/images/av/4f2eee46227a7253ba0260f2a38ee71c.jpg","actresses":["内村りな","川菜美鈴","橘優花","西野ななみ"],"play_url":"https://v.hersav.me/4f2eee46227a7253ba0260f2a38ee71c/4f2eee46227a7253ba0260f2a38ee71c.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"","title":"享受5位美女的极致身材、凸显她们超大乳房的姿势和为自慰者精心挑选的角度的4小时。","cover":"https://v.hersav.me/images/av/5b6150e91440a3b8266e7fe196bc5cc2.jpg","actresses":["素人"],"play_url":"https://v.hersav.me/5b6150e91440a3b8266e7fe196bc5cc2/5b6150e91440a3b8266e7fe196bc5cc2.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZYON-0054","title":"ZYON-0054小时年轻变态家庭主妇吃东西","cover":"https://v.hersav.me/images/av/b6c9badf6739a90e2cd26c5e4c92298e.jpg","actresses":["素人"],"play_url":"https://v.hersav.me/b6c9badf6739a90e2cd26c5e4c92298e/b6c9badf6739a90e2cd26c5e4c92298e.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZYON-003","title":"ZYON-003 140cm台のミニマムサイズ！な・の・に おっぱいだけドデカサイズ！4時間大長編！ - 南ほのか","cover":"https://v.hersav.me/images/av/9e13975b09c71eb2a529aedd76b4be50.jpg","actresses":["南ほのか","持田美琴","新田麻里"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/13/8183bd6d/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZXY-020","title":"ZXY-020 緊急ハメ撮り！ 「今日、私AV出ます…」 埼玉県出身 さくら23歳 - 藤森さくら","cover":"https://v.hersav.me/images/av/ce61d88cba4fc4c6b9433f9e4643c7be.jpg","actresses":["藤森さくら"],"play_url":"https://v.hersav.me/ce61d88cba4fc4c6b9433f9e4643c7be/ce61d88cba4fc4c6b9433f9e4643c7be.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZXY-016","title":"ZXY-016 綺麗なOLさん、ヤラシテください。「まな美さんヤラシテ。」 - 小向まな美","cover":"https://v.hersav.me/images/av/2488c57901933700b246fb1ff960008b.jpg","actresses":["小向まな美"],"play_url":"https://v.hersav.me/2488c57901933700b246fb1ff960008b/2488c57901933700b246fb1ff960008b.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZXY-015","title":"ZXY-015 巨乳の可愛い娘、ヤラシテください。「ひよこちゃんヤラシテ。」 - 森永ひよこ","cover":"https://v.hersav.me/images/av/147b688821eeddc414e1b2566f58373b.jpg","actresses":["森永ひよこ"],"play_url":"https://v.hersav.me/147b688821eeddc414e1b2566f58373b/147b688821eeddc414e1b2566f58373b.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZXY-014","title":"ZXY-014 僕の彼女と友達の彼女どっちがエロい？ - 高橋メイ","cover":"https://v.hersav.me/images/av/11adc684deb9e653cf056ba17c3ee0fb.jpg","actresses":["優喜ゆり","高橋メイ"],"play_url":"https://v.hersav.me/11adc684deb9e653cf056ba17c3ee0fb/11adc684deb9e653cf056ba17c3ee0fb.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZXY-013","title":"ZXY-013 お尻の綺麗なお姉さん、ヤラシテください。「ミキさんヤラシテ。」 - 森山みき","cover":"https://v.hersav.me/images/av/eb2628d52dd4fbb91a8da11283220d9b.jpg","actresses":["森山みき"],"play_url":"https://v.hersav.me/eb2628d52dd4fbb91a8da11283220d9b/eb2628d52dd4fbb91a8da11283220d9b.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZXY-012","title":"ZXY-012 痴女GALマナ☆初めての逆ナンパ - 泉麻那","cover":"https://v.hersav.me/images/av/0ad51b339698df1394cb8701cb240383.jpg","actresses":["泉麻那"],"play_url":"https://v.hersav.me/0ad51b339698df1394cb8701cb240383/0ad51b339698df1394cb8701cb240383.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZXY-007","title":"ZXY-007 人妻 Delivery 04 ゆり（B.83C-cup W.56 H.84） - 愛音ゆり","cover":"https://v.hersav.me/images/av/9fb53db74f961864558091067c2fb1f8.jpg","actresses":["愛音ゆり"],"play_url":"https://v.hersav.me/9fb53db74f961864558091067c2fb1f8/9fb53db74f961864558091067c2fb1f8.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZXY-006","title":"ZXY-006 OL Delivery 03 あんな（B.88D-cup W.57 H.88） - 伊吹杏奈","cover":"https://v.hersav.me/images/av/2da8b5114fe46e64e9c93dc6d7eb9043.jpg","actresses":["伊吹杏奈"],"play_url":"https://v.hersav.me/2da8b5114fe46e64e9c93dc6d7eb9043/2da8b5114fe46e64e9c93dc6d7eb9043.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZXY-005","title":"ZXY-005 人妻 Delivery 03 えりか（B.84D-cup W.59 H.88） - 平松恵理香","cover":"https://v.hersav.me/images/av/480b485a13cf436b68ed80064efcdb75.jpg","actresses":["平松恵理香"],"play_url":"https://v.hersav.me/480b485a13cf436b68ed80064efcdb75/480b485a13cf436b68ed80064efcdb75.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZXY-004","title":"ZXY-004 OL Delivery 02 さな（B.83D-cup W.58 H.86） - 紗奈","cover":"https://v.hersav.me/images/av/90db2f109c408309b1a3712fee8e33d1.jpg","actresses":["紗奈"],"play_url":"https://v.hersav.me/90db2f109c408309b1a3712fee8e33d1/90db2f109c408309b1a3712fee8e33d1.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZXY-003","title":"ZXY-003 人妻 Delivery 02 みちる（B.94F-cup W.58 H.84） - 桜みちる","cover":"https://v.hersav.me/images/av/811678c7bfcd119795ea1ab6faacf565.jpg","actresses":["桜みちる"],"play_url":"https://v.hersav.me/811678c7bfcd119795ea1ab6faacf565/811678c7bfcd119795ea1ab6faacf565.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZXY-002","title":"ZXY-002 OL Delivery 01 りの（B.85D-cup W.59 H.87） - 今野梨乃","cover":"https://v.hersav.me/images/av/42f0c4eb9a66e539f543f4109a4e7de3.jpg","actresses":["今野梨乃"],"play_url":"https://v.hersav.me/42f0c4eb9a66e539f543f4109a4e7de3/42f0c4eb9a66e539f543f4109a4e7de3.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZXY-001","title":"ZXY-001 人妻 Delivery 01 りほ（B.85D-cup W.59 H.88） - 小林里穂","cover":"https://v.hersav.me/images/av/45ce283a83ce6c72df4812d34b0f4d4d.jpg","actresses":["小林里穂"],"play_url":"https://v.hersav.me/45ce283a83ce6c72df4812d34b0f4d4d/45ce283a83ce6c72df4812d34b0f4d4d.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"","title":"受虐狂美丽人妻名人已婚妇女x中出调教芦屋由子","cover":"https://v.hersav.me/images/av/7035c37ca01d8c17418e2ee432b24e09.jpg","actresses":["芦屋唯子"],"play_url":"https://v.hersav.me/7035c37ca01d8c17418e2ee432b24e09/7035c37ca01d8c17418e2ee432b24e09.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZURA-06","title":"ZURA-06 凌辱的快感 漣ゆめ","cover":"https://v.hersav.me/images/av/430d2658ab31a1c3a16821ef4d17e31b.jpg","actresses":["漣ゆめ"],"play_url":"https://v.hersav.me/430d2658ab31a1c3a16821ef4d17e31b/430d2658ab31a1c3a16821ef4d17e31b.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZURA-05","title":"ZURA-05 凌辱的快感 麻布じゅん","cover":"https://v.hersav.me/images/av/a7bf14c2de667fe53781c8819e9cd2be.jpg","actresses":["麻布じゅん"],"play_url":"https://v.hersav.me/a7bf14c2de667fe53781c8819e9cd2be/a7bf14c2de667fe53781c8819e9cd2be.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZURA-04","title":"ZURA-04 凌辱的快感 美原咲子 - 園崎美弥","cover":"https://v.hersav.me/images/av/2e640c8e309cd975538647c3db34da01.jpg","actresses":["園崎美弥"],"play_url":"https://v.hersav.me/2e640c8e309cd975538647c3db34da01/2e640c8e309cd975538647c3db34da01.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUMA-001","title":"ZUMA-001一位丰满的素人妻子已经19年没有做爱了，这是一段时间以来第一次沉浸在快乐中。Yurika（41岁/H罩杯）","cover":"https://v.hersav.me/images/av/a259c7d8b15c730bc50bac7f6d65434d.jpg","actresses":["素人"],"play_url":"https://v.hersav.me/a259c7d8b15c730bc50bac7f6d65434d/a259c7d8b15c730bc50bac7f6d65434d.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUM-001","title":"ZUM-001 一日義母 マニアの精子を膣にたっぷりと中だしおねだり陵● 円城ひとみ","cover":"https://v.hersav.me/images/av/23b3545f1dd401145bca8696b50e795c.jpg","actresses":["円城ひとみ"],"play_url":"https://v.hersav.me/23b3545f1dd401145bca8696b50e795c/23b3545f1dd401145bca8696b50e795c.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"","title":"沉迷于乳头用媚药霜上门推销的已婚妇女们","cover":"https://v.hersav.me/images/av/6ddfbfb0fe77014b11562a9c4139086c.jpg","actresses":[],"play_url":"https://t33.cdn2020.com/video/m3u8/2019/07/29/78546e3a/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"","title":"亲戚的姐姐暗中勾引我让我生孩子","cover":"https://v.hersav.me/images/av/a49f282a0270468d1139f426f69a15ae.jpg","actresses":["佐々木あき","北川エリカ","白石りん","若菜奈央"],"play_url":"https://t27.cdn2020.com/video/m3u8/2026/07/06/bb0f47c1/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-137","title":"ZUKO-137 パーソナルトレーナーがスパルタ！エロすぎたから子作り - AIKA","cover":"https://v.hersav.me/images/av/9586a09026e0a9163aa9b5bbe4153129.jpg","actresses":["AIKA","吉川あいみ","水野朝陽","葉月七瀬"],"play_url":"https://t27.cdn2020.com/video/m3u8/2026/07/01/374ec992/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"","title":"十个姐姐透露你的鸡巴永远可爱。","cover":"https://v.hersav.me/images/av/a98cdb2613c1f2ade1b1e88b20fe33c8.jpg","actresses":["佐藤千明","夏希みなみ","大槻ひびき","新村あかり","新村晶","泉ののか","玉木くるみ","矢澤美々","花崎りこ","跡美しゅり","麻里梨夏"],"play_url":"https://t27.cdn2020.com/video/m3u8/2026/07/01/1a1d82f2/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-131","title":"ZUKO-131 おち○ちんを褒めて励まし自信をつける最先端不妊治療クリニック - 羽月希","cover":"https://v.hersav.me/images/av/6d08132213462e0a5e55146ff0ced05b.jpg","actresses":["あず希","彩奈リナ","来栖らいち","相澤ゆりな","美泉咲","羽月希","蓮実クレア"],"play_url":"https://t27.cdn2020.com/video/m3u8/2026/07/11/0af290f1/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-129","title":"ZUKO-129 コスプレイヤー達が撮影会のためなら何でもしすぎるから子作り - 水谷心音（藤崎りお）","cover":"https://v.hersav.me/images/av/9f8c3d7b0cc43e186045a8934efe5fcb.jpg","actresses":["向井藍","愛瀬美希","栄川乃亜","水谷心音"],"play_url":"https://v.hersav.me/4bb68f3478a199c5ef6cedc84e3d313a/4bb68f3478a199c5ef6cedc84e3d313a.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"","title":"手法诊所的顾客太担心纤细的身体，所以做个孩子","cover":"https://v.hersav.me/images/av/e2763bcc3256f8e506845e78c5049fe0.jpg","actresses":["佐藤千明","夏希みなみ","愛羽なな","相原翼"],"play_url":"https://t27.cdn2020.com/video/m3u8/2026/06/22/943cc236/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-127","title":"ZUKO-127 おっぱいインストラクターまるごと全員に種くばり - 水野朝陽","cover":"https://v.hersav.me/images/av/7288774fe04db444781ea9b184173ed2.jpg","actresses":["二宮和香","二階堂ゆり","彩奈リナ","成海さやか","水野朝陽","笹倉杏","若槻みづな","西条沙羅"],"play_url":"https://t27.cdn2020.com/video/m3u8/2026/06/22/463c239a/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"","title":"我太喜欢和 Shoji 一起玩了。","cover":"https://v.hersav.me/images/av/4918d29045db878e13c4d9d711a70ee7.jpg","actresses":["姫川ゆうな","矢澤美々","長澤ルナ"],"play_url":"https://t27.cdn2020.com/video/m3u8/2026/06/22/9b4a5f75/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"","title":"姐姐在我家举办的酒会","cover":"https://v.hersav.me/images/av/d4cee8d0c6ee67ad86b75c0bfc9bbd9d.jpg","actresses":["加藤あやの","推川ゆうり","星あんず","涼南佳奈","真島かおる","竹内真琴","篠田ゆう","西崎さやか","青葉優香"],"play_url":"https://t27.cdn2020.com/video/m3u8/2026/06/22/4a5afbbd/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"","title":"在手术过程中播种所有美容师","cover":"https://v.hersav.me/images/av/70f02a0c941d327bce1707f15ba52c51.jpg","actresses":["中川絢音","丸山れおな","北村玲奈","宮沢ゆかり","小西まりえ","栗原ゆい","河北はるな","立花まゆ","青木真奈美"],"play_url":"https://v.hersav.me/51b3821f765890ac0c488864743e5c75/51b3821f765890ac0c488864743e5c75.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-123","title":"ZUKO-123 厳しい母とその友人がエロすぎたから子作り - 蓮実クレア","cover":"https://v.hersav.me/images/av/961cfe33f0200f5eda4ae60f8523a2aa.jpg","actresses":["二宮和香","花崎りこ","蓮実クレア"],"play_url":"https://v.hersav.me/961cfe33f0200f5eda4ae60f8523a2aa/961cfe33f0200f5eda4ae60f8523a2aa.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-122","title":"ZUKO-122 きゅんきゅんメイド喫茶 まるごと全員に種配り - 水城奈緒","cover":"https://v.hersav.me/images/av/4239367a0c974cf37e1047c5f74db91a.jpg","actresses":["今永亜美","加藤あやの","大槻ひびき","大槻响","宮野ゆかな","星あんず","松本メイ","水城奈緒","波多野結衣","田中かりな","福咲れん","竹内真琴","雛森みこ"],"play_url":"https://t33.cdn2020.com/video/m3u8/2021/08/26/4a7e55ec/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"","title":"生孩子是因为我的房子被上帝占领了 JK","cover":"https://v.hersav.me/images/av/3069e7534e30a43c4a4c6835fcb6da3e.jpg","actresses":["あべみかこ","北川ゆず","相原翼","麻里梨夏"],"play_url":"https://t27.cdn2020.com/video/m3u8/2026/06/25/9a353d79/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"","title":"每个人的超级著名性俱乐部训练营","cover":"https://v.hersav.me/images/av/77f4868743e2798dbbc09ad052526e98.jpg","actresses":["あおいれな","なつめ愛莉","咲坂花恋","川村まや","成海さやか","矢澤美々","神波多一花","神納花","西尾れむ","香山亜衣"],"play_url":"https://t33.cdn2020.com/video/m3u8/2023/02/04/10057e40/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"","title":"为我们的精英家庭举办 ● 因为技术太有效而生孩子","cover":"https://v.hersav.me/images/av/3768b80bb609212805ba8c403cbce44f.jpg","actresses":["あべみかこ","佐々木あき","広瀬うみ","神波多一花"],"play_url":"https://t33.cdn2020.com/video/m3u8/2025/06/17/f546ab2b/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"","title":"与椎名空叫的朋友一起狂欢","cover":"https://v.hersav.me/images/av/d397b3190773978d3974cb0bcc5b778b.jpg","actresses":["あず希","亞須希","八ッ橋さい子","八橋彩子","宮沢ゆかり","宮澤由香里","幸田ユマ","幸田由真","成海さやか","成海沙也加","春原未来","椎名そら","椎名空","橘メアリー","橘瑪麗"],"play_url":"https://t33.cdn2020.com/video/m3u8/2023/08/12/1359ae84/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"","title":"鹤佩塔三姐妹嫉妒她的巨乳，所以要生孩子","cover":"https://v.hersav.me/images/av/340693879ba79192ce5eca878fd55eb5.jpg","actresses":["姫川ゆうな","小谷みのり","笹倉杏","跡美しゅり"],"play_url":"https://t27.cdn2020.com/video/m3u8/2026/08/12/14cef896/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-116","title":"ZUKO-116 ぬるぬる！サンバ！闘魂注入！猫！あなたのちん○ん盛り上げ祭 - 吉川あいみ","cover":"https://v.hersav.me/images/av/707ac9339d90f1cd6409f2a84b8564a6.jpg","actresses":["あず希","吉川あいみ","広瀬うみ","相澤ゆりな"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/08/24/19afa37d/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-115","title":"ZUKO-115 妹3人にいたずら子作り 2 - 大島美緒","cover":"https://v.hersav.me/images/av/461458fff54c88cb90657851868aeb73.jpg","actresses":["さくらみゆき","大島美緒","観月奏"],"play_url":"https://t33.cdn2020.com/video/m3u8/2022/02/12/1847f501/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-114","title":"ZUKO-114 巨乳村の御肉体祭がエロすぎたから子作り - 北川エリカ","cover":"https://v.hersav.me/images/av/d629395b892cb1959d757b50c01c2c41.jpg","actresses":["北川エリカ","吉川あいみ","彩奈リナ","水野朝陽"],"play_url":"https://t27.cdn2020.com/video/m3u8/2026/08/17/60179e8e/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-113","title":"ZUKO-113 大島美緒再開発計画 - 蓮実クレア","cover":"https://v.hersav.me/images/av/07438bdaff8e755695558af2666db712.jpg","actresses":["三宅美香","大島美緒","桜木優希音"],"play_url":"https://v.hersav.me/07438bdaff8e755695558af2666db712/07438bdaff8e755695558af2666db712.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-112","title":"ZUKO-112 親友グループが突然女体化したから子作り - 乙葉ななせ","cover":"https://v.hersav.me/images/av/72eda9a0696e15d6f8274f69af3478f9.jpg","actresses":["乙葉ななせ","帆月なつめ","広瀬うみ","鈴屋いちご"],"play_url":"https://t33.cdn2020.com/video/m3u8/2022/07/05/58dcce62/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-111","title":"ZUKO-111 （財）おちん○ん研究所に入所したから子作り - 佳苗るか","cover":"https://v.hersav.me/images/av/7f510a2ef54152e01199ec699a71ae15.jpg","actresses":["ルロア・クララ","佳苗るか","咲乃柑菜","森沢かな"],"play_url":"https://v.hersav.me/5aea718527a7446c0cd375789b4cbb7c/5aea718527a7446c0cd375789b4cbb7c.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-110","title":"ZUKO-110 我が家のメイド達の再教育が完了したから子作り - 蓮実クレア","cover":"https://v.hersav.me/images/av/5c56c85d18d70254bdd2ddbdbd091d61.jpg","actresses":["あゆな虹恋","一ノ瀬恋","浅田結梨","荻野舞","蓮実クレア"],"play_url":"https://v.hersav.me/5c56c85d18d70254bdd2ddbdbd091d61/5c56c85d18d70254bdd2ddbdbd091d61.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-109","title":"ZUKO-109 神波多一花さんが呼んできたお友達と乱交","cover":"https://v.hersav.me/images/av/09854330df8aa01078dc7f6949457066.jpg","actresses":["三宅美香","佐野あおい","倉持りん","日高結愛","相澤ゆりな","神波多一花","美咲ゆう"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/04/55b69a71/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-108","title":"ZUKO-108 うちのギャル姉妹4人がハチャメチャすぎたから子作り - AIKA","cover":"https://v.hersav.me/images/av/7609206279de152b9f979f7b9f0a6bb2.jpg","actresses":["AIKA","丸山れおな","藤本紫媛"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/04/7e1c072a/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"","title":"冲塞约！ !!存在于杉并区的神秘性邪教","cover":"https://v.hersav.me/images/av/31b68a66a2cbf4c3a4e510e7b1d050c3.jpg","actresses":["AIKA","乙葉ななせ","佳苗るか","広瀬奈々美"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/08/29/32c82132/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-106","title":"ZUKO-106 再会した同級生人妻がエロすぎたから子作り - 蓮実クレア","cover":"https://v.hersav.me/images/av/13ed13c2b563b5fc5b4f14ebd77fdae8.jpg","actresses":["卯水咲流","吹石れな","神納花","蓮実クレア"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/08/29/ca03f650/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-105","title":"ZUKO-105 ロリっ娘集団の全力逆ナンちん狩り総会 - 尾上若葉","cover":"https://v.hersav.me/images/av/1b89f74612f49e82907bbfc5f5e6b212.jpg","actresses":["さとう愛理","尾上若葉","白間れおな","跡美しゅり"],"play_url":"https://v.hersav.me/161e8edde8012399b20c859c223ab44c/161e8edde8012399b20c859c223ab44c.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-104","title":"ZUKO-104 娘とその友達がエロすぎたから子作り - 川村まや","cover":"https://v.hersav.me/images/av/bd113801a4d81ffe9acd29be20773b1d.jpg","actresses":["川村まや","椎名そら","渡辺そら","鳥井真央"],"play_url":"https://v.hersav.me/63ed7f02ddb608c6295fc89f28b948f1/63ed7f02ddb608c6295fc89f28b948f1.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-103","title":"ZUKO-103 田舎の親戚の若いのまるごと全員に種くばり - 愛代さやか","cover":"https://v.hersav.me/images/av/9b230f957374e319142d4f719261b171.jpg","actresses":["七瀬ともか","千野くるみ","原千草","大沢ひなの","愛代さやか","斉藤みゆ","柊莉々花","椿かなめ","楠千夏","永原まい","瀬川るか","真崎香奈","葵千恵"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/08/26/d39a604d/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-102","title":"ZUKO-102 裸族がホームステイでやってきた！から子作り - AIKA","cover":"https://v.hersav.me/images/av/eb1a4725e39f7a2e3d26c9094a4f63f8.jpg","actresses":["AIKA","サリー","松本メイ"],"play_url":"https://t33.cdn2020.com/video/m3u8/2020/07/19/54a9d7d2/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-101","title":"ZUKO-101 妹が我が家で開催したクラス会 まるごと全員に種くばり - 春日野結衣","cover":"https://v.hersav.me/images/av/a825799e94eb1a1c32415d90bb05ddb9.jpg","actresses":["吹石みゆ","愛咲えな","日高結愛","春日野結衣","柳あきら","桜ちなみ","森星いまり","槇原愛菜","玉城マイ","美木ななみ","逢沢るる","里美まゆ","間宮つくし"],"play_url":"https://v.hersav.me/2636d65dfcc90affdac6dbb4f7a07fd1/2636d65dfcc90affdac6dbb4f7a07fd1.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-100","title":"ZUKO-100 姪と叔母さんが凄い身体すぎるから子作り - 美月優芽","cover":"https://v.hersav.me/images/av/4d32defbb591826f1f20bc3e6ee69014.jpg","actresses":["吉川あいみ","瀬田奏恵","篠田あゆみ","美月優芽"],"play_url":"https://v.hersav.me/210ca029868eb3fe26e45a3f76fe2863/210ca029868eb3fe26e45a3f76fe2863.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-099","title":"ZUKO-099 町内の奥さま まるごと全員に種くばり - 加山なつこ","cover":"https://v.hersav.me/images/av/ce019027da978754e7917db4e8ece604.jpg","actresses":["内山まい","加山なつこ","南瀬奈","吉田花","松岡みれい","椎名りりこ","澤村レイコ","片瀬仁美","神ユキ","綾瀬みなみ","藤井凛"],"play_url":"https://t33.cdn2020.com/video/m3u8/2022/11/14/df3298a9/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-098","title":"ZUKO-098 うちの真面目な妹達が親戚のギャルに感化されよったから子作り - AIKA","cover":"https://v.hersav.me/images/av/0ec0bdbd6d1e327ac8b9ac7a36930ef4.jpg","actresses":["AIKA","宮崎あや","広瀬うみ","早川瑞希","跡美しゅり"],"play_url":"https://t33.cdn2020.com/video/m3u8/2023/02/04/708f9c5c/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-097","title":"ZUKO-097 女子校の陸上部まるごと全員と中出し乱交 - 橘かえで","cover":"https://v.hersav.me/images/av/b37155bb96cfc8d3d828ee457e6b6eb6.jpg","actresses":["しほのちさ","ゆり菜すず","三井ほのか","嘉門ゆうか","宇野杏奈","宮沢あめり","川菜ひかる","森保さな","橘かえで","花咲かんな"],"play_url":"https://v.hersav.me/808896c56317c5405f5877ed42beb520/808896c56317c5405f5877ed42beb520.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-096","title":"ZUKO-096 超カタブツ一家が真面目エロすぎるから子作り - 神波多一花","cover":"https://v.hersav.me/images/av/6de42a198014e50471d0286ac832adf3.jpg","actresses":["サリー","月島ななこ","河北紗依","神波多一花"],"play_url":"https://t33.cdn2020.com/video/m3u8/2026/01/22/6081274c/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-095","title":"ZUKO-095 女子校の寮まるごと全員と中出し乱交〜冬〜 - 早瀬ありす","cover":"https://v.hersav.me/images/av/07a8d3710507f346d1c735920641dfec.jpg","actresses":["二宮ナナ","佳苗るか","宮下華奈","宮森菜月","早川伊織","早瀬ありす","牧村ひな","稲葉由香","若菜みなみ","荻野舞"],"play_url":"https://v.hersav.me/07a8d3710507f346d1c735920641dfec/07a8d3710507f346d1c735920641dfec.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-094","title":"ZUKO-094 おっぱい保母さんが優しく育ててくれるから子作り - 羽鳥みか","cover":"https://v.hersav.me/images/av/a679dde4355ba22275379fc818679caa.jpg","actresses":["倉多まお","千乃あずみ","澁谷果歩","羽鳥みか"],"play_url":"https://v.hersav.me/a679dde4355ba22275379fc818679caa/a679dde4355ba22275379fc818679caa.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-093","title":"ZUKO-093 我が校の生徒会が厳しすぎるから子作り - 蓮実クレア","cover":"https://v.hersav.me/images/av/c908a8fc995dbaf8bc9fb01a37a4dd15.jpg","actresses":["乙葉ななせ","夏希みなみ","荻野舞","蓮実クレア"],"play_url":"https://v.hersav.me/a09472a06f0b2530660b529f0046cf58/a09472a06f0b2530660b529f0046cf58.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-092","title":"ZUKO-092 超名門セックス部に入部したから子作り2 - 上原亜衣","cover":"https://v.hersav.me/images/av/f63b7e4f416981596cd06626c912aa00.jpg","actresses":["上原亜衣","宮崎あや","片山雫","道重咲"],"play_url":"https://v.hersav.me/34723276e7972528e4b0b514eb1d1b73/34723276e7972528e4b0b514eb1d1b73.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"","title":"我和公司的四位前辈一起参加培训旅行，所以我生了孩子","cover":"https://v.hersav.me/images/av/0bf709e9d07bc83f0499f734677115e7.jpg","actresses":["千乃あずみ","卯水咲流","月島ななこ","朝倉ことみ"],"play_url":"https://t33.cdn2020.com/video/m3u8/2021/10/13/35f3294c/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-090","title":"ZUKO-090 突撃潜入！！素人乱交サークル3 - 上原亜衣","cover":"https://v.hersav.me/images/av/23771299ab40d7e7a9c5637d3a8ee35d.jpg","actresses":["上原亜衣","神波多一花","蓮実クレア","道重咲"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/15/e2fda83c/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-089","title":"ZUKO-089 スチュワーデス研修会まるごと全員と中出し乱交 - 土屋慧","cover":"https://v.hersav.me/images/av/3f2b39d070c7ad5f3cca57a04d9d39d7.jpg","actresses":["初美沙希","吉川いと","土屋慧","星野ひびき","柊木なな","武藤あやか","水原さな","美泉咲","羽月希","聖菜アリサ"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/08/70546800/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-088","title":"ZUKO-088 偉大なる悪魔たちを召喚してしまったから子作り - AIKA","cover":"https://v.hersav.me/images/av/2091e2a3df7cff470d203c9dfc4da180.jpg","actresses":["AIKA","一条リオン","松本メイ","阿部乃みく"],"play_url":"https://t33.cdn2020.com/video/m3u8/2020/07/17/4108bed0/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-087","title":"ZUKO-087 うちの妹4人にいたずら子作り - 宇佐美まい","cover":"https://v.hersav.me/images/av/d89f2730f9da7e327d630537d2b1eba1.jpg","actresses":["さとう愛理","宇佐美まい","星空もあ","若月まりあ"],"play_url":"https://t33.cdn2020.com/video/m3u8/2023/08/31/d15893b3/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-086","title":"ZUKO-086 イベント終わりのコスプレイヤーと中出し乱交2 - 南梨央奈","cover":"https://v.hersav.me/images/av/a3119dc4758cbffc13e3728ce14777dd.jpg","actresses":["さとうみつ","佳苗るか","南梨央奈","大森玲菜","真希瀬るな"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/02/7d7b8161/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-085","title":"ZUKO-085 病院まるごと一棟全員と中出し乱交 - ERIKA（モカ、MOKA）","cover":"https://v.hersav.me/images/av/e41c7cbe86658d0d82bb8b8c54271f26.jpg","actresses":["ERIKA","七緒ゆづき","仁美まどか","春永いずみ","松下美雪","桂希ゆに","桜川かなこ","生駒はるな","葉里さやか","逢月はるな"],"play_url":"https://v.hersav.me/2fbe6b39245fa06c3f0419aa7d1716eb/2fbe6b39245fa06c3f0419aa7d1716eb.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-084","title":"ZUKO-084 職場の先輩が全員ガテン系すぎたから子作り - 北川エリカ","cover":"https://v.hersav.me/images/av/a1581f7dc81484a32727347b4abfeb6a.jpg","actresses":["AIKA","北川エリカ","夏目優希","奥菜アンナ"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/06/85ead9f9/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-083","title":"ZUKO-083 彼女のお姉さん達がイヤラしすぎたから子作り - かすみ果穂","cover":"https://v.hersav.me/images/av/00ad464e39b449653083e06da2bffe2b.jpg","actresses":["かすみ果穂","安城アンナ","桜木優希音"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/07/0242aeaa/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-082","title":"ZUKO-082 うちのギャル姉妹4人がアゲアゲすぎたから子作り - ERIKA（モカ、MOKA）","cover":"https://v.hersav.me/images/av/6fe0eb4ea43ed8c8273535907a815142.jpg","actresses":["ERIKA","松嶋葵","美月優芽"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/06/abeec207/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-081","title":"ZUKO-081 女子校の寮まるごと全員と中出し乱交 - 白石あい","cover":"https://v.hersav.me/images/av/a0d1962306965fde5fa14c30e41e011d.jpg","actresses":["みづのみう","山川詩織","川菜ひかる","木坂舞","桜庭伊織","武藤つぐみ","浅見ゆり","白石あい"],"play_url":"https://v.hersav.me/23f0a0af4e2c4e096f54e039e6688958/23f0a0af4e2c4e096f54e039e6688958.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-080","title":"ZUKO-080 我が家のメイド達のご奉仕が丁寧すぎたから子作り - 二宮沙樹","cover":"https://v.hersav.me/images/av/c19d75e27e5d1ccefa804aac6f7c556f.jpg","actresses":["乙葉ななせ","二宮沙樹","夏目優希","相葉りな"],"play_url":"https://v.hersav.me/52c94dada05f7b899fe9ef77804567be/52c94dada05f7b899fe9ef77804567be.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-079","title":"ZUKO-079 OL女子寮丸ごと全員と中出し乱交 - 青山ゆい","cover":"https://v.hersav.me/images/av/d84795a4c84772c37929b8d0ed60c188.jpg","actresses":["伊織しずく","太田まみ","美里麻衣","青山ゆい","音羽レオン"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/15/a6823c09/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-078","title":"ZUKO-078 女えろまんが家達のアシスタントになったから子作り - あべみかこ","cover":"https://v.hersav.me/images/av/bbb2c1b289ab162ce15a0fe04b95d93c.jpg","actresses":["あべみかこ","桜木郁","真野ゆりあ","阿部乃みく"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/20/6fd332e0/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-077","title":"ZUKO-077 女子大の寮まるごと全員と中出し乱交〜春〜 - 真木今日子","cover":"https://v.hersav.me/images/av/462d23c4ed6709d3a580038c4a2510b1.jpg","actresses":["あゆみ翼","原波瑠","彩城ゆりな","御舟みこと","椎名まりな","椿かなり","真木今日子"],"play_url":"https://v.hersav.me/462d23c4ed6709d3a580038c4a2510b1/462d23c4ed6709d3a580038c4a2510b1.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-076","title":"ZUKO-076 姉とその同僚がエロすぎたから子作り - 板垣あずさ","cover":"https://v.hersav.me/images/av/8fab0dc10c9611a28638233f229ee9ef.jpg","actresses":["朝倉ことみ","板垣あずさ","森沢かな","水野朝陽"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/10/5deb315a/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-075","title":"ZUKO-075 女子大の寮まるごと全員と中出し乱交 - 鈴木愛","cover":"https://v.hersav.me/images/av/0d771728f3649028d067a0c9d2766896.jpg","actresses":["南ゆうな","小峰みこ","本山茉莉","桜リカ","美月優芽","芦川芽依"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/20/429e6c4e/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-074","title":"ZUKO-074 超名門セックス部に入部したから子作り - 蓮実クレア","cover":"https://v.hersav.me/images/av/dbc80a2ce46b974a3b065b6b23596862.jpg","actresses":["乙葉ななせ","川村まや","水野朝陽","蓮実クレア"],"play_url":"https://v.hersav.me/dbc80a2ce46b974a3b065b6b23596862/dbc80a2ce46b974a3b065b6b23596862.m3u8","play_from":"whos.tv","count":0,"seed":1},{"code":"ZUKO-073","title":"ZUKO-073 兄貴の娘達がエロく仕込まれてて子作り - 夏海いく","cover":"https://v.hersav.me/images/av/34836b8c9d830cf4bbd0b3da2cbb5b5c.jpg","actresses":["加賀美シュナ","吉井ありさ","夏海いく"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/26/0cb38a06/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-072","title":"ZUKO-072 制服女子校生と中出し乱交〜卒業〜 - あべみかこ","cover":"https://v.hersav.me/images/av/9d6159ce8317c92f66465d98a25fbd65.jpg","actresses":["あべみかこ","太田まみ","渋谷美希","牧瀬愛","真野ゆりあ","青木みゆ"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/26/8dca6bde/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-071","title":"ZUKO-071 ご近所の人妻と中出し乱交2 - 青山菜々","cover":"https://v.hersav.me/images/av/6ec5fd3aab07f8b33bb3196e3140816d.jpg","actresses":["仁美まどか","朝倉ことみ","武井もな","青山菜々"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/19/0674244a/index.m3u8","play_from":"hsck","count":0,"seed":1},{"code":"ZUKO-070","title":"ZUKO-070 同級生4人にモテすぎて困るから子作り - 波多野結衣","cover":"https://v.hersav.me/images/av/d45dcf6224263dd4107629e8460b036a.jpg","actresses":["上原亜衣","佳苗るか","辻井ゆう"],"play_url":"https://t36.cdn2020.com/video/m3u8/2026/09/19/35761629/index.m3u8","play_from":"hsck","count":0,"seed":1}]};
export function applyWatchReport(board, body, at) {
  const b = board && typeof board === 'object' ? board : {};
  b.actresses = b.actresses && typeof b.actresses === 'object' ? b.actresses : {};
  b.works = b.works && typeof b.works === 'object' ? b.works : {};
  const clean = (v, n) => String(v ?? '').trim().slice(0, n);
  const httpUrl = (v) => {
    const u = clean(v, 2000);
    return /^https?:\/\//i.test(u) ? u : '';
  };
  // 播放浏览量（2026-12-21 用户令 app 排行榜按用户播放浏览量排）：
  // kind=play 真出画计播放 count，kind=browse 进详情计浏览
  // browse_count，榜单按两者合计排；旧客户端不带 kind 按播放。
  const browse = body.kind === 'browse';
  const cast = Array.isArray(body.actresses) ? body.actresses.slice(0, 8) : [];
  for (const c of cast) {
    const name = clean(c?.name ?? c, 60);
    if (!name) continue;
    const prev = b.actresses[name] || { name, avatar: '', count: 0, last_at: 0 };
    if (browse) prev.browse_count = (prev.browse_count || 0) + 1;
    else prev.count = (prev.count || 0) + 1;
    prev.last_at = at;
    const avatar = httpUrl(c?.avatar);
    if (avatar) prev.avatar = avatar;
    b.actresses[name] = prev;
  }
  const work = body.work && typeof body.work === 'object' ? body.work : {};
  const code = clean(work.code, 40).toUpperCase();
  const title = clean(work.title, 200);
  const key = code || title;
  if (key) {
    const prev = b.works[key] || { code, title, cover: '', actresses: [],
      play_url: '', play_from: '', headers: {}, count: 0, last_at: 0 };
    if (browse) prev.browse_count = (prev.browse_count || 0) + 1;
    else prev.count = (prev.count || 0) + 1;
    prev.last_at = at;
    if (title) prev.title = title;
    if (code) prev.code = code;
    const cover = httpUrl(work.cover);
    if (cover) prev.cover = cover;
    const names = cast.map((c) => clean(c?.name ?? c, 60)).filter(Boolean);
    if (names.length) prev.actresses = names;
    const playUrl = browse ? '' : httpUrl(work.play_url);
    if (playUrl) {
      prev.play_url = playUrl;
      prev.play_from = clean(work.play_from, 60);
      const headers = {};
      if (work.headers && typeof work.headers === 'object') {
        for (const [k, v] of Object.entries(work.headers).slice(0, 6)) {
          if (/^(referer|user-agent|cookie|origin)$/i.test(k)) {
            headers[k] = clean(v, 500);
          }
        }
      }
      prev.headers = headers;
    }
    b.works[key] = prev;
  }
  for (const field of ['actresses', 'works']) {
    const rows = Object.values(b[field])
      .sort((x, y) => (watchTotal(y) - watchTotal(x)) ||
        (y.last_at - x.last_at));
    if (rows.length > WATCH_BOARD_CAP) {
      b[field] = Object.fromEntries(rows.slice(0, WATCH_BOARD_CAP)
        .map((r) => [field === 'actresses' ? r.name : (r.code || r.title), r]));
    }
  }
  return b;
}
function watchTotal(row) {
  return (row?.count || 0) + (row?.browse_count || 0);
}
export function watchRankView(board, limit = 100) {
  const b = board && typeof board === 'object' ? board : {};
  const sort = (obj) => Object.values(obj || {})
    .sort((x, y) => (watchTotal(y) - watchTotal(x)) ||
      (y.last_at - x.last_at));
  const fill = (real, seed, keyOf) => {
    const seen = new Set(real.map(keyOf));
    return real.concat(seed.filter((r) => !seen.has(keyOf(r))))
      .slice(0, limit);
  };
  return {
    actresses: fill(sort(b.actresses), WATCH_SEED.actresses, (r) => r.name),
    works: fill(sort(b.works), WATCH_SEED.works,
      (r) => r.code || r.title),
  };
}
export function watchRankAppView(board, limit = 1000) {
  const b = board && typeof board === 'object' ? board : {};
  const n = Math.max(1, Math.min(Number(limit) || 1000, 1000));
  const sort = (obj) => Object.values(obj || {})
    .filter((r) => watchTotal(r) > 0)
    .sort((x, y) => (watchTotal(y) - watchTotal(x)) ||
      ((y.last_at || 0) - (x.last_at || 0)))
    .slice(0, n);
  return {
    actresses: sort(b.actresses).map((r) => ({
      name: r.name || '', avatar: r.avatar || '',
      play_count: r.count || 0, browse_count: r.browse_count || 0,
      total: watchTotal(r), last_at: r.last_at || 0,
    })),
    works: sort(b.works).map((r) => ({
      code: r.code || '', title: r.title || '', cover: r.cover || '',
      actresses: Array.isArray(r.actresses) ? r.actresses : [],
      play_count: r.count || 0, browse_count: r.browse_count || 0,
      total: watchTotal(r), last_at: r.last_at || 0,
    })),
  };
}
async function watchBoard(env) {
  try { return JSON.parse(await safeGet(env, 'watch:board') || '{}'); }
  catch (_) { return {}; }
}
async function verifyBoundMember(env, fetchImpl, now, body) {
  if (!validDeviceId(body.device_id)) return { ok: false, reason: 'bad_credential' };
  const payload = await verifyCredential(env, body.credential, body.device_id, now);
  if (!payload) return { ok: false, reason: 'bad_credential' };
  const bound = await boundRecord(env, payload.tg_id);
  if (!bound || !boundHasDevice(bound, body.device_id)) return { ok: false, reason: 'unbound' };
  const member = await checkMember(env, payload.tg_id, fetchImpl, { cachePositive: true });
  if (!member.ok) return { ok: false, reason: 'lookup_failed' };
  if (!member.inGroup) return { ok: false, reason: 'not_member' };
  return { ok: true, tg_id: payload.tg_id };
}
async function watchReportSubmit(env, fetchImpl, now, body) {
  const gate = await verifyBoundMember(env, fetchImpl, now, body);
  if (!gate.ok) return gate;
  const board = applyWatchReport(await watchBoard(env), body, now());
  if (!await safePut(env, 'watch:board', JSON.stringify(board))) {
    return { ok: false, reason: 'quota_exceeded' };
  }
  return { ok: true };
}

async function watchRankSubmit(env, fetchImpl, now, body) {
  const gate = await verifyBoundMember(env, fetchImpl, now, body);
  if (!gate.ok) return gate;
  return { ok: true, ...watchRankAppView(await watchBoard(env), body.limit) };
}

// 女优库只能走 app 下发（2026-12-23 用户令「不想让别人下载，
// 只能走 app」）：库文件搬私有仓（env.DB_REPO，缺省鉴权 KV 私有
// 仓），公开仓只留版本元数据。app 带绑定凭证 POST /api/db-file，
// 服务端验签+绑定对账+查在群三关全过才给：分片/manifest 服务端
// 代理回字节（小文件），整包 actress_db.exe 回私有仓 Release 资产
// 的临时签名直链（GitHub 签名 URL 短时有效，app 立刻下，不经
// 服务端带宽）。没凭证/未绑定/退群一律不给，仓库地址本身下不到。
// 路径白名单钉死，只认库文件形状，防拿服务端令牌读私有仓别的文件。
export function dbFilePathAllowed(path) {
  return path === 'actress_db.exe' ||
    /^actress-remote\/(manifest\.json|roster\.json\.gz|(works|actress)\/[A-Za-z0-9._-]+\.json\.gz)$/
      .test(String(path ?? ''));
}
const DB_FILE_DAILY_CAP = 3000;
const DB_EXE_DAILY_CAP = 30;
async function dbFileResponse(env, fetchImpl, now, body) {
  const path = String(body.path ?? '');
  if (!dbFilePathAllowed(path)) {
    return json({ ok: false, reason: 'bad_path' }, 400);
  }
  const gate = await verifyBoundMember(env, fetchImpl, now, body);
  if (!gate.ok) return json(gate, 403);
  const repo = env.DB_REPO || 'hoyittvggfh45/hongmeng-auth-kv';
  const token = env.DB_GH_TOKEN || env.GH_BUILD_TOKEN;
  if (!token) return json({ ok: false, reason: 'db_unconfigured' }, 503);
  // 日限流防凭证被拿去整库搬空：分片一天 3000 个足够正常查，
  // 整包一天 30 次足够更新重试，超限明示。
  const day = checkinDay(now());
  const rateKey = `db_file:${gate.tg_id}`;
  let rate = { day, files: 0, exe: 0 };
  try {
    const parsed = JSON.parse(await safeGet(env, rateKey) || '{}');
    if (parsed.day === day) rate = { ...rate, ...parsed };
  } catch (_) {}
  const isExe = path === 'actress_db.exe';
  if (rate.files >= DB_FILE_DAILY_CAP ||
      (isExe && rate.exe >= DB_EXE_DAILY_CAP)) {
    return json({ ok: false, reason: 'rate_limited' }, 429);
  }
  const ghHeaders = {
    authorization: `Bearer ${token}`,
    'user-agent': 'hongmeng-db-gate',
    'x-github-api-version': '2022-11-28',
  };
  if (isExe) {
    const relRes = await fetchImpl(
      `https://api.github.com/repos/${repo}/releases/tags/actress-db`,
      { headers: { ...ghHeaders, accept: 'application/vnd.github+json' } });
    if (relRes.status !== 200) {
      return json({ ok: false, reason: 'db_unavailable' }, 502);
    }
    const rel = await relRes.json();
    const asset = (rel.assets || []).find((a) => a.name === 'actress_db.exe');
    if (!asset) return json({ ok: false, reason: 'db_unavailable' }, 502);
    const assetRes = await fetchImpl(asset.url, {
      headers: { ...ghHeaders, accept: 'application/octet-stream' },
      redirect: 'manual',
    });
    const location = assetRes.headers?.get?.('location') || '';
    if (!location) return json({ ok: false, reason: 'db_unavailable' }, 502);
    rate.files += 1; rate.exe += 1;
    await safePut(env, rateKey, JSON.stringify(rate));
    return json({ ok: true, url: location, size: asset.size || 0 });
  }
  const fileRes = await fetchImpl(
    `https://api.github.com/repos/${repo}/contents/${path}`,
    { headers: { ...ghHeaders, accept: 'application/vnd.github.raw' } });
  if (fileRes.status !== 200) {
    return json({ ok: false, reason: 'db_unavailable' }, 502);
  }
  const bytes = await fileRes.arrayBuffer();
  rate.files += 1;
  await safePut(env, rateKey, JSON.stringify(rate));
  return new Response(bytes, {
    headers: {
      'content-type': path.endsWith('.json')
        ? 'application/json; charset=utf-8' : 'application/gzip',
      'cache-control': 'no-store',
    },
  });
}

async function detectLogSubmit(env, fetchImpl, now, body) {
  if (!validDeviceId(body.device_id)) return { ok: false, reason: 'bad_credential' };
  const payload = await verifyCredential(env, body.credential, body.device_id, now);
  if (!payload) return { ok: false, reason: 'bad_credential' };
  const tgId = payload.tg_id;
  const bound = await boundRecord(env, tgId);
  if (!bound || !boundHasDevice(bound, body.device_id)) return { ok: false, reason: 'unbound' };
  const member = await checkMember(env, tgId, fetchImpl, { cachePositive: true });
  if (!member.ok) return { ok: false, reason: 'lookup_failed' };
  if (!member.inGroup) return { ok: false, reason: 'not_member' };
  const log = String(body.log ?? '').slice(0, DETECT_LOG_MAX_CHARS);
  if (!log.trim()) return { ok: false, reason: 'empty' };
  const item = { id: `${now()}-${tgId}`, tg_id: String(tgId),
    summary: String(body.summary ?? '').slice(0, 200), log, at: now() };
  let items = [];
  try { items = JSON.parse(await safeGet(env, 'detect:log') || '{}').items || []; } catch (_) {}
  items.push(item);
  if (!await safePut(env, 'detect:log',
      JSON.stringify({ items: items.slice(-DETECT_LOG_CAP) }))) {
    return { ok: false, reason: 'quota_exceeded' };
  }
  // 私发管理员分片全文（每片 3500 字内）；发不到不影响已落库。
  let sent = 0;
  try {
    const head = `🔎 源检测统一日志（TG ${tgId}）${item.summary}\n`;
    for (let i = 0; i < log.length; i += 3500) {
      await tgApi(env, 'sendMessage', { chat_id: FEEDBACK_ADMIN_ID,
        text: (i === 0 ? head : '') + log.slice(i, i + 3500) }, fetchImpl);
      sent++;
    }
  } catch (_) {}
  return { ok: true, id: item.id, sent };
}
async function detectLogListView(env, { limit = 5, since = 0 } = {}) {
  let items = [];
  try { items = JSON.parse(await safeGet(env, 'detect:log') || '{}').items || []; } catch (_) {}
  const filtered = items.filter((it) => (it.at ?? 0) > (Number(since) || 0));
  const n = Math.max(1, Math.min(Number(limit) || 5, DETECT_LOG_CAP));
  return { ok: true, total: items.length, items: filtered.slice(-n).reverse() };
}

async function scrapeNotify(env, fetchImpl, now, body) {
  if (!validDeviceId(body.device_id)) {
    return { ok: false, reason: 'bad_credential' };
  }
  const payload = await verifyCredential(
    env, body.credential, body.device_id, now);
  if (!payload) return { ok: false, reason: 'bad_credential' };
  const tgId = payload.tg_id;
  // 绑定对账：服务端绑定记录须指向本机，换绑后旧凭证不发。
  const bound = await boundRecord(env, tgId);
  if (!bound || !boundHasDevice(bound, body.device_id)) {
    return { ok: false, reason: 'unbound' };
  }
  const member = await checkMember(env, tgId, fetchImpl,
    { cachePositive: true });
  if (!member.ok) return { ok: false, reason: 'lookup_failed' };
  if (!member.inGroup) return { ok: false, reason: 'not_member' };
  const items = cleanScrapeItems(body.items);
  if (items.length === 0) return { ok: false, reason: 'empty' };
  // 入库通知私发绑定本人（2026-12-14 用户令「私发通知不发群」），
  // 归属按绑定凭证的 tg_id 定，不信壳上报的任何身份字段。
  const chatId = tgId;
  // 日限流：防刷屏/防滥用，超限明示不发。
  const day = checkinDay(now());
  const rateKey = `scrape_notify:${tgId}`;
  let rate = { day, count: 0 };
  try {
    const rawRate = await safeGet(env, rateKey);
    if (rawRate) {
      const parsed = JSON.parse(rawRate);
      if (parsed.day === day) rate = parsed;
    }
  } catch (_) {}
  if (rate.count >= SCRAPE_NOTIFY_DAILY_CAP) {
    return { ok: false, reason: 'rate_limited' };
  }
  const u = member.user || {};
  const displayName = [u.first_name, u.last_name].filter(Boolean).join(' ').trim()
    || (u.username ? '@' + u.username : '') || `ID ${tgId}`;
  const who = `<a href="tg://user?id=${tgId}">${scrapeEsc(displayName)}</a>` +
    (u.username && displayName !== '@' + u.username
      ? ` (@${scrapeEsc(u.username)})` : '');
  const buttons = {
    inline_keyboard: [[
      { text: '🏠 打开面板', url: `https://t.me/${botUsernameOf(env)}` },
    ]],
  };
  // 每部一条带封面；封面拉不到退回纯文字，不丢通知。
  // 日限按条计，超限部分不发（防刷屏），已发数回壳记账。
  const room = Math.max(0, SCRAPE_NOTIFY_DAILY_CAP - rate.count);
  let sentCount = 0;
  for (const it of items.slice(0, room)) {
    const caption = scrapeNotifyCaption(it, who);
    let sent = null;
    if (it.cover) {
      sent = await tgApi(env, 'sendPhoto', {
        chat_id: chatId, photo: it.cover, caption,
        parse_mode: 'HTML', reply_markup: buttons,
      }, fetchImpl).catch(() => null);
      if (!sent?.ok) sent = null;
    }
    if (!sent) {
      sent = await tgApi(env, 'sendMessage', {
        chat_id: chatId, text: caption,
        parse_mode: 'HTML', reply_markup: buttons,
      }, fetchImpl).catch(() => null);
    }
    if (sent?.ok) sentCount += 1;
  }
  const sent = sentCount > 0 ? { ok: true } : null;
  if (!sent?.ok) return { ok: false, reason: 'send_failed' };
  rate.count += sentCount;
  await safePut(env, rateKey, JSON.stringify(rate));
  return { ok: true, count: sentCount };
}

export async function handleRequest(request, env, deps = {}) {
  try {
    return await handleRequestInner(request, env, deps);
  } catch (_) {
    const url = new URL(request.url);
    if (url.pathname === '/bot' || url.pathname === '/bot2') return json({ ok: true });
    if (url.pathname.startsWith('/api/')) {
      return json({ ok: false, reason: 'quota_exceeded' });
    }
    return json({ in_group: false, reason: 'quota_exceeded' });
  }
}

async function handleRequestInner(request, env, deps = {}) {
  const fetchImpl = deps.fetch ?? fetch;
  const now = deps.now ?? (() => Math.floor(Date.now() / 1000));
  const url = new URL(request.url);
  // 后台延时任务通道（签到卡 60 秒自动删）：入口注入 deps.waitUntil
  // 后挂 env 透传到签到主路；没有也不挡功能，靠顺带清队列补删。
  if (deps.waitUntil || deps.delay) {
    env = { ...env, WAIT_UNTIL: deps.waitUntil ?? null,
      BG_DELAY: deps.delay ?? null };
  }

  // 2026-12-13 迁 Vercel：CF 令牌无 DNS 权限改不了 tgauth 解析，
  // CF 版退为反向代理（只转发不写 KV，Workers 请求额度远未满），
  // 面板/注册/存储全在 Vercel；/internal/issue 签名端点不代理。
  if (env.PROXY_TO && url.pathname !== '/internal/issue') {
    const headers = new Headers(request.headers);
    headers.delete('host');
    const body = request.method === 'GET' || request.method === 'HEAD'
      ? undefined
      : await request.text();
    return fetchImpl(`${env.PROXY_TO}${url.pathname}${url.search}`, {
      method: request.method,
      headers,
      body: body || undefined,
    });
  }

  // 签到卡待删队列顺带清（节流 10 秒/isolate）：waitUntil 延时删
  // 被平台回收时，后续任意请求到点补删，卡不长期留在群里。
  await maybeSweepCheckinCardDeletes(env, fetchImpl, now);

  if (request.method === 'GET') {
    if (url.pathname === '/dl/pkg') {
      // 下载链接路已撤销（2026-12-16 用户令：下载链接都被发出
      // 去了还怎么鉴权）：此前发出的全部下载令牌一律失效，
      // 不再验签下发；领取只走机器人注入后私发文件本体。
      return json({ ok: false, reason: 'dl_link_revoked' }, 410);
    }
    if (url.pathname === '/dl/latest') {
      // 2026-12-18 用户令：下载链接只在网页面板点下载时弹窗
      // 给出，公开直链口关闭。旧链接一律跳面板，不再 302 到
      // 安装包地址（不查身份就能下等于链接公开泄露）。
      return new Response(null, {
        status: 302,
        headers: { location: panelUrlOf(env),
          'cache-control': 'no-store' },
      });
    }
    if (url.pathname === '/panel') {
      // 不缓存：旧页面残留曾致自动注册/身份逻辑不生效，用户关掉
      // 重开仍旧版。页面小、打开频次低，每次现拉换确定性。
      return new Response(PANEL_HTML, {
        headers: {
          'content-type': 'text/html; charset=utf-8',
          'cache-control': 'no-store',
        },
      });
    }
    if (url.pathname === '/api/ping') {
      // 顺带救孤儿单+推进吐包队列（60 秒节流在 rescue 里）。
      await pumpBuildQueue(env, fetchImpl, now);
      return json({ ok: true, ts: now() });
    }
    if (url.pathname === '/api/latest') {
      // 壳鉴权页/签到页查新版（未绑定老版本也要能提示更新）：
      // 回最新版摘要，顺带触发发新版群通知（防重复）。
      const release = await latestRelease(env, fetchImpl, now);
      await maybeNotifyRelease(env, fetchImpl, now, release);
      return json({ ok: true, latest: latestSummary(release) });
    }
    return json({ ok: true, service: 'hongmeng-tg-auth' });
  }
  if (request.method === 'OPTIONS') return json({ ok: true });
  if (request.method !== 'POST') return json({ error: 'method' }, 405);

  let body = {};
  try {
    body = await request.json();
  } catch (_) {
    return json({ error: 'bad_json' }, 400);
  }

  // 云构建最后一步拉任务/回执（personal-package.yml）：只认
  // INTERNAL_SECRET。任务含鉴权 payload，只给云构建，不进
  // workflow inputs。发完 build-done 清任务防重放。
  if (url.pathname === '/internal/build-job' ||
      url.pathname === '/internal/build-done' ||
      url.pathname === '/internal/base-register') {
    // 云构建专用密钥 BUILD_INTERNAL_SECRET 与仓库 Secret
    // INTERNAL_SECRET 同值配对；也认既有 INTERNAL_SECRET。
    // 单独配对是不轮换签名代理共用的 INTERNAL_SECRET。
    const presented = request.headers.get('x-internal-secret');
    const okSecret = presented &&
      (presented === env.INTERNAL_SECRET ||
       (env.BUILD_INTERNAL_SECRET &&
        presented === env.BUILD_INTERNAL_SECRET));
    if (!okSecret) {
      return json({ error: 'forbidden' }, 403);
    }
    if (url.pathname === '/internal/base-register') {
      // 构建完加密基础包发预设频道后登记 message_id，领取时
      // 机器人从频道取密文解密注入（频道公开，密文不漏包）。
      const tag = String(body.tag ?? '');
      const apkName = String(body.apk_name ?? '');
      const msgId = Number(body.msg_id);
      const sha256 = String(body.sha256 ?? '');
      if (!/^v[\w.]+$/.test(tag) || !/^[\w.-]+\.apk$/.test(apkName) ||
          !Number.isInteger(msgId) || msgId <= 0 ||
          !/^[0-9a-f]{64}$/.test(sha256)) {
        return json({ error: 'bad_base' }, 400);
      }
      await safePut(env, `basepkg:${tag}:${apkName}`, JSON.stringify({
        msg_id: msgId, sha256, size: Number(body.size) || null,
        registered_at: now(),
      }));
      return json({ ok: true });
    }
    const taskId = String(body.task_id ?? '');
    if (!/^[0-9a-f]{8}$/.test(taskId)) {
      return json({ error: 'bad_task' }, 400);
    }
    if (url.pathname === '/internal/build-done') {
      await safeDelete(env, `buildjob:${taskId}`);
      const actives = (await readBuildActives(env, now))
        .filter((a) => a.task_id !== taskId);
      await writeBuildActives(env, actives);
      // 一单吐完（成败都算）立刻补派排队单，保持并行满格。
      await pumpBuildQueue(env, fetchImpl, now);
      return json({ ok: true });
    }
    const raw = await safeGet(env, `buildjob:${taskId}`);
    if (!raw) return json({ error: 'job_not_found' }, 404);
    const job = JSON.parse(raw);
    if (!(job.exp > now())) {
      await safeDelete(env, `buildjob:${taskId}`);
      return json({ error: 'job_expired' }, 410);
    }
    return json({ ok: true, job });
  }

  // CF 侧内部签名端点（Vercel 版代理调用）：只签名不写 KV。
  // 群成员/绑定判定已在 Vercel 侧做完，这里只认 INTERNAL_SECRET。
  if (url.pathname === '/internal/issue') {
    if (!env.INTERNAL_SECRET ||
        request.headers.get('x-internal-secret') !== env.INTERNAL_SECRET) {
      return json({ error: 'forbidden' }, 403);
    }
    // 防代理环：CF 侧永不再往外代理。
    const localEnv = { ...env, SIGN_PROXY_URL: undefined };
    if (body.kind === 'pkg_sign') {
      if (!body.tg_id) return json({ error: 'bad_request' }, 400);
      return json(await issuePackageTokens(localEnv, body.tg_id, {
        tag: body.ver ?? null,
        apk: { url: body.apk_url ?? null, name: body.apk_name ?? 'hongmeng.apk' },
        device: body.device ?? 'phone', arch: body.arch ?? 'arm64-v8a',
        cert_id: body.cert_id ?? null,
      }, now, fetchImpl));
    }
    if (!validDeviceId(body.device_id) || !body.tg_id) {
      return json({ error: 'bad_request' }, 400);
    }
    return json(await issueUnlock(localEnv, body.device_id, body.tg_id, now, fetchImpl));
  }

  if (url.pathname === '/api/app-checkin') {
    return json(await appCheckin(env, fetchImpl, now, body));
  }
  if (url.pathname === '/api/app-checkin-exchange') {
    return json(await appCheckinExchange(env, fetchImpl, now, body));
  }
  if (url.pathname === '/api/watch-report') {
    return json(await watchReportSubmit(env, fetchImpl, now, body));
  }
  if (url.pathname === '/api/watch-rank') {
    return json(await watchRankSubmit(env, fetchImpl, now, body));
  }
  if (url.pathname === '/api/db-file') {
    return dbFileResponse(env, fetchImpl, now, body);
  }
  if (url.pathname === '/api/detect-log') {
    return json(await detectLogSubmit(env, fetchImpl, now, body));
  }
  if (url.pathname === '/api/detect-log-list' && env.FEEDBACK_ADMIN_TOKEN &&
      request.headers.get('x-feedback-admin-token') ===
        env.FEEDBACK_ADMIN_TOKEN) {
    return json(await detectLogListView(env, body));
  }
  if (url.pathname === '/api/scrape-notify') {
    return json(await scrapeNotify(env, fetchImpl, now, body));
  }
  if (url.pathname === '/api/mp-tasks') {
    return json(await mpTasksForShell(env, fetchImpl, now, body));
  }

  if (url.pathname === '/bind/claim-package') {
    if (!validDeviceId(body.device_id)) return json({ error: 'device_id' }, 400);
    return json(await claimPackage(env, body, now, fetchImpl));
  }

  if (url.pathname === '/bind/claim') {
    if (!validDeviceId(body.device_id)) return json({ error: 'device_id' }, 400);
    const regId = normalizeRegId(body.reg_id);
    if (!/^[A-Z2-9]{10}$/.test(regId)) {
      return json({ in_group: false, reason: 'bad_format' });
    }
    // 激活码重装激活（Windows 密匙口径，2026-12-18 用户
    // 报手动复制卸载前旧ID也不能绑定定根：旧ID绑的是卸载
    // 前旧设备标识，卸载重装/换签名后新装标识已变，旧口径
    // 按 boundDevice 严格相等恒 already_bound，同机也激活
    // 不了）。持码即激活本机并顶掉旧设备记录（一号一设备
    // 不变，旧设备凭证不能再续期），不限重装次数。
    const actRaw = await safeGet(env, `act:${regId}`);
    if (actRaw) {
      let act = null;
      try { act = JSON.parse(actRaw); } catch (_) {}
      if (act?.tg_id) {
        const member = await checkMember(env, act.tg_id, fetchImpl);
        if (!member.ok) return json({ in_group: false, reason: 'lookup_failed' });
        if (!member.inGroup) {
          return json({ in_group: false, reason: 'not_member', tg_id: act.tg_id });
        }
        const wrote = await bindDevice(env, body.device_id, act.tg_id,
          now, body.device_name,
          await deviceSecretHash(body.device_secret), body.app_package);
        if (!wrote) return json({ in_group: false, reason: 'quota_exceeded' });
        await adoptActivationId(env, act.tg_id, body.device_id, regId);
        const unlock = await issueUnlock(env, body.device_id, act.tg_id,
          now, fetchImpl);
        return json(await withCheckin(env,
          { ...unlock, activation_id: regId },
          act.tg_id, now, fetchImpl));
      }
    }
    const raw = await safeGet(env, `reg:${regId}`);
    if (!raw) {
      // 幂等回放：壳超时重试/响应丢失时码已被本机消费，
      // 同设备重复 claim 直接补发凭证，不再报无效（没反应根因）。
      const doneRaw = await safeGet(env, `regdone:${regId}`);
      if (doneRaw) {
        const done = JSON.parse(doneRaw);
        if (done.tg_id) { // 旧ID持码激活本机顶旧记录（同上）
          const member = await checkMember(env, done.tg_id, fetchImpl);
          if (!member.ok) return json({ in_group: false, reason: 'lookup_failed' });
          if (!member.inGroup) {
            return json({ in_group: false, reason: 'not_member', tg_id: done.tg_id });
          }
          const wrote = await bindDevice(env, body.device_id, done.tg_id,
            now, body.device_name,
            await deviceSecretHash(body.device_secret));
          if (!wrote) return json({ in_group: false, reason: 'quota_exceeded' });
          const actId = await adoptActivationId(env, done.tg_id,
            body.device_id, regId);
          return json(await withCheckin(env,
            { ...(await issueUnlock(env, body.device_id, done.tg_id, now, fetchImpl)),
              activation_id: actId },
            done.tg_id, now, fetchImpl));
        }
        return json({ in_group: false, reason: 'used_reg' });
      }
      // 预设 ID 池（频道公开先行通道）：命中即一次性绑设备发凭证。
      const preset = await claimPreset(
        env, body.device_id, regId, body.device_name, now, fetchImpl,
        await deviceSecretHash(body.device_secret));
      if (preset?.ok) {
        const actId = await adoptActivationId(env, preset.tgId,
          body.device_id, regId);
        return json(await withCheckin(env,
          { ...(await issueUnlock(env, body.device_id, preset.tgId, now, fetchImpl)),
            activation_id: actId },
          preset.tgId, now, fetchImpl));
      }
      if (preset?.error) {
        return json({ in_group: false, reason: preset.error, tg_id: preset.tg_id });
      }
      return json({ in_group: false, reason: 'invalid_reg' });
    }
    const rec = JSON.parse(raw);
    if (rec.exp < now()) {
      await env.TG_AUTH.delete(`reg:${regId}`);
      return json({ in_group: false, reason: 'expired_reg' });
    }
    const member = await checkMember(env, rec.tg_id, fetchImpl);
    if (!member.ok) return json({ in_group: false, reason: 'lookup_failed' });
    if (!member.inGroup) {
      // 不消费注册 ID：进群后同一 ID 还能再填（24 小时内）。
      return json({ in_group: false, reason: 'not_member', tg_id: rec.tg_id });
    }
    // 一次性：成功才删，防重放；先落回执再删码，响应丢失可幂等补发。
    await safePut(env, `regdone:${regId}`,
      JSON.stringify({ device_id: body.device_id, tg_id: rec.tg_id }),
      { expirationTtl: REG_KV_TTL_SECONDS });
    const wrote = await bindDevice(env, body.device_id, rec.tg_id, now,
      body.device_name, await deviceSecretHash(body.device_secret),
      body.app_package);
    if (!wrote) {
      // 设备绑定没写进去：码先不删（还能再用）。KV 写满才会走到这，
      // 明示 quota_exceeded（面板提示额度满、明早恢复），不伪装成普通忙。
      return json({ in_group: false, reason: 'quota_exceeded' });
    }
    await safeDelete(env, `reg:${regId}`);
    await safeDelete(env, `regof:${rec.tg_id}`);
    const actId = await adoptActivationId(env, rec.tg_id,
      body.device_id, regId);
    return json(await withCheckin(env,
      { ...(await issueUnlock(env, body.device_id, rec.tg_id, now, fetchImpl)),
        activation_id: actId },
      rec.tg_id, now, fetchImpl));
  }

  if (url.pathname === '/check') {
    if (!validDeviceId(body.device_id)) return json({ error: 'device_id' }, 400);
    const raw = await safeGet(env, `device:${body.device_id}`);
    if (!raw) return json({ in_group: false, reason: 'unbound' });
    const rec = JSON.parse(raw);
    const tg_id = rec.tg_id;
    // 半写/换绑残留对账（12.118）：tg: 一条指向别的设备 = 已换绑，
    // 本机是残留旧记录，删掉回 unbound 不放行；tg: 缺失 = 半写，
    // 按 device: 一条补齐，面板与壳从此对得上不再重复弹窗。
    const tgBound = await boundRecord(env, tg_id);
    if (tgBound && !boundHasDevice(tgBound, body.device_id)) {
      await safeDelete(env, `device:${body.device_id}`);
      return json({ in_group: false, reason: 'unbound' });
    }
    if (!tgBound) {
      await safePut(env, `tg:${tg_id}`, JSON.stringify({
        device_id: body.device_id,
        bound_at: rec.bound_at ?? now(),
        last_seen: now(),
        device_name: cleanDeviceName(body.device_name) || rec.device_name || '',
      }));
    }
    // 设备密钥门：记录带 secret_hash 的必须对上本机密钥，
    // 只知道 device_id（深链泄漏）冒充不了。存量无 hash：
    // 新壳带密钥+有效凭证（过期签名凭证也算持有证明）或刚
    // 绑定 10 分钟内（面板自动绑后壳轮询）才登记，防抢登记；
    // 老壳不带密钥兼容放行、升级后首次 check 自动登记。
    const presentedHash = await deviceSecretHash(body.device_secret);
    if (validSecretHash(rec.secret_hash)) {
      if (!secretHashEqual(rec.secret_hash, presentedHash)) {
        return json({ in_group: false, reason: 'bad_device_secret' });
      }
    } else if (presentedHash) {
      let possession = now() - (rec.bound_at ?? 0) <= 600;
      if (!possession && body.credential) {
        const payload = await verifySignedPayload(
          env, body.credential, now, { allowExpired: true });
        possession = !!payload &&
          payload.device_id === body.device_id &&
          String(payload.tg_id) === String(tg_id);
      }
      if (possession) {
        await safePut(env, `device:${body.device_id}`, JSON.stringify({
          ...rec, secret_hash: presentedHash,
        }));
      }
    }
    // 查群正缓存 30 秒挡重试风暴；退群主路 webhook 删绑定后
    // 本接口先回 unbound，缓存不放行已删绑定。
    const member = await checkMember(env, tg_id, fetchImpl,
      { cachePositive: true });
    if (!member.ok) return json({ in_group: false, reason: 'lookup_failed' });
    if (!member.inGroup) {
      await unbindTg(env, tg_id);
      return json({ in_group: false, reason: 'not_member', tg_id });
    }
    // 最近验证刷新节流（省 KV 写）：12 小时内不落盘，只写面板读的
    // tg 一条；设备名变了才顺带刷新。写失败（额度满）不锁人——
    // 已绑定且在群照常下发凭证，last_seen 旧一点不影响鉴权。
    try {
      const tgRec = await boundRecord(env, tg_id);
      const name = cleanDeviceName(body.device_name) ||
        tgRec?.device_name || rec.device_name || '';
      const lastSeen = tgRec?.last_seen ?? tgRec?.bound_at ?? rec.last_seen ?? 0;
      if (tgRec && (now() - lastSeen >= LAST_SEEN_WRITE_SECONDS ||
          name !== (tgRec.device_name || ''))) {
        const slots = boundDevices(tgRec).map((d) =>
          d.device_id === body.device_id
            ? { ...d, last_seen: now(), device_name: name,
                ...(cleanAppPackage(body.app_package)
                  ? { app_package: cleanAppPackage(body.app_package) } : {}) }
            : d);
        await env.TG_AUTH.put(`tg:${tg_id}`, JSON.stringify({
          ...tgRec,
          device_id: slots[0]?.device_id || body.device_id,
          bound_at: slots[0]?.bound_at ?? rec.bound_at ?? now(),
          last_seen: now(),
          device_name: slots[0]?.device_name || name,
          devices: slots,
        }));
      }
    } catch (_) {}
    // 存量随机 device_id 迁移到稳定设备 ID（2026-12-18
    // 卸载重装不能自动激活定根）：旧绑定已验密钥+在群，
    // 壳带稳定 ID 来就把绑定迁过去并按稳定 ID 发凭证，
    // 下次卸载重装同签名派生同一稳定 ID 自动认回激活。
    if (validDeviceId(body.stable_device_id) &&
        body.stable_device_id !== body.device_id &&
        validSecretHash(body.stable_secret_hash)) {
      // 迁移是同机换标识：先摘旧槽再绑稳定 ID，不占第二槽。
      const migBound = await boundRecord(env, tg_id);
      const kept = boundDevices(migBound).filter(
        (d) => d.device_id !== body.device_id);
      await safeDelete(env, `device:${body.device_id}`);
      if (migBound) {
        await safePut(env, `tg:${tg_id}`, JSON.stringify({
          ...migBound,
          device_id: kept[0]?.device_id || body.stable_device_id,
          devices: kept,
        }));
      }
      const wrote = await bindDevice(env, body.stable_device_id,
        tg_id, now, body.device_name, body.stable_secret_hash,
        body.app_package);
      if (wrote) {
        const migAct = await ensureActivationId(env, tg_id,
          body.stable_device_id);
        return json(await withCheckin(env,
          { ...(await issueUnlock(env, body.stable_device_id,
              tg_id, now, fetchImpl)),
            migrated_device_id: body.stable_device_id,
            ...(migAct ? { activation_id: migAct } : {}) },
          tg_id, now, fetchImpl));
      }
    }
    const actId = rec.activation_id ||
      await ensureActivationId(env, tg_id, body.device_id);
    return json(await withCheckin(env,
      { ...(await issueUnlock(env, body.device_id, tg_id, now, fetchImpl)),
        ...(actId ? { activation_id: actId } : {}) },
      tg_id, now, fetchImpl));
  }

  if (url.pathname === '/api/feedback-list' && env.FEEDBACK_ADMIN_TOKEN &&
      request.headers.get('x-feedback-admin-token') ===
        env.FEEDBACK_ADMIN_TOKEN) {
    // 收集轮只读口：部署侧配 FEEDBACK_ADMIN_TOKEN 后带头拉清单。
    return json(await feedbackListView(env, body));
  }
  if (url.pathname === '/api/panel' || url.pathname === '/api/reg' ||
      url.pathname === '/api/checkin' ||
      url.pathname === '/api/checkin-exchange' ||
      url.pathname === '/api/feedback' ||
      url.pathname === '/api/feedback-list' ||
      url.pathname === '/api/task' || url.pathname === '/api/quiz' ||
      url.pathname === '/api/download-personal' ||
      url.pathname === '/api/mp') {
    // 双机器人验签：面板从哪个机器人打开就按哪个 token 签，
    // 旧/新 token 逐个试，任一验通即认（伪造全路拒）。
    let user = null;
    let userBotToken = null;
    let idReason = 'empty';
    for (const token of botTokensOf(env)) {
      const r = await verifyInitDataDetailed(body.initData, token, now());
      if (r.user) { user = r.user; userBotToken = token; idReason = r.reason; break; }
      idReason = r.reason;
    }
    if (!user) {
      return json({ ok: false, error: 'bad_init_data', reason: idReason }, 403);
    }
    if (url.pathname === '/api/checkin') {
      // 面板签到保活：initData 验签（伪造拒）+ 实时查群，
      // 在群才签；签到完成战绩卡发鸿蒙群（doCheckin 内）。
      const card = await doCheckin(env, fetchImpl, now, user);
      if (card.error) return json({ ok: false, reason: card.error });
      const view = await checkinBoardView(env, user.id);
      return json({ ok: true, checkin: card, board: view.top });
    }
    if (url.pathname === '/api/checkin-exchange') {
      // 面板积分兑换保活天数：initData 验签 + 兑换主路实时
      // 查群，24 积分=1 天，request_id 防重复扣分。
      const r = await doCheckinExchange(env, fetchImpl, now, user, body);
      if (r.error) return json({ ok: false, reason: r.error, ...r });
      const status = await checkinStatus(env, user.id, now);
      return json({ ok: true, exchange: r, checkin: status });
    }
    if (url.pathname === '/api/feedback-list') {
      // 管理员本人面板只读拉清单，非管理员一律拒。
      if (String(user.id) !== FEEDBACK_ADMIN_ID) {
        return json({ ok: false, error: 'not_admin' }, 403);
      }
      return json(await feedbackListView(env, body));
    }
    if (url.pathname === '/api/feedback') {
      // 面板个人中心反馈：initData 验签 + 查在群 + 每天限 5 条。
      const r = await submitFeedback(env, fetchImpl, now, user, {
        text: body.text, version: body.version, source: 'panel',
      });
      if (r.error) return json({ ok: false, reason: r.error });
      return json({ ok: true, left: r.left });
    }
    if (url.pathname === '/api/mp') {
      // 云端自动化观影：initData 验签 + 查在鸿蒙群，免填服务器。
      const member = await checkMember(env, user.id, fetchImpl,
        { cachePositive: true });
      if (!member.ok) return json({ ok: false, reason: 'lookup_failed' });
      if (!member.inGroup) return json({ ok: false, reason: 'not_member' });
      return json(await mpAction(env, fetchImpl, now, user, body));
    }
    if (url.pathname === '/api/task' || url.pathname === '/api/quiz') {
      const r = await panelAction(env, fetchImpl, now, user,
        url.pathname === '/api/quiz'
          ? { ...body, action: 'quiz' } : body);
      if (r.error) return json({ ok: false, reason: r.error });
      return json(r);
    }
    if (url.pathname === '/api/download-personal') {
      // 面板点「下载最新版」才给链接（2026-12-18 用户令：链接
      // 只在网页面板弹窗弹出，机器人不私发）：initData 验签
      // （上方双机器人验签）+ 查在鸿蒙群，两关过才把最新版
      // 官方签名包链接回给面板弹窗；不在群/查不到不给链接。
      // 路径名沿用旧名兼容已打开的面板页，语义已改弹窗给链。
      const member = await checkMember(env, user.id, fetchImpl,
        { cachePositive: true });
      if (!member.ok) return json({ ok: false, reason: 'lookup_failed' });
      if (!member.inGroup) return json({ ok: false, reason: 'not_member' });
      const sentDoc = await sendApkDocument(env, fetchImpl, now, user.id);
      const got = sentDoc.got;
      if (!got) return json({ ok: false, reason: 'no_release' }, 503);
      const notice = installNotice(got.release.tag);
      return json({
        ok: true,
        sent: sentDoc.sent,
        tag: got.release.tag,
        apk: { name: got.asset.name, size: got.asset.size ?? null,
          url: got.asset.url },
        notes: got.release.notes ?? '',
        resign: notice.resign,
        notice: notice.lines,
      });
    }
    if (url.pathname === '/api/reg') {
      // 2026-12-13「一键自动注册」：面板带着本机 device_id 来，直接
      // 绑好就返回，不用发码再回软件粘。失败再退回发码老路。
      if (validDeviceId(body.device_id)) {
        const auto = await autoBindByDevice(env, user.id, body.device_id, now,
          fetchImpl, { rebind: body.rebind === true,
            deviceName: body.device_name,
            secretHash: validSecretHash(body.device_secret_hash) });
        if (auto.ok) {
          return json({ ok: true, bound: true, auto: true, already: !!auto.already });
        }
        if (auto.error !== 'busy' && auto.error !== 'lookup_failed') {
          return json({ ok: false, reason: auto.error });
        }
      }
      const issued = await issueRegId(env, user.id, fetchImpl, now,
        { rebind: body.rebind === true, reuse: body.rebind !== true });
      if (issued.error) return json({ ok: false, reason: issued.error });
      return json({ ok: true, reg_id: issued.regId,
        expires_in: issued.expiresIn, rebound: issued.rebound });
    }
    const [member, resolved, release, checkin, boardView, visits] =
      await Promise.all([
        checkMember(env, user.id, fetchImpl),
        resolveBound(env, user.id, body.device_id),
        latestRelease(env, fetchImpl, now),
        checkinStatus(env, user.id, now),
        checkinBoardView(env, user.id),
        panelVisitStats(env, user.id, now),
      ]);
    // 打开面板顺带查发新版群通知（同一版只发一次）。
    await maybeNotifyRelease(env, fetchImpl, now, release);
    // 点开面板自动注册：自动检测在不在鸿蒙群，在群且未绑定自动
    // 分发注册 ID（不用点注册按钮）；不在群不发码提示进群；
    // 已绑定不发码显设备，换设备仍走按钮二次确认重绑。
    // 2026-12-13：面板若带着本机 device_id 来（软件「一键自动注册」），
    // 直接绑好，连码都不用，壳子轮 /check 就解锁。
    const bound = resolved.bound;
    let autoBind = null;
    // 已绑本机不重复自动绑定；已绑别的设备仍走 autoBind 报
    // already_bound 明示换设备须二次确认，不静默当没事。
    if (validDeviceId(body.device_id) &&
        (!(boundHasDevice(bound, body.device_id) &&
          resolved.source === 'device') ||
         validSecretHash(body.device_secret_hash))) {
      autoBind = await autoBindByDevice(env, user.id, body.device_id, now,
        fetchImpl, { deviceName: body.device_name, member,
          secretHash: validSecretHash(body.device_secret_hash) });
    }
    const nowBound = bound != null || autoBind?.ok === true;
    let autoReg = null;
    if (!nowBound) {
      if (!member.ok) autoReg = { ok: false, reason: 'lookup_failed' };
      else if (!member.inGroup) autoReg = { ok: false, reason: 'not_member' };
      else {
        const issued = await issueRegId(env, user.id, fetchImpl, now,
          { reuse: true, member });
        autoReg = issued.error
          ? { ok: false, reason: issued.error }
          : { ok: true, reg_id: issued.regId, expires_in: issued.expiresIn };
      }
    }
    // 面板全量对齐数据：等级进度/任务/答题/徽章/关注/邀请/探活。
    // 邀请开户奖励先结算（好友进群+开户双方 +50，只奖一次）。
    await maybeAwardInvite(env, fetchImpl, now, user,
      body.invite || '', member, nowBound || autoReg?.ok === true);
    const prof = await profileRecord(env, user.id);
    // 已绑定回激活码+打码手机 UID（2026-12-18 用户令：绑定
    // 设备显示手机 UID 开头结尾中间 *，已绑定鉴权 ID 支持
    // 复制）：旧绑定没激活码的顺手补建一号一码，复制到真实
    // 绑定 ID，不再提示先领取。完整 device_id 不下发。
    const boundDeviceId = bound?.device_id ||
      (autoBind?.ok ? body.device_id : '');
    let boundActivationId = bound?.activation_id || '';
    if (nowBound && boundDeviceId && !boundActivationId) {
      boundActivationId = await ensureActivationId(env, user.id,
        boundDeviceId);
    }
    let ckNow = await checkinStatus(env, user.id, now);
    const stats = {
      points: ckNow.points,
      streak: ckNow.streak,
      total_days: ckNow.total_days,
      fetched: prof.fetched ?? 0,
      reports: prof.reports ?? 0,
      quiz_correct: prof.quiz_correct_total ?? 0,
      invite_count: prof.invite_count ?? 0,
    };
    const badgeRes = await badgesView(env, user, prof, stats);
    // 徽章奖励刚加分：刷新签到状态，面板余额/可兑换天数不滞后。
    if (badgeRes.gained > 0) {
      ckNow = await checkinStatus(env, user.id, now);
      stats.points = ckNow.points;
    }
    const lines = await probeLines(env, fetchImpl, now, release);
    const today = checkinDay(now());
    return json({
      ok: true,
      user: {
        id: user.id,
        first_name: user.first_name ?? '',
        username: user.username ?? '',
        photo_url: user.photo_url ?? '',
      },
      // 个人中心（面板改版）：首次开户/访问计数/今日签到人数，
      // 全是服务端真实计数；拿不到的（TG 注册时间/数据中心/
      // 风控）面板显「—」，不编造。
      profile: {
        first_at: visits.first_at,
        visits_today: visits.today,
        visits_total: visits.total,
        checkins_today: Object.values(await checkinBoard(env))
          .filter((e) => e.day === checkin.day).length,
      },
      channel: {
        known: member.ok,
        in_channel: member.inGroup,
        status: member.status ?? null,
      },
      bound: nowBound,
      bound_source: bound ? resolved.source
        : (autoBind?.ok ? 'auto' : null),
      auto_bound: autoBind?.ok === true,
      bound_this_device: !!body.device_id &&
        (boundHasDevice(bound, body.device_id) || autoBind?.ok === true),
      auto_reason: autoBind && !autoBind.ok ? autoBind.error : null,
      device: bound ? {
        name: bound.device_name || '',
        tail: String(bound.device_id ?? '').slice(-6),
        uid_masked: maskDeviceUid(bound.device_id),
        activation_id: boundActivationId || null,
        bound_at: bound.bound_at ?? null,
        last_seen: bound.last_seen ?? bound.bound_at ?? null,
      } : (autoBind?.ok ? {
        name: '',
        tail: String(body.device_id ?? '').slice(-6),
        uid_masked: maskDeviceUid(body.device_id),
        activation_id: boundActivationId || null,
        bound_at: now(),
        last_seen: now(),
      } : null),
      auto_reg: autoReg,
      checkin: { ...ckNow, rank: boardView.rank },
      board: boardView.top,
      sites: siteHall(env),
      watch_rank: watchRankView(await watchBoard(env)),
      // 站点列表用户令等更新：大厅先留接口/占位，不编站点数据。
      sites_pending: true,
      release: publicReleaseView(release),
      lines,
      level: levelProgress(stats.points),
      tasks: tasksView(prof, today, ckNow.signed_today),
      quiz: quizView(prof, today),
      badges: badgeRes.badges,
      badges_claimed: badgeRes.claimed_count,
      makeup_cards: prof.makeup_cards ?? 0,
      follow: prof.follow ?? [],
      notify_new: !!prof.notify_new,
      invite: {
        code: inviteCodeOf(user.id),
        link: `https://t.me/${botUsernameOf(env)}?start=${inviteCodeOf(user.id)}`,
        count: prof.invite_count ?? 0,
        points: prof.invite_points ?? 0,
      },
      desktop_claimed: !!prof.desktop_claimed,
      theme: prof.theme || 'rose',
      stats: {
        join_days: visits.first_at
          ? Math.max(1, Math.floor((now() - visits.first_at) / 86400) + 1)
          : null,
        fetched: stats.fetched,
        reports: stats.reports,
      },
    });
  }

  if (url.pathname === '/bot' || url.pathname === '/bot2') {
    const isSecond = url.pathname === '/bot2';
    if (isSecond && !env.BOT_TOKEN_2) {
      return json({ error: 'bot2_not_configured' }, 503);
    }
    // webhook 密钥头：setWebhook 时设 secret_token，防伪造更新。
    // 新机器人可用独立 WEBHOOK_SECRET_2，未配则与旧机器人同 secret。
    const hookSecret = isSecond
      ? (env.WEBHOOK_SECRET_2 || env.WEBHOOK_SECRET)
      : env.WEBHOOK_SECRET;
    if (request.headers.get('x-telegram-bot-api-secret-token') !== hookSecret) {
      return json({ error: 'forbidden' }, 403);
    }
    // 回复走收到消息的机器人；存储/绑定/预设池与旧机器人共用。
    const benv = scopedBotEnv(env, isSecond);
    const callback = body.callback_query;
    if (callback?.from?.id && callback?.message?.chat?.id) {
      // 群外点旧按钮一律不回（连 answerCallbackQuery 都不发）；
      // 在群回了话再 answer 停转圈。
      const replied = await handleBotAction(benv, fetchImpl, now,
        String(callback.data ?? 'start'),
        callback.from.id, callback.message.chat.id, callback.from);
      if (replied) {
        await tgApi(benv, 'answerCallbackQuery',
          { callback_query_id: callback.id }, fetchImpl);
      }
      return json({ ok: true });
    }
    // 退群立即失效：chat_member 更新（须 webhook allowed_updates
    // 含 chat_member、机器人为群管理员）或群消息 left_chat_member，
    // 一旦确认退出鸿蒙群立即删绑定，凭证作废不能续期。
    let knownChatId = await groupChatId(benv);
    const cm = body.chat_member;
    if (cm?.chat?.id && cm?.new_chat_member?.user?.id &&
        String(cm.chat.id) === String(knownChatId) &&
        !isInChat(cm.new_chat_member)) {
      await unbindTg(benv, cm.new_chat_member.user.id);
      return json({ ok: true, left: cm.new_chat_member.user.id });
    }
    const leftUser = body.message?.left_chat_member;
    if (leftUser?.id && String(body.message.chat?.id) === String(knownChatId)) {
      await unbindTg(benv, leftUser.id);
      return json({ ok: true, left: leftUser.id });
    }
    // 群里进新人自动发注册邀请（只认鸿蒙群，别群进人不发）：
    // chat_member 由不在群变在群，或群消息带 new_chat_members。
    if (cm?.chat?.id && cm?.new_chat_member?.user?.id &&
        String(cm.chat.id) === String(knownChatId) &&
        isInChat(cm.new_chat_member) && !isInChat(cm.old_chat_member)) {
      await sendWelcomeInvite(benv, fetchImpl, now, cm.chat.id,
        [cm.new_chat_member.user]);
      return json({ ok: true, welcomed: cm.new_chat_member.user.id });
    }
    const newMembers = body.message?.new_chat_members;
    if (Array.isArray(newMembers) && newMembers.length &&
        String(body.message.chat?.id) === String(knownChatId)) {
      await sendWelcomeInvite(benv, fetchImpl, now,
        body.message.chat.id, newMembers);
      return json({ ok: true, welcomed: newMembers.map((u) => u.id) });
    }
    // 自动识别鸿蒙群号：机器人进群（my_chat_member）或群里有消息，
    // 记录 chat_id 存 KV，之后鉴权查该群成员。
    const discovered =
      body.my_chat_member?.chat?.id ??
      (body.message?.chat?.type !== 'private' ? body.message?.chat?.id : null);
    if (discovered && !knownChatId) {
      // 只在未识别时记录：已识别鸿蒙群后，别群消息/机器人被拉进
      // 别群不许把鉴权群号改掉。群号没变不写 KV：此前群里每条
      // 消息都 put 一次 config，是写额度爆掉的主因之一。
      if (String(discovered) !== String(knownChatId)) {
        try {
          await benv.TG_AUTH.put('config:chat_id', String(discovered));
          groupIdCache.set(benv.TG_AUTH,
            { value: String(discovered), at: Date.now() });
        } catch (_) {}
      }
      knownChatId = String(discovered);
      if (body.my_chat_member) return json({ ok: true, discovered });
    }
    const msg = body.message;
    const tgId = msg?.from?.id;
    const chatId = msg?.chat?.id;
    if (!tgId || !chatId) return json({ ok: true });
    const text = typeof msg.text === 'string' ? msg.text.trim() : '';
    const rawCommand = text.split(/\s+/)[0].toLowerCase();
    const command = rawCommand.replace(/@\w+$/, '');
    const commandTarget = (rawCommand.match(/@(\w+)$/) || [])[1] || '';
    // 群内命令（2026-12-14 用户报「机器人在群里呼唤不出来」定根：
    // 此前群消息在入口被整段丢弃、/menu 也不在命令表，群里发
    // /menu@机器人 永远不回）。口径：只认鸿蒙群、只回命令
    // （普通群聊不插话防刷屏）、带 @别的机器人 的命令不抢；
    // 菜单不带个人信息，能在群里发话即在群，不再查成员
    // （匿名管理员/查群抖动也不哑巴）；注册/签到等动作仍走
    // handleBotAction 查在群、个人信息私发本人。别群一律不回
    // （群外不回口径不变）。隐私模式下带 @机器人 的命令与
    // 管理员身份都能收到，部署后群里发 /menu 真验。
    if (msg.chat.type !== 'private') {
      if (!knownChatId || String(chatId) !== String(knownChatId)) {
        return json({ ok: true });
      }
      if (commandTarget &&
          commandTarget !== botUsernameOf(benv).toLowerCase()) {
        return json({ ok: true });
      }
      if (command === '/menu' || command === '/start' ||
          command === '/panel' || text === '菜单') {
        await tgApi(benv, 'sendMessage', {
          chat_id: chatId,
          text: MENU_TEXT,
          reply_markup: groupKeyboard(benv),
        }, fetchImpl);
      } else if (command === '/checkin') {
        await handleBotAction(benv, fetchImpl, now, 'checkin',
          tgId, chatId, msg.from);
      } else if (command === '/reg') {
        await handleBotAction(benv, fetchImpl, now, 'reg',
          tgId, chatId, msg.from);
      } else if (command === '/status') {
        await handleBotAction(benv, fetchImpl, now, 'status',
          tgId, chatId, msg.from);
      } else if (command === '/download') {
        await handleBotAction(benv, fetchImpl, now, 'download',
          tgId, chatId, msg.from);
      } else if (command === '/feedback' || command === '/bug' ||
          text.startsWith('反馈') ||
          /^\/(feedback|bug)(@\w+)?(\s|$)/i.test((msg.caption || '').trim()) ||
          (msg.caption || '').trim().startsWith('反馈')) {
        // 群里反馈：/feedback 说明、「反馈：…」、截图+caption；
        // 只回执收到，内容进清单不回显刷屏；空内容私发提示。
        // 收集落账后删原消息，不留在群里（私聊不删）。
        const caption = typeof msg.caption === 'string'
          ? msg.caption.trim() : '';
        const fbText = ((text || caption)
          .replace(/^\/(feedback|bug)(@\w+)?\s*/i, '')
          .replace(/^反馈[:：\s]*/, '')).trim();
        const photo = Array.isArray(msg.photo) && msg.photo.length
          ? msg.photo[msg.photo.length - 1].file_id : '';
        if (!fbText && !photo) {
          await handleBotAction(benv, fetchImpl, now, 'feedback',
            tgId, chatId, msg.from);
        } else {
          await feedbackReply(benv, fetchImpl, now, msg.from, chatId,
            { text: fbText, photoFileId: photo, source: 'group' },
            { chat_id: chatId, message_id: msg.message_id });
        }
      } else if (command === '/bugs') {
        // 管理员拉反馈清单（只认用户本人，别人发不回清单）。
        if (String(tgId) === FEEDBACK_ADMIN_ID) {
          const n = Number(text.split(/\s+/)[1]) || 20;
          await tgApi(benv, 'sendMessage', {
            chat_id: tgId,
            text: (await feedbackListText(benv, n)).slice(0, 4000),
          }, fetchImpl);
        }
      } else if (['/av', '/rss', '/sync', '/rl'].includes(command) ||
          mpExtractLinks(text).length) {
        await mpBotIntake(benv, fetchImpl, now, msg.from, chatId, text);
      } else if (command === '/help') {
        await tgApi(benv, 'sendMessage', {
          chat_id: chatId,
          text: HELP_TEXT,
          reply_markup: groupKeyboard(benv),
        }, fetchImpl);
      }
      return json({ ok: true });
    }
    // 命令菜单（setMyCommands 清单见 README）：
    // /start 主菜单·要注册ID /panel 打开面板 /mydev 我的设备
    // /status 鉴权状态 /download 软件下载 /help 使用帮助
    // /feedback 反馈问题（@wodepachon_bot 收 bug）/bugs 管理员拉反馈清单
    const photoFileId = Array.isArray(msg.photo) && msg.photo.length
      ? msg.photo[msg.photo.length - 1].file_id : '';
    const caption = typeof msg.caption === 'string' ? msg.caption.trim() : '';
    // 作者登入 TG 发整包给机器人：存 file_id 供机器人自动私发。
    if (msg.document?.file_id &&
        /\.apk$/i.test(msg.document.file_name || '') &&
        ['8670231448','8766992921'].includes(String(tgId))) {
      await safePut(benv, 'apk:file', JSON.stringify({
        file_id: msg.document.file_id,
        file_name: msg.document.file_name,
        size: msg.document.file_size ?? null, at: now(),
      }));
      await tgApi(benv, 'sendMessage', {
        chat_id: chatId,
        text: `安装包已存档 ${msg.document.file_name}，` +
          '以后面板/机器人点下载自动私发此文件。',
      }, fetchImpl);
      return json({ ok: true, apk_stored: msg.document.file_name });
    }
    if (command === '/bugs') {
      if (String(tgId) === FEEDBACK_ADMIN_ID) {
        const n = Number(text.split(/\s+/)[1]) || 20;
        await tgApi(benv, 'sendMessage', {
          chat_id: chatId,
          text: (await feedbackListText(benv, n)).slice(0, 4000),
        }, fetchImpl);
      }
      return json({ ok: true });
    }
    // 底部按键：点按键发回按键文字，精确命中走对应命令同路。
    // 必须排在反馈/pending 之前：反馈 pending 期间点「📅 每日
    // 签到」等按键是操作不是反馈内容，不许被当反馈收走。
    // 群外不回由 handleBotAction 查在群兜底，按键同样静默。
    if (KEYBOARD_ACTIONS[text]) {
      await handleBotAction(benv, fetchImpl, now, KEYBOARD_ACTIONS[text],
        tgId, chatId, msg.from);
      return json({ ok: true });
    }
    if (command === '/feedback' || command === '/bug' ||
        text.startsWith('反馈') || caption.startsWith('反馈')) {
      const fbText = (text.replace(/^\/(feedback|bug)(@\w+)?\s*/i, '')
        .replace(/^反馈[:：\s]*/, '') || caption.replace(/^反馈[:：\s]*/, ''))
        .trim();
      if (!fbText && !photoFileId) {
        await handleBotAction(benv, fetchImpl, now, 'feedback',
          tgId, chatId, msg.from);
      } else {
        await feedbackReply(benv, fetchImpl, now, msg.from, chatId,
          { text: fbText, photoFileId, source: 'bot' });
      }
      return json({ ok: true });
    }
    // 段德收磁力/番号/RSS/同步/重试（115bot 全集）：链接消息
    // 不走注册发码，先建离线任务回执；群外静默由 intake 查群兜底。
    if (['/av', '/rss', '/sync', '/rl'].includes(command) ||
        mpExtractLinks(text).length) {
      await mpBotIntake(benv, fetchImpl, now, msg.from, chatId, text);
      return json({ ok: true });
    }
    // pending 反馈：点了反馈按钮后 10 分钟内下一条私聊（文字/截图）
    // 按反馈收，不走注册发码；命令消息不吞（上面已分流）。
    if (!command.startsWith('/')) {
      const pendRaw = await safeGet(benv, `feedback:pending:${tgId}`);
      let pend = null;
      try { pend = pendRaw ? JSON.parse(pendRaw) : null; } catch (_) {}
      if (pend && pend.exp >= now() && (text || photoFileId)) {
        await safeDelete(benv, `feedback:pending:${tgId}`);
        await feedbackReply(benv, fetchImpl, now, msg.from, chatId,
          { text: text || caption, photoFileId, source: 'bot' });
        return json({ ok: true });
      }
    }
    if (command === '/start') {
      // 软件「一键自动注册」用 https://t.me/bot?startapp=dev_<id> 打开，
      // 这里拿到 payload 就直接给一个带 device 的面板按钮：点一下面板
      // 自动绑定，用户不用复制注册 ID。
      const payloadArg = text.split(/\s+/)[1] || '';
      if (payloadArg === 'panel') {
        // 群里 web_app 按钮 Telegram 不让发，群按钮走 t.me/bot?start=panel
        // 深链进私聊，这里回一个 web_app 按钮：点开面板带 initData 身份。
        // startapp 直达未配 Main Mini App 时不带身份，新号打开就是
        // 「没拿到 TG 身份」，一律不走 startapp。
        // 备选路：同一条私聊直接附注册 ID，面板没身份也能注册，
        // 面板只作展示/下载，不再是注册必经之路。
        // 群外一律不回：不在群/查不到直接静默，连面板按钮都不发。
        const reply = await directRegReply(benv, fetchImpl, now, tgId);
        if (reply.kind === 'not_member' || reply.kind === 'lookup_failed') {
          return json({ ok: true });
        }
        await tgApi(benv, 'sendMessage', {
          chat_id: chatId,
          text: reply.text + '\n\n点下面「打开鸿蒙视界面板」看绑定状态和下载'
            + '（也可以点聊天底部菜单按钮打开）。',
          reply_markup: {
            inline_keyboard: [[{
              text: '打开鸿蒙视界面板',
              web_app: { url: panelUrlOf(benv) },
            }]],
          },
        }, fetchImpl);
        return json({ ok: true });
      }
      if (/^inv_[0-9a-z]+$/.test(payloadArg)) {
        // 邀请深链：先记邀请人，正常注册流程照走；开户后双方 +50
        // 在面板打开时结算（maybeAwardInvite）。
        await maybeAwardInvite(benv, fetchImpl, now, msg.from,
          payloadArg, { ok: false, inGroup: false }, false);
      }
      const autoDevice =
        /^dev_([A-Za-z0-9_-]{16,64})(?:_([0-9a-f]{16}))?$/
          .exec(payloadArg);
      if (autoDevice) {
        const reply = await directRegReply(benv, fetchImpl, now, tgId);
        if (reply.kind === 'not_member' || reply.kind === 'lookup_failed') {
          return json({ ok: true });
        }
        await tgApi(benv, 'sendMessage', {
          chat_id: chatId,
          text: '点下面「打开面板并自动绑定」，新设备就绑好了（在鸿蒙群内即可），'
            + '回软件几秒后自动解锁，不用复制注册 ID。\n'
            + '面板若显没拿到 TG 身份，直接用下面这个注册 ID 回软件填：\n'
            + reply.text,
          reply_markup: {
            inline_keyboard: [[{
              text: '打开面板并自动绑定',
              web_app: { url: `${panelUrlOf(benv)}?startapp=dev_${autoDevice[1]}${autoDevice[2] ? `_${autoDevice[2]}` : ''}` },
            }]],
          },
        }, fetchImpl);
        return json({ ok: true });
      }
      // /start 私聊直接发注册 ID（查鸿蒙群成员），不依赖面板身份；
      // 已绑定显设备+换设备确认，不在群提示进群，额度满明示。
      await handleBotAction(benv, fetchImpl, now, 'reg', tgId, chatId, msg.from);
    } else if (command === '/menu' || text === '菜单') {
      await handleBotAction(benv, fetchImpl, now, 'menu', tgId, chatId, msg.from);
    } else if (command === '/panel' || text === '面板') {
      await handleBotAction(benv, fetchImpl, now, 'panel', tgId, chatId, msg.from);
    } else if (command === '/mydev' || text.includes('设备')) {
      await handleBotAction(benv, fetchImpl, now, 'mydev', tgId, chatId, msg.from);
    } else if (command === '/download' || text.includes('下载')) {
      await handleBotAction(benv, fetchImpl, now, 'download', tgId, chatId, msg.from);
    } else if (command === '/zaka' || text.includes('zaka')) {
      await handleBotAction(benv, fetchImpl, now, 'zaka', tgId, chatId, msg.from);
    } else if (command === '/checkin' || text.includes('签到')) {
      await handleBotAction(benv, fetchImpl, now, 'checkin', tgId, chatId, msg.from);
    } else if (command === '/reg' || text.includes('注册')) {
      await handleBotAction(benv, fetchImpl, now, 'reg', tgId, chatId, msg.from);
    } else if (command === '/status' || text.includes('状态')) {
      await handleBotAction(benv, fetchImpl, now, 'status', tgId, chatId, msg.from);
    } else if (command === '/help' || text.includes('说明') || text.includes('帮助')) {
      await handleBotAction(benv, fetchImpl, now, 'help', tgId, chatId, msg.from);
    } else {
      // 私聊任意消息：查鸿蒙群成员 → 发注册 ID（用户令流程）。
      await handleBotAction(benv, fetchImpl, now, 'reg', tgId, chatId, msg.from);
    }
    return json({ ok: true });
  }

  return json({ error: 'not_found' }, 404);
}

export default {
  fetch(request, env, ctx) {
    return handleRequest(request, env, {
      waitUntil: ctx?.waitUntil ? ctx.waitUntil.bind(ctx) : null,
    });
  },
  // CF cron：云端自动化观影订阅追更（wrangler [triggers]）。
  scheduled(event, env, ctx) {
    const run = mpCron(env).catch(() => null);
    if (ctx?.waitUntil) ctx.waitUntil(run);
    return run;
  },
};

// ---------------------------------------------------------------------------
// Mini App 面板页（鸿蒙视界面板）：订阅中心 / 观看排行 / 软件下载 / 个人中心。
// 版式参考同类机器人面板，名称内容用咱们自己的；签到保活卡
// （等级/连签/签到分/成就/积分榜）照群签到形态自定文案。
// ---------------------------------------------------------------------------

export const PANEL_HTML = `<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>鸿蒙视界 · 鉴权助手</title>
<!-- 身份不依赖此 CDN：initData 先从 location.hash 自解析（见下方脚本），
     telegram.org 被墙/慢时异步加载不堵页面，tg 对象只作 ready/expand/
     openTelegramLink 等 UI 增强，加载成败记进诊断行显因。 -->
<script async src="https://cdn.jsdelivr.net/npm/hls.js@1.5.13/dist/hls.min.js"></script>
<script async src="https://telegram.org/js/telegram-web-app.js"
  onload="window.__tgScript='loaded'" onerror="window.__tgScript='failed'"></script>
<style>
  :root { color-scheme: light; --accent:#c2184f; --accent2:#e56b8c;
    --accent-soft:rgba(216,84,120,.13); --bg:#fdf3f5; --card:#fff;
    --text:#1a1a1a; --hint:#8a7f84; --line:rgba(160,60,90,.10); }
  body[data-theme="green"] { --accent:#1e8e5a; --accent2:#3cb371;
    --accent-soft:rgba(46,160,90,.13); --bg:#f2f8f4; }
  body[data-theme="blue"] { --accent:#1565c0; --accent2:#42a5f5;
    --accent-soft:rgba(21,101,192,.12); --bg:#f0f5fb; }
  body[data-theme="purple"] { --accent:#6a3ec9; --accent2:#9b7ede;
    --accent-soft:rgba(106,62,201,.12); --bg:#f5f1fc; }
  body[data-theme="black"] { --accent:#222; --accent2:#555;
    --accent-soft:rgba(0,0,0,.08); --bg:#f4f4f4; }
  body.dark { --bg:#171114; --card:#241a1f; --text:#f5ecef;
    --hint:#b8a6ad; --line:rgba(255,255,255,.09); color-scheme:dark; }
  * { box-sizing:border-box; }
  body { margin:0; font-family:-apple-system,"PingFang SC","Microsoft YaHei",sans-serif;
    background:var(--bg); color:var(--text); }
  header { padding:16px 16px 2px; display:flex; align-items:center; gap:10px; }
  .brand-dot { width:34px; height:34px; border-radius:50%; flex:0 0 34px;
    background:linear-gradient(135deg,var(--accent2),var(--accent));
    color:#fff; display:flex; align-items:center; justify-content:center;
    font-weight:800; font-size:16px; }
  header .title { font-size:19px; font-weight:800; }
  header .hello { color:var(--hint); font-size:13px; margin-top:2px; }
  .head-tools { margin-left:auto; display:flex; align-items:center; gap:8px; }
  .music { width:40px; height:40px; border-radius:50%; border:0;
    background:var(--card); font-size:18px; box-shadow:0 2px 10px var(--line); }
  .mode-pill { width:74px; height:38px; border-radius:999px; border:0;
    background:linear-gradient(90deg,#2b2135,#8e5a7a,#e8a37c);
    color:#fff; font-size:17px; text-align:right; padding-right:9px; }
  .notice { margin:12px 16px 4px; padding:12px 16px; border-radius:999px;
    background:var(--accent-soft); font-size:14px; font-weight:600;
    overflow:hidden; white-space:nowrap; }
  .notice span { display:inline-block; animation:marquee 18s linear infinite; }
  @keyframes marquee { 0% { transform:translateX(0); }
    100% { transform:translateX(-55%); } }
  main { padding:12px 16px 116px; }
  .card { background:var(--card); border-radius:24px; padding:18px;
    margin-bottom:14px; box-shadow:0 3px 16px var(--line); }
  .card-title { font-size:17px; font-weight:800; display:flex;
    align-items:center; gap:8px; }
  .card-title .right { margin-left:auto; font-size:13px; color:var(--hint);
    background:var(--accent-soft); padding:4px 12px; border-radius:999px;
    font-weight:600; }
  .row { display:flex; justify-content:space-between; align-items:center;
    padding:8px 0; font-size:15px; gap:10px; }
  .row b { font-weight:600; text-align:right; }
  .muted { color:var(--hint); font-size:13px; line-height:1.65; }
  .big { font-size:26px; font-weight:800; letter-spacing:3px;
    text-align:center; padding:10px 0; user-select:all; }
  .btn { display:block; width:100%; padding:14px 0; border:0;
    border-radius:16px; font-size:16px; font-weight:700; text-align:center;
    text-decoration:none; background:var(--accent); color:#fff;
    margin-top:10px; cursor:pointer; }
  .btn.soft { background:var(--accent-soft); color:var(--accent); }
  .btn.ghost { background:transparent; color:var(--accent);
    border:1px solid var(--accent); }
  .btn[disabled] { opacity:.5; }
  .btn.small { width:auto; padding:10px 22px; border-radius:999px;
    font-size:15px; margin-top:0; flex:0 0 auto; }
  .hide { display:none !important; }
  .rank-row { display:flex; align-items:center; gap:12px; padding:10px 0;
    border-bottom:1px solid var(--line); cursor:pointer; }
  .rank-row:last-child { border-bottom:0; }
  .rank-no { font-size:17px; font-weight:800; color:var(--accent);
    min-width:30px; text-align:center; }
  .rank-img { width:52px; height:52px; border-radius:50%; object-fit:cover;
    background:var(--accent-soft); flex:0 0 52px; }
  .rank-img.work { width:84px; height:52px; border-radius:10px; flex-basis:84px; }
  .rank-main { flex:1; min-width:0; }
  .rank-name { font-weight:700; overflow:hidden; text-overflow:ellipsis;
    white-space:nowrap; }
  .rank-count { color:var(--accent); font-weight:800; }
  #watch-player { width:100%; border-radius:14px; background:#000;
    aspect-ratio:16/9; }
  .dot { width:11px; height:11px; border-radius:50%; display:inline-block;
    margin-right:9px; background:#2ea05a; box-shadow:0 0 0 4px rgba(46,160,90,.16); }
  .dot.bad { background:#d83c3c; box-shadow:0 0 0 4px rgba(216,60,60,.14); }
  .line-row { display:flex; align-items:center; padding:11px 0;
    border-bottom:1px dashed var(--line); font-size:16px; }
  .line-row:last-of-type { border-bottom:0; }
  .line-row .ms { margin-left:auto; color:var(--hint); font-size:15px; }
  .line-row .pct { color:var(--accent); font-weight:800; margin-left:16px;
    min-width:58px; text-align:right; }
  .app-row { display:flex; align-items:center; gap:14px; padding:13px 0;
    border-bottom:1px solid var(--line); }
  .app-row:last-child { border-bottom:0; padding-bottom:2px; }
  .app-ic { width:56px; height:56px; border-radius:16px; flex:0 0 56px;
    background:var(--accent-soft); display:flex; align-items:center;
    justify-content:center; font-size:27px; }
  .app-name { font-size:17px; font-weight:800; }
  .tag { font-size:12px; color:var(--hint); background:var(--accent-soft);
    padding:2px 9px; border-radius:999px; margin-left:7px; font-weight:600; }
  .app-desc { color:var(--hint); font-size:13px; margin-top:3px; line-height:1.5; }
  .search { display:flex; align-items:center; gap:10px; background:var(--card);
    border-radius:999px; padding:6px 8px 6px 18px; margin-bottom:12px;
    box-shadow:0 3px 16px var(--line); }
  .search input { flex:1; border:0; outline:0; background:transparent;
    font:inherit; font-size:16px; color:var(--text); min-width:0; }
  .search .count { background:var(--accent-soft); color:var(--accent);
    border-radius:999px; padding:8px 14px; font-weight:800; font-size:14px;
    text-align:center; line-height:1.25; }
  .capsules { display:flex; gap:9px; overflow-x:auto; padding:2px 0 12px;
    scrollbar-width:none; }
  .capsules::-webkit-scrollbar { display:none; }
  .capsule { flex:0 0 auto; border:1px solid var(--line); background:var(--card);
    color:var(--text); border-radius:999px; padding:10px 20px;
    font-size:15px; font-weight:600; cursor:pointer; }
  .capsule.on { color:var(--accent); border-color:var(--accent);
    background:var(--accent-soft); font-weight:800; }
  .hero-grid { display:grid; grid-template-columns:1.35fr 1fr; gap:12px;
    margin-bottom:14px; }
  .hero { border-radius:24px; padding:18px; color:#fff; min-height:168px;
    background:linear-gradient(140deg,#8e44ad,#e56b8c); }
  .hero.hot { background:linear-gradient(140deg,#f39c12,#e74c3c); }
  .hero .h-k { font-size:14px; font-weight:700; opacity:.92; }
  .hero .h-name { font-size:23px; font-weight:800; margin:16px 0 5px; }
  .hero .h-sub { font-size:13px; opacity:.9; }
  .hero .h-btns { display:flex; gap:9px; margin-top:18px; }
  .hero .h-btns button { flex:1; border:0; border-radius:13px;
    padding:11px 0; background:rgba(255,255,255,.28); color:#fff;
    font-size:15px; font-weight:700; cursor:pointer; }
  .dyn-row { display:flex; align-items:center; gap:10px; padding:10px 0;
    border-bottom:1px dashed var(--line); font-size:15px; }
  .dyn-row:last-child { border-bottom:0; }
  .dyn-tag { font-size:12px; font-weight:700; padding:3px 9px;
    border-radius:7px; background:rgba(46,160,90,.15); color:#2ea05a; }
  .dyn-tag.up { background:var(--accent-soft); color:var(--accent); }
  .dyn-tag.off { background:rgba(128,128,128,.15); color:var(--hint); }
  .dyn-row .when { margin-left:auto; color:var(--hint); font-size:13px; }
  .site { padding:12px 0; border-bottom:1px solid var(--line); }
  .site:last-child { border-bottom:0; }
  .site .s-btns { display:flex; gap:9px; margin-top:9px; }
  .site .s-btns button { flex:1; border:0; border-radius:12px;
    padding:10px 0; font-size:15px; font-weight:700; cursor:pointer;
    background:var(--accent-soft); color:var(--accent); }
  .sha { word-break:break-all; font-size:12px; }
  .profile-head { display:flex; align-items:center; gap:14px; }
  .avatar { width:66px; height:66px; border-radius:50%; flex:0 0 66px;
    background:linear-gradient(135deg,var(--accent2),var(--accent));
    color:#fff; display:flex; align-items:center; justify-content:center;
    font-size:28px; font-weight:800; overflow:hidden; }
  .avatar img { width:100%; height:100%; object-fit:cover; }
  .profile-name { font-size:19px; font-weight:800; }
  .profile-id { color:var(--hint); font-size:14px; margin-top:3px; }
  .badge { margin-left:auto; padding:7px 13px; border-radius:999px;
    font-size:13px; font-weight:700; background:rgba(46,160,90,.14);
    color:#2ea05a; white-space:nowrap; }
  .badge.bad { background:rgba(216,60,60,.14); color:#d83c3c; }
  .grid { display:grid; grid-template-columns:1fr 1fr; gap:10px; margin-top:14px; }
  .cell { background:rgba(128,128,128,.06); border-radius:15px; padding:13px; }
  .cell .k { color:var(--hint); font-size:13px; }
  .cell .v { font-size:17px; font-weight:800; margin-top:5px; word-break:break-all; }
  .cell .v.ok { color:#2ea05a; }
  .visits { text-align:center; font-size:15px; padding:16px; }
  .visits b { color:var(--accent); font-size:19px; }
  .level-head { display:flex; align-items:center; gap:13px; }
  .level-icon { width:58px; height:58px; border-radius:50%; flex:0 0 58px;
    background:linear-gradient(135deg,var(--accent2),var(--accent));
    display:flex; align-items:center; justify-content:center; font-size:28px; }
  .level-name { font-size:21px; font-weight:800; }
  .progress { height:11px; border-radius:999px; background:var(--accent-soft);
    margin:15px 0 4px; overflow:hidden; }
  .progress i { display:block; height:100%; border-radius:999px;
    background:linear-gradient(90deg,var(--accent2),var(--accent)); width:0; }
  .stat-grid { display:grid; grid-template-columns:repeat(4,1fr); gap:9px;
    margin-top:14px; }
  .stat { border:1px solid var(--line); border-radius:15px; padding:11px 4px;
    text-align:center; }
  .stat b { font-size:19px; display:block; }
  .stat span { color:var(--hint); font-size:12px; }
  .task-row { display:flex; align-items:center; gap:10px; padding:12px 0;
    border-bottom:1px solid var(--line); }
  .task-row:last-child { border-bottom:0; }
  .task-name { font-size:16px; font-weight:700; }
  .task-sub { color:var(--hint); font-size:13px; margin-top:3px; }
  .task-state { margin-left:auto; flex:0 0 auto; border:0; cursor:pointer;
    background:rgba(243,156,18,.16); color:#d68910; font-weight:700;
    padding:8px 15px; border-radius:999px; font-size:14px; }
  .task-state.done { background:rgba(46,160,90,.15); color:#2ea05a; }
  .quiz-q { font-size:15px; font-weight:600; margin:15px 0 9px; line-height:1.55; }
  .quiz-opts { display:flex; gap:8px; flex-wrap:wrap; }
  .quiz-opts button { border:1px solid var(--line); background:var(--card);
    color:var(--text); border-radius:999px; padding:10px 17px;
    font-size:15px; cursor:pointer; }
  .quiz-opts button.pick { border-color:var(--accent); color:var(--accent);
    background:var(--accent-soft); font-weight:800; }
  .quiz-opts button.right { border-color:#2ea05a; color:#2ea05a;
    background:rgba(46,160,90,.13); font-weight:800; }
  .quiz-opts button.wrong { border-color:#d83c3c; color:#d83c3c;
    background:rgba(216,60,60,.1); }
  .two-btns { display:grid; grid-template-columns:1fr 1fr; gap:11px; }
  .two-btns .btn { margin-top:0; }
  .badge-grid { display:grid; grid-template-columns:1fr 1fr; gap:16px 12px;
    margin-top:15px; }
  .badge-item .b-name { font-size:16px; font-weight:800; }
  .badge-item .b-desc, .badge-item .b-prog { color:var(--hint);
    font-size:13px; margin-top:3px; line-height:1.5; }
  .badge-item.off { opacity:.48; }
  .theme-dots { display:flex; align-items:center; gap:13px; padding:4px 2px 14px; }
  .theme-dots button { width:38px; height:38px; border-radius:50%;
    border:3px solid transparent; cursor:pointer; padding:0; }
  .theme-dots button.on { border-color:var(--text); }
  .pet { border-radius:24px; padding:16px; min-height:118px; color:#fff;
    background:linear-gradient(180deg,#8ec9e8,#cfeaf7); position:relative;
    overflow:hidden; }
  .pet .pet-tag { background:rgba(0,0,0,.28); padding:5px 13px;
    border-radius:999px; font-size:13px; font-weight:700; }
  .pet .sun { position:absolute; right:26px; top:16px; width:44px; height:44px;
    border-radius:50%; background:#ffd94d; }
  .pet .cat { position:absolute; left:50%; bottom:8px; transform:translateX(-50%);
    font-size:46px; }
  textarea, .text-in { width:100%; box-sizing:border-box; border-radius:13px;
    padding:11px; border:1px solid var(--line); font:inherit;
    background:var(--card); color:var(--text); }
  .modal { position:fixed; inset:0; background:rgba(0,0,0,.45); z-index:50;
    display:flex; align-items:center; justify-content:center; padding:22px; }
  .modal-box { background:var(--card); border-radius:24px; padding:24px;
    max-width:430px; width:100%; }
  .modal-box h3 { margin:0 0 13px; font-size:20px; }
  .modal-box .warn { color:#d83c3c; font-weight:700; line-height:1.75;
    font-size:16px; }
  nav.tabs { position:fixed; left:12px; right:12px;
    bottom:calc(10px + env(safe-area-inset-bottom)); display:flex; gap:4px;
    padding:8px; border-radius:999px; z-index:40;
    background:linear-gradient(90deg,var(--accent-soft),var(--card),var(--accent-soft));
    box-shadow:0 8px 28px rgba(160,60,90,.25); }
  nav.tabs button { flex:1; padding:9px 0 7px; border:0; border-radius:999px;
    background:transparent; color:var(--text); font-size:12px; line-height:1.35;
    cursor:pointer; }
  nav.tabs button .ic { display:block; font-size:19px; }
  nav.tabs button.on { background:var(--card); font-weight:800;
    color:var(--accent); box-shadow:0 3px 14px var(--line); }
</style>
</head>
<body data-theme="rose">
<header>
  <div class="brand-dot">鸿</div>
  <div>
    <div class="title">鸿蒙视界</div>
    <div class="hello" id="hello">你好，欢迎使用鸿蒙视界鉴权中心</div>
  </div>
  <div class="head-tools">
    <button class="music" onclick="show('me')" title="个人中心">🎵</button>
    <button class="mode-pill" id="mode-btn" onclick="toggleDark()">☀️</button>
  </div>
</header>
<div class="notice">📣 <span>欢迎使用鸿蒙视界鉴权中心！在鸿蒙群内即可注册 · 每天签到保活 · 老版本装最新版面板手动复制 ID 绑定 · 祝您观影愉快！</span></div>
<main>
  <section id="page-bind">
    <div class="card">
      <div class="card-title">🔗 接口状态<span class="right" id="lines-at">检测中…</span></div>
      <div id="lines-list"><div class="muted" style="padding:10px 0">探活中…</div></div>
      <div class="muted">右侧为近 24 小时可用率，每 5 分钟自动探活。</div>
    </div>
    <div class="card">
      <div class="card-title">🚀 线路测速</div>
      <div class="muted" style="margin:7px 0 4px">测一下当前网络到各线路的延迟，注册/签到慢时先看这里。</div>
      <div id="speed-list"></div>
      <button class="btn soft" id="speed-btn" onclick="speedTest()">开始测速</button>
    </div>
    <div class="card">
      <div class="card-title">🎬 推荐软件<span class="right">推广</span></div>
      <div class="app-row">
        <div class="app-ic">📺</div>
        <div style="flex:1;min-width:0">
          <div class="app-name">鸿蒙视界<span class="tag">安卓</span></div>
          <div class="app-desc">影视 · 短剧 · 直播 · 演员库，点击下载最新版</div>
        </div>
        <button class="btn small" onclick="show('dl')">获取</button>
      </div>
      <div class="app-row">
        <div class="app-ic">🧩</div>
        <div style="flex:1;min-width:0">
          <div class="app-name">插件市场<span class="tag">软件内</span></div>
          <div class="app-desc">站点合集与插件在软件「我的」里一键安装</div>
        </div>
        <button class="btn small" onclick="show('sites')">打开</button>
      </div>
    </div>
    <div class="card">
      <div class="card-title">👑 皇帝频道</div>
      <div class="app-row">
        <div class="app-ic">📢</div>
        <div style="flex:1;min-width:0">
          <div class="app-name">皇帝频道<span class="tag">频道</span></div>
          <div class="app-desc">皇帝频道 · 写源成品推送，新源成品第一时间发频道</div>
        </div>
        <a class="btn small" href="https://t.me/+Id3ju1lRw14xMDA1"
          onclick="return openTgLink(this.href)">打开</a>
      </div>
    </div>
    <div class="card">
      <div class="card-title">🎁 zaka 每日补给</div>
      <div class="app-row">
        <div class="app-ic">🎁</div>
        <div style="flex:1;min-width:0">
          <div class="app-name">领取zaka每日补给<span class="tag">每天</span></div>
          <div class="app-desc">点开 zaka 聊天，输入框已预填 /checkin，点发送领取每日补给</div>
        </div>
        <a class="btn small" href="https://t.me/zakadeep_bot?start=ref_gyDBe5Cq&amp;text=%2Fcheckin"
          onclick="return openTgLink(this.href)">领取</a>
      </div>
    </div>
    <div class="card">
      <div class="row"><span>鸿蒙群状态</span><b id="u-channel">-</b></div>
      <div class="row"><span>鉴权状态</span><b id="u-bound">-</b></div>
      <div class="row hide" id="dev-row"><span>绑定设备</span><b id="u-device">-</b></div>
      <div class="row hide" id="bound-row"><span>绑定时间</span><b id="u-bound-at">-</b></div>
      <div class="row hide" id="seen-row"><span>最近验证</span><b id="u-last-seen">-</b></div>
    </div>
    <div class="card" id="reg-card">
      <div class="muted" id="reg-hint">打开面板自动检测在不在鸿蒙群，
        在群自动发注册 ID（一次性，24 小时有效），不用点注册。</div>
      <div class="big" id="reg-id">自动检测中…</div>
      <button class="btn hide" id="claim-btn" onclick="claimReg(false)">重新领取</button>
      <button class="btn ghost hide" id="rebind-btn" onclick="confirmRebind()">换设备重新绑定</button>
      <button class="btn ghost" onclick="copyReg()">复制注册 ID</button>
      <a class="btn hide" id="bot-btn" href="https://t.me/minsaav_bot?start=panel"
        onclick="return openTgLink(this.href)">私聊机器人直接拿注册 ID</a>
      <a class="btn ghost" href="https://t.me/+KcwQEM-7SqA0M2Rl"
        onclick="return openTgLink(this.href)">进鸿蒙群</a>
      <div class="muted" id="id-diag" style="margin-top:10px"></div>
    </div>
    <div class="card muted">
      绑定说明：1 在鸿蒙群内即可，无需关注频道；2 打开本面板自动检测发注册 ID，
      面板没身份就私聊机器人发 /start 直接拿注册 ID；3 回软件填注册 ID 验证。之后启动自动查在鸿蒙群，退鸿蒙群锁死。
      每天记得在「个人中心」签到保活，没签到软件会提示去群里签到。
    </div>
  </section>
  <section id="page-sites" class="hide">
    <div class="search">
      <span>🔍</span>
      <input id="site-q" placeholder="搜索女优 / 番号 / 作品…" oninput="renderSites()">
      <div class="count" id="site-count">—<br>榜</div>
    </div>
    <div class="muted" id="hall-state" style="margin-bottom:9px">按用户观看次数排行，点作品在面板里直接播放。</div>
    <div class="capsules" id="site-caps"></div>
    <div class="card hide" id="watch-player-card">
      <div class="card-title">▶ <span id="watch-player-title">播放</span></div>
      <video id="watch-player" controls playsinline></video>
      <div class="muted" id="watch-player-state" style="margin-top:6px"></div>
      <button class="btn soft" onclick="closeWatchPlayer()">关闭播放器</button>
    </div>
    <div class="card" id="site-list"><div class="muted">读取中…</div></div>
  </section>
  <section id="page-mp" class="hide">
    <div class="card">
      <div class="card-title">👩 演员库</div>
      <div class="muted">演员库女优与作品全部显示，点作品在面板里直接播放。</div>
      <div id="mp-library"><div class="muted">读取中…</div></div>
    </div>
    <div class="card">
      <div class="card-title">🎬 自动化观影</div>
      <div class="muted">云端版：搜索、订阅、任务都在服务器，免填地址。下载落你已登录的网盘离线，刮削在软件里自动入库并通知到群里。</div>
      <div class="search" style="margin-top:10px">
        <span>🔍</span>
        <input id="mp-q" placeholder="搜片名或番号…">
      </div>
      <div class="two-btns" style="margin-top:10px">
        <button class="btn" onclick="mpSearch()">搜索资源</button>
        <button class="btn soft" onclick="mpSubscribe()">订阅追更</button>
      </div>
      <div class="muted" id="mp-state" style="margin-top:8px">读取中…</div>
      <div id="mp-results"></div>
    </div>
    <div class="card">
      <div class="card-title">🧲 贴磁力建离线任务</div>
      <textarea id="mp-link" rows="2" placeholder="粘贴磁力 / ED2K / 迅雷链接"></textarea>
      <select id="mp-pan" class="text-in" style="margin-top:9px">
        <option value="auto">自动选已登录网盘</option>
        <option value="115">115 网盘离线</option>
        <option value="pikpak">PikPak 离线</option>
      </select>
      <button class="btn" onclick="mpAddTask()">建任务，打开软件自动离线</button>
    </div>
    <div class="card">
      <div class="card-title">📌 我的订阅<span class="right"><button class="btn small" onclick="mpCheck()">立即查新</button></span></div>
      <div id="mp-subs"><div class="muted">读取中…</div></div>
    </div>
    <div class="card">
      <div class="card-title">📡 RSS 订阅</div>
      <input id="mp-rss" class="text-in" placeholder="RSS 订阅链接，自动抓磁力建任务">
      <button class="btn" onclick="mpAddRss()">订阅 RSS</button>
      <div id="mp-rss-list" style="margin-top:8px"></div>
    </div>
    <div class="card">
      <div class="card-title">🔄 目录同步</div>
      <div class="muted">重扫网盘刮削生成 STRM 入库（不删文件）。发磁力给段德、/av 番号、/rss、/sync、/rl 也能用。</div>
      <button class="btn" onclick="mpSync()">立即同步</button>
    </div>
    <div class="card">
      <div class="card-title">📥 离线任务<span class="right"><button class="btn small" onclick="mpRetryAll()">失败全重试</button></span></div>
      <div id="mp-tasks"><div class="muted">读取中…</div></div>
    </div>
  </section>
  <section id="page-dl" class="hide">
    <div class="card">
      <div class="card-title">🎬 推荐播放器<span class="right">推广</span></div>
      <div class="app-row">
        <div class="app-ic">📺</div>
        <div style="flex:1;min-width:0">
          <div class="app-name">鸿蒙视界<span class="tag">安卓</span></div>
          <div class="app-desc" id="dl-apk-desc">点「下载最新版」弹窗里直接下载，149 直接覆盖不用卸载，鉴权手动复制 ID 绑定</div>
        </div>
        <button class="btn small" id="dl-btn" onclick="downloadPersonal()">下载最新版</button>
      </div>
      <div class="app-row">
        <div class="app-ic">🌐</div>
        <div style="flex:1;min-width:0">
          <div class="app-name">网页版<span class="tag">通用</span></div>
          <div class="app-desc">在浏览器打开面板</div>
        </div>
        <button class="btn small" onclick="openWebPanel()">打开</button>
      </div>
      <div class="app-row">
        <div class="app-ic">🏛</div>
        <div style="flex:1;min-width:0">
          <div class="app-name">站点一览<span class="tag">通用</span></div>
          <div class="app-desc">查站 · 报障</div>
        </div>
        <button class="btn small" onclick="show('sites')">打开</button>
      </div>
      <div class="app-row">
        <div class="app-ic">🧩</div>
        <div style="flex:1;min-width:0">
          <div class="app-name">模块下载<span class="tag">通用</span></div>
          <div class="app-desc">Python / QuickJS / Node.js 片源、OCR、磁力点播等模块已内置，
            插件在软件市场内安装</div>
        </div>
        <button class="btn small" onclick="show('sites')">打开</button>
      </div>
    </div>
    <div class="card">
      <div class="row"><span>最新版本</span><b id="dl-tag">读取中…</b></div>
      <div class="row"><span>发布时间</span><b id="dl-date">-</b></div>
      <div class="row"><span>安装包</span><b id="dl-apk">-</b></div>
      <div class="muted" id="dl-notes" style="white-space:pre-line"></div>
      <div class="muted sha" id="dl-sha"></div>
      <div class="muted" style="margin-top:10px">
        每版发布这里自动变最新版，群里只通知有新版不发包不带链接；
        下载链接只在本面板点「下载最新版」时弹窗给出。
        老版本鉴权进不去的装最新版，打开面板手动复制 ID 回软件粘贴绑定。
      </div>
    </div>
  </section>
  <section id="page-me" class="hide">
    <div class="card">
      <div class="profile-head">
        <div class="avatar" id="p-avatar">鸿</div>
        <div>
          <div class="profile-name" id="u-name">读取中…</div>
          <div class="profile-id">TG ID <span id="u-id">-</span></div>
        </div>
        <div class="badge" id="p-badge">检测中</div>
      </div>
      <div class="grid">
        <div class="cell"><div class="k">💬 交流群</div><div class="v" id="g-group">-</div></div>
        <div class="cell"><div class="k">🛡 鉴权状态</div><div class="v" id="g-auth">-</div></div>
        <div class="cell"><div class="k">⚙ 系统状态</div><div class="v" id="g-sys">-</div></div>
        <div class="cell"><div class="k">📅 今日签到</div><div class="v" id="g-checkin">-</div></div>
        <div class="cell"><div class="k">👥 今日签到人数</div><div class="v" id="g-today-checkins">—</div></div>
        <div class="cell"><div class="k">🌐 活跃节点并发</div><div class="v">—</div></div>
        <div class="cell"><div class="k">🔑 本系统首次开户</div><div class="v" id="g-first">—</div></div>
        <div class="cell"><div class="k">🗓 TG 账号注册</div><div class="v">—</div></div>
        <div class="cell"><div class="k">🗄 数据中心</div><div class="v">—</div></div>
        <div class="cell"><div class="k">⚠ 风控风险</div><div class="v">—</div></div>
      </div>
    </div>
    <div class="card visits" id="visits-bar">今日已有 <b>—</b> 人访问面板 · 累计 <b>—</b> 人</div>
    <div class="card">
      <div class="level-head">
        <div class="level-icon" id="lv-icon">🌱</div>
        <div>
          <div class="level-name" id="lv-name">等级 · 积分读取中…</div>
          <div class="muted" id="lv-sub">签到攒积分升级上榜</div>
        </div>
      </div>
      <div class="progress"><i id="lv-bar"></i></div>
      <div class="stat-grid">
        <div class="stat"><b id="st-join">—</b><span>加入天数</span></div>
        <div class="stat"><b id="st-days">—</b><span>累计签到</span></div>
        <div class="stat"><b id="st-report">—</b><span>报障贡献</span></div>
      </div>
    </div>
    <div class="card">
      <div class="card-title">🎯 今日任务<span class="right">全完成额外 +20</span></div>
      <div id="task-list" style="margin-top:4px"><div class="muted">读取中…</div></div>
      <div class="quiz-q" style="font-weight:800">🧠 每日答题（答对每题 +5 分）</div>
      <div id="quiz-box"><div class="muted">读取中…</div></div>
      <button class="btn soft" id="quiz-btn" onclick="submitQuiz()">提交答题</button>
      <div class="muted" id="quiz-hint" style="margin-top:8px"></div>
    </div>
    <div class="card">
      <div class="two-btns">
        <button class="btn soft" onclick="panelAct('buy_makeup')">买补签卡（100 积分）</button>
        <button class="btn soft" id="makeup-use" onclick="panelAct('use_makeup')">使用补签卡</button>
      </div>
      <div class="muted" id="makeup-hint" style="margin-top:9px">补签卡：漏签一天可用一张补上，连签不断。</div>
    </div>
    <div class="card">
      <div class="card-title">🎖 成就徽章墙<span class="right" id="badge-count">—</span></div>
      <div class="badge-grid" id="badge-grid"><div class="muted">读取中…</div></div>
      <div class="muted" style="margin-top:13px">每枚徽章达成奖励 +20 积分，打开个人中心自动结算。</div>
    </div>
    <div class="card">
      <div class="card-title">⭐ 我的关注</div>
      <div class="muted" id="follow-list" style="margin:8px 0">还没关注站点，去观看排行点 ☆ 关注，状态变化会私聊提醒你。</div>
      <div class="app-row" style="border:0;padding-bottom:0">
        <div style="flex:1;min-width:0">
          <div class="app-name" style="font-size:16px">🆕 新站上架提醒</div>
          <div class="app-desc">有新站加入时私聊通知</div>
        </div>
        <button class="btn small soft" id="notify-btn" onclick="toggleNotify()">开启</button>
      </div>
    </div>
    <div class="card">
      <div class="card-title">🎁 邀请好友</div>
      <div class="muted" id="invite-desc" style="margin:8px 0">
        好友通过你的链接进鸿蒙群并开户成功，双方各得 50 积分。</div>
      <button class="btn" onclick="copyInvite()">复制邀请链接</button>
    </div>
    <div class="card">
      <div class="card-title">📌 添加到桌面</div>
      <div class="muted" style="margin:8px 0">
        🍎 iOS：用 Safari 打开机器人面板链接 → 点分享 → 添加到主屏幕。<br>
        🤖 安卓：在 Telegram 里长按机器人 → 添加快捷方式到桌面。</div>
      <button class="btn" id="desktop-btn" onclick="panelAct('desktop')">我已添加，领取 +20 积分</button>
    </div>
    <div class="theme-dots" id="theme-dots">
      <button data-theme="rose" style="background:#c2184f" onclick="setTheme('rose')"></button>
      <button data-theme="green" style="background:#1e8e5a" onclick="setTheme('green')"></button>
      <button data-theme="blue" style="background:#1565c0" onclick="setTheme('blue')"></button>
      <button data-theme="purple" style="background:#6a3ec9" onclick="setTheme('purple')"></button>
      <button data-theme="black" style="background:#222" onclick="setTheme('black')"></button>
      <span class="muted" id="theme-name">玫瑰瓷</span>
    </div>
    <div class="pet" style="margin-bottom:14px">
      <span class="pet-tag">🐱 鸿蒙小猫 · 晒太阳</span>
      <div class="sun"></div><div class="cat">🐱</div>
    </div>
    <div class="card" id="checkin-card">
      <div class="row"><span>📅 每日签到保活</span><b id="ck-state">读取中…</b></div>
      <div class="row"><span>🏅 等级</span><b id="ck-level">-</b></div>
      <div class="row"><span>🔥 连续签到</span><b id="ck-streak">-</b></div>
      <div class="row"><span>⭐ 签到积分</span><b id="ck-points">-</b></div>
      <div class="row"><span>🪙 可兑换积分</span><b id="ck-balance">-</b></div>
      <div class="row"><span>🛡 保活到期</span><b id="ck-keepalive">-</b></div>
      <div class="row"><span>📆 累计签到</span><b id="ck-total">-</b></div>
      <div class="row"><span>🏆 积分榜</span><b id="ck-rank">-</b></div>
      <button class="btn" id="checkin-btn" onclick="doCheckin()">今日签到</button>
      <div class="muted" style="margin-top:10px">
        积分兑换保活天数：24 积分 = 1 天，兑换后保活期内不用
        每天签到也能进软件，到期顺延。当前积分可兑换
        <b id="ck-maxdays">0</b> 天。
      </div>
      <div style="display:flex;gap:8px;margin-top:8px">
        <button class="btn" id="ck-ex-1" onclick="doExchange(1)">兑 1 天 · 24 分</button>
        <button class="btn" id="ck-ex-7" onclick="doExchange(7)">兑 7 天 · 168 分</button>
        <button class="btn" id="ck-ex-30" onclick="doExchange(30)">兑 30 天 · 720 分</button>
      </div>
      <div class="muted" id="ck-hint" style="margin-top:8px">
        每天签到保活鉴权 ID：没签到软件会提示去鸿蒙群签到，
        签完才能进界面；签到完成战绩卡发到鸿蒙群显示，60 秒自动消失。
      </div>
      <div id="ck-board" style="margin-top:10px"></div>
    </div>
    <div class="card" id="feedback-card">
      <div class="row"><span>🐞 反馈问题</span><b id="fb-state">@wodepachon_bot 收 bug</b></div>
      <div class="muted" style="margin:6px 0">
        软件有问题写在这里（带版本号更好定位），或私聊机器人发
        /feedback 加截图。反馈进 bug 清单排队改善，每天最多 5 条。
      </div>
      <textarea id="fb-text" rows="3" maxlength="2000"
        placeholder="例如：直播页黄按钮字体看不见，12.122"></textarea>
      <input id="fb-version" class="text-in" maxlength="32"
        placeholder="软件版本号（选填，如 12.122）" style="margin-top:8px">
      <button class="btn" id="feedback-btn" onclick="doFeedback()">提交反馈</button>
    </div>
  </section>
</main>
<div class="modal hide" id="declare-modal">
  <div class="modal-box">
    <h3>⚠ 重要声明</h3>
    <div class="warn">本观看排行仅供学习交流使用。
      请遵守当地法律法规，使用产生的任何后果由使用者自行承担，
      与本项目无关。</div>
    <button class="btn" onclick="ackDeclare()">我已了解，继续</button>
    <button class="btn soft" onclick="exitDeclare()">退出</button>
  </div>
</div>
<div class="modal hide" id="dl-modal">
  <div class="modal-box">
    <h3 id="dl-modal-title">下载最新版</h3>
    <div id="dl-modal-body" style="line-height:1.75;white-space:pre-line;word-break:break-all;overflow-wrap:anywhere;user-select:text;-webkit-user-select:text"></div>
    <button class="btn soft" id="dl-modal-copy" onclick="copyDownloadLink()">复制完整下载链接</button>
    <button class="btn" id="dl-modal-go" onclick="goDownload()">下载安装包</button>
    <button class="btn soft" onclick="closeDownloadModal()">关闭</button>
  </div>
</div>
<nav class="tabs">
  <button id="tab-bind" class="on" onclick="show('bind')"><span class="ic">📺</span>订阅中心</button>
  <button id="tab-sites" onclick="show('sites')"><span class="ic">🏆</span>观看排行</button>
  <button id="tab-mp" onclick="show('mp')"><span class="ic">🎬</span>自动化观影</button>
  <button id="tab-dl" onclick="show('dl')"><span class="ic">📦</span>软件下载</button>
  <button id="tab-me" onclick="show('me')"><span class="ic">👤</span>个人中心</button>
</nav>
<script>
  // 页签切换独立小脚本先行：主脚本万一报错/被慢网络拖住，底部
  // 四页签照样能切（2026-12-14 主脚本一处转义语法错误整段没跑，
  // 页签点不动+自动检测卡死，教训）。
  function show(name) {
    ['bind','sites','mp','dl','me'].forEach(function (n) {
      var p = document.getElementById('page-' + n);
      var t = document.getElementById('tab-' + n);
      if (p) p.classList.toggle('hide', n !== name);
      if (t) t.classList.toggle('on', n === name);
    });
    if (name === 'sites' && window.__onShowSites) window.__onShowSites();
    if (name === 'mp' && window.__onShowMp) window.__onShowMp();
  }
</script>
<script>
  // 身份诊断（只记参数名/长度，绝不记 initData 值）：截图即可定因——
  // 脚本没加载/hash 没参数=打开方式没带身份；initData 有长度但服务端
  // 回 bad_signature=验签问题；expired=打开太久。
  var diag = { script: window.__tgScript || 'pending', hashKeys: [],
    searchKeys: [], source: 'none', initLen: 0, serverReason: '' };
  function paramKeys(qs) {
    try { return Array.from(new URLSearchParams(qs).keys()); }
    catch (e) { return []; }
  }
  function getTg() { return window.Telegram && window.Telegram.WebApp; }
  var tg = getTg();
  // hash 优先自解析：不依赖 telegram-web-app.js 加载成败/时机。
  // Telegram 把身份放 #tgWebAppData=<urlencoded initData>&tgWebAppVersion=…
  var initData = '';
  try {
    var hp = new URLSearchParams((window.location.hash || '').replace(/^#/, ''));
    diag.hashKeys = Array.from(hp.keys());
    initData = hp.get('tgWebAppData') || '';
    if (initData) diag.source = 'hash';
  } catch (e) { initData = ''; }
  if (!initData) {
    try {
      var sp = new URLSearchParams(window.location.search || '');
      diag.searchKeys = Array.from(sp.keys());
      initData = sp.get('tgWebAppData') || '';
      if (initData) diag.source = 'search';
    } catch (e) { initData = ''; }
  }
  if (tg && tg.initData) {
    initData = tg.initData;
    diag.source = 'webapp';
  }
  diag.initLen = initData.length;
  function renderDiag() {
    diag.script = window.__tgScript || (getTg() ? 'loaded' : 'pending');
    var el = document.getElementById('id-diag');
    if (el) el.textContent = '身份诊断：脚本' + diag.script
      + ' · 来源' + diag.source + ' · initData长度' + diag.initLen
      + ' · hash参数[' + diag.hashKeys.join(',') + ']'
      + (diag.serverReason ? ' · 服务端' + diag.serverReason : '');
  }
  (function waitTg(n) {
    tg = getTg();
    if (tg) { try { tg.ready(); tg.expand(); } catch (e) {} renderDiag(); return; }
    if (n < 20) setTimeout(function () { waitTg(n + 1); }, 250);
    else renderDiag();
  })(0);
  function openTgLink(url) {
    var t = getTg();
    if (t && t.openTelegramLink) { t.openTelegramLink(url); return false; }
    window.location.href = url;
    return false;
  }
  function esc(x) {
    return String(x == null ? '' : x).replace(/&/g, '&amp;')
      .replace(/</g, '&lt;').replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;');
  }
  var regId = '';
  var startParam =
    tg && tg.initDataUnsafe ? String(tg.initDataUnsafe.start_param || '') : '';
  if (!startParam) {
    try {
      var qs = new URLSearchParams(window.location.search);
      startParam = qs.get('tgWebAppStartParam') || qs.get('startapp') || '';
    } catch (e) { startParam = ''; }
  }
  var deviceId = '';
  var deviceSecretHash = '';
  var inviteCode = '';
  (function () {
    var m = /^dev_([A-Za-z0-9_-]{16,64})(?:_([0-9a-f]{16}))?$/
      .exec(startParam);
    if (m) { deviceId = m[1]; deviceSecretHash = m[2] || ''; }
    if (/^inv_[0-9a-z]+$/.test(startParam)) inviteCode = startParam;
  })();
  function post(path, body) {
    // 面板智能切换鉴权线路：本路 → Vercel 主 → CF 备，任一通即用；
    // 断网/超时/非 JSON/额度满/查群失败自动切下一路。单路 25 秒超时。
    var bases = ['', 'https://hongmeng-tg-auth.vercel.app',
      'https://tgauth.ystv.top'];
    var seen = {};
    bases = bases.filter(function (b) {
      var k = b || window.location.origin;
      if (seen[k]) return false;
      seen[k] = 1;
      return true;
    });
    function attempt(i, lastErr) {
      if (i >= bases.length) throw lastErr || new Error('unreachable');
      var ctl = window.AbortController ? new AbortController() : null;
      var timer = ctl ? setTimeout(function () { ctl.abort(); }, 25000) : null;
      return fetch(bases[i] + path, { method:'POST',
        headers:{'content-type':'application/json'},
        signal: ctl ? ctl.signal : undefined,
        body: JSON.stringify(body) }).then(function (r) {
          if (timer) clearTimeout(timer);
          return r.json();
        }).then(function (d) {
          var reason = d && (d.reason || d.error);
          if ((reason === 'quota_exceeded' || reason === 'lookup_failed') &&
              i + 1 < bases.length) return attempt(i + 1, new Error(reason));
          return d;
        }, function (e) {
          if (timer) clearTimeout(timer);
          return attempt(i + 1, e);
        });
    }
    return attempt(0, null);
  }
  function fmtSize(n) {
    if (!n) return '-';
    return (n / 1048576).toFixed(1) + ' MB';
  }
  // 主题色（个人中心色点，本地先行+服务端落账）与深色切换。
  var THEME_NAMES = { rose:'玫瑰瓷', green:'翡翠绿', blue:'海蓝',
    purple:'葡萄紫', black:'曜石黑' };
  function applyTheme(theme) {
    if (!THEME_NAMES[theme]) theme = 'rose';
    document.body.setAttribute('data-theme', theme);
    document.getElementById('theme-name').textContent = THEME_NAMES[theme];
    var dots = document.querySelectorAll('#theme-dots button');
    dots.forEach(function (b) {
      b.classList.toggle('on', b.getAttribute('data-theme') === theme);
    });
    try { localStorage.setItem('panel-theme', theme); } catch (e) {}
  }
  function setTheme(theme) {
    applyTheme(theme);
    if (initData) post('/api/task', { initData: initData,
      action: 'theme', theme: theme }).catch(function () {});
  }
  try { applyTheme(localStorage.getItem('panel-theme') || 'rose'); }
  catch (e) { applyTheme('rose'); }
  function toggleDark() {
    var dark = document.body.classList.toggle('dark');
    document.getElementById('mode-btn').textContent = dark ? '🌙' : '☀️';
  }
  renderDiag();
  var panelDone = false;
  setTimeout(function () {
    if (panelDone) return;
    document.getElementById('reg-id').textContent = '自动检测超时';
    document.getElementById('reg-hint').textContent =
      '检测等太久了（网络慢/线路限流）：点「重新检测」再来一次，'
      + '或私聊机器人发 /start 直接拿注册 ID。其他页签照常能点。';
    document.getElementById('bot-btn').classList.remove('hide');
    var cb = document.getElementById('claim-btn');
    cb.textContent = '重新检测';
    cb.onclick = function () { window.location.reload(); };
    cb.classList.remove('hide');
  }, 40000);
  var panelData = null;
  post('/api/panel', { initData: initData, device_id: deviceId,
    device_secret_hash: deviceSecretHash, invite: inviteCode }).then(function (d) {
    panelDone = true;
    if (!d.ok) {
      diag.serverReason = d.reason || d.error || '';
      renderDiag();
      document.getElementById('u-name').textContent = '没拿到 TG 身份';
      document.getElementById('reg-id').textContent = '自动检测失败';
      document.getElementById('reg-hint').textContent =
        '面板没拿到 TG 身份不用等：点下面「私聊机器人直接拿注册 ID」，'
        + '进私聊发 /start，机器人查在鸿蒙群就直接发注册 ID，不依赖面板身份；'
        + '也可以回群里点「直接注册」。下方身份诊断截图发群里可定因。';
      document.getElementById('bot-btn').classList.remove('hide');
      var cb = document.getElementById('claim-btn');
      cb.textContent = '重新检测';
      cb.onclick = function () { window.location.reload(); };
      cb.classList.remove('hide');
      return;
    }
    panelData = d;
    diag.serverReason = 'ok'; renderDiag();
    document.getElementById('u-name').textContent =
      (d.user.first_name || '') + (d.user.username ? ' @' + d.user.username : '');
    document.getElementById('u-id').textContent = d.user.id;
    document.getElementById('u-channel').textContent =
      !d.channel.known ? '查不到' : d.channel.in_channel ? '在鸿蒙群内' : '不在鸿蒙群内';
    document.getElementById('u-bound').textContent =
      d.bound ? '已绑定设备 · 已验证通过'
      : (d.auto_reg && d.auto_reg.ok)
        ? '已发注册 ID，填回软件即绑定'
        : '还没绑定';
    if (d.auto_bound) {
      document.getElementById('reg-id').textContent = '已自动绑定本机';
      document.getElementById('reg-hint').textContent =
        '不用复制注册 ID：本机已绑定成功，正在回软件自动解锁…';
      document.getElementById('claim-btn').classList.add('hide');
      document.getElementById('rebind-btn').classList.remove('hide');
      setTimeout(function () { if (tg && tg.close) tg.close(); }, 1800);
    }
    if (d.bound && d.device) {
      var fmtT = function (t) {
        return t ? new Date(t * 1000).toLocaleString('zh-CN', { hour12: false }) : '-';
      };
      regId = d.device.activation_id || '';
      document.getElementById('u-device').textContent =
        (d.device.name || '已绑定设备') +
        (d.device.uid_masked
          ? '（手机 UID ' + d.device.uid_masked + '）'
          : (d.device.tail ? '（尾号 …' + d.device.tail + '）' : ''));
      document.getElementById('u-bound-at').textContent = fmtT(d.device.bound_at);
      document.getElementById('u-last-seen').textContent = fmtT(d.device.last_seen);
      ['dev-row','bound-row','seen-row'].forEach(function (id) {
        document.getElementById(id).classList.remove('hide');
      });
      document.getElementById('claim-btn').classList.add('hide');
      document.getElementById('rebind-btn').classList.remove('hide');
      if (deviceId && d.bound_this_device === false) {
        document.getElementById('reg-hint').textContent =
          '账号已绑定旧设备记录，本机还没激活（卸载重装/换签名后设备标识变了）：点下面「激活本机」确认后自动绑定本机并回软件解锁，旧记录作废。';
        document.getElementById('reg-id').textContent = '本机未激活';
        document.getElementById('rebind-btn').textContent = '激活本机（重装自动认回）';
      } else {
        document.getElementById('reg-hint').textContent =
          '注册是一次性的，已绑定不用重复注册。换手机/重装点「换设备重新绑定」，旧设备凭证作废。';
        document.getElementById('reg-id').textContent = '已绑定';
      }
    } else if (d.auto_reg && d.auto_reg.ok) {
      regId = d.auto_reg.reg_id;
      document.getElementById('reg-id').textContent = regId;
      document.getElementById('reg-hint').textContent =
        '已自动注册：注册 ID 一次性、24 小时有效，已自动复制，回软件「TG 鉴权」页粘贴点验证。';
      copyReg(true);
    } else if (d.auto_reg && d.auto_reg.reason === 'quota_exceeded') {
      document.getElementById('reg-id').textContent = '服务器额度满了';
      document.getElementById('reg-hint').textContent =
        '今日注册额度已满，明早 8 点恢复；已绑定的不受影响。';
    } else if (d.auto_reg && d.auto_reg.reason === 'not_member') {
      document.getElementById('reg-id').textContent = '不在鸿蒙群内';
      document.getElementById('reg-hint').textContent =
        '先点下面「进鸿蒙群」进群，再重新打开本面板，自动发注册 ID。';
    } else {
      document.getElementById('reg-id').textContent = '自动检测失败';
      document.getElementById('reg-hint').textContent =
        '查不到群成员状态（网络问题），点「重新领取」重试。';
      document.getElementById('claim-btn').classList.remove('hide');
    }
    renderCheckin(d.checkin, d.board);
    renderProfile(d);
    renderLines(d.lines);
    renderSites(); renderMpLibrary();
    renderTasks(d.tasks);
    renderQuiz(d.quiz);
    renderBadges(d);
    renderFollow(d);
    if (d.theme) applyTheme(d.theme);
    var r = d.release;
    document.getElementById('dl-tag').textContent = r.tag || '动态读取失败，稍后重试';
    document.getElementById('dl-date').textContent =
      r.published_at ? r.published_at.slice(0, 10) : '-';
    document.getElementById('dl-apk').textContent =
      r.apk ? r.apk.name + '（' + fmtSize(r.apk.size) + '）' : '-';
    document.getElementById('dl-apk-desc').textContent =
      '最新版 ' + (r.tag || '') + ' 官方签名包，点「下载最新版」弹窗里拿下载链接';
    document.getElementById('dl-notes').textContent =
      r.notes ? '更新要点：\\n' + r.notes : '';
    document.getElementById('dl-sha').textContent =
      r.sha256 ? 'SHA-256：' + r.sha256 : '';
    // 下载链接不在面板载荷里：点下载才向服务端要，弹窗给出。
  }).catch(function () {
    panelDone = true;
    diag.serverReason = 'network'; renderDiag();
    document.getElementById('lines-at').textContent = '连不上';
    document.getElementById('u-name').textContent = '检测超时';
    document.getElementById('reg-id').textContent = '自动检测超时';
    document.getElementById('reg-hint').textContent =
      '连不上鉴权服务器（梯子/网络问题），确认网络后点「重新检测」。';
    var cb = document.getElementById('claim-btn');
    cb.textContent = '重新检测';
    cb.onclick = function () { window.location.reload(); };
    cb.classList.remove('hide');
  });
  function openWebPanel() {
    // 网页版入口（下载最新版下面）：明确就是打开网页，与下载分开。
    var url = window.location.origin + '/panel';
    var t = getTg();
    if (t && t.openLink) t.openLink(url);
    else window.open(url, '_blank');
  }
  var dlUrl = '';
  function closeDownloadModal() {
    document.getElementById('dl-modal').classList.add('hide');
  }
  function copyDownloadLink() {
    if (!dlUrl) return;
    var done = function () {
      document.getElementById('dl-modal-copy').textContent = '已复制完整链接';
    };
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(dlUrl).then(done).catch(function () {});
    } else {
      var ta = document.createElement('textarea');
      ta.value = dlUrl; document.body.appendChild(ta);
      ta.select(); try { document.execCommand('copy'); done(); } catch (e) {}
      document.body.removeChild(ta);
    }
  }
  function goDownload() {
    if (!dlUrl) return;
    // 2026-12-21 用户令「可以使用tg内置浏览器下载吗不跳浏览器」：
    // TG 内优先 WebApp.downloadFile 走 TG 内置下载弹框，不 openLink
    // 跳系统浏览器；老 TG 无 downloadFile 时在当前 WebView 内导航
    // 到安装包地址由 TG 内置浏览器接管下载，仍不跳外部浏览器。
    // 普通浏览器用 a[download] 触发下载框。
    var t = getTg();
    if (t && t.downloadFile) {
      var name = dlUrl.split('/').pop().split('?')[0] || 'hongmeng.apk';
      try {
        t.downloadFile({ url: dlUrl, file_name: name }, function () {});
        return;
      } catch (e) {}
    }
    if (t) { window.location.href = dlUrl; return; }
    var a = document.createElement('a');
    a.href = dlUrl;
    a.download = '';
    a.rel = 'noopener';
    document.body.appendChild(a);
    a.click();
    document.body.removeChild(a);
  }
  function showDownloadModal(title, body, url) {
    dlUrl = url || '';
    document.getElementById('dl-modal-title').textContent = title;
    document.getElementById('dl-modal-body').textContent = body;
    document.getElementById('dl-modal-go').classList.toggle('hide', !dlUrl);
    document.getElementById('dl-modal-copy').classList.toggle('hide', !dlUrl);
    document.getElementById('dl-modal-copy').textContent = '复制完整下载链接';
    document.getElementById('dl-modal').classList.remove('hide');
  }
  function downloadPersonal() {
    // 2026-12-18 用户令：下载链接只在网页面板点下载时弹窗
    // 弹出，机器人私聊/群里不发链接。点下载才带 initData 向
    // 服务端要链接（服务端验签+查在鸿蒙群），弹窗内明示
    // 覆盖安装/手动绑定提示（服务端按版本给）。
    if (!initData) {
      showDownloadModal('下载最新版',
        '没拿到 TG 身份，拿不到下载链接。请从机器人私聊底部' +
        '「🏠 打开面板」进面板再点下载（在鸿蒙群内才给链接）。', '');
      return;
    }
    var btn = document.getElementById('dl-btn');
    btn.disabled = true;
    post('/api/download-personal', { initData: initData })
    .then(function (d) {
      btn.disabled = false;
      if (!d || !d.ok || !d.apk || !d.apk.url) {
        var why = d && d.reason === 'not_member'
          ? '你还不在鸿蒙群里，先进群再点下载。'
          : '暂时拿不到下载链接，稍后再点「下载最新版」重试。';
        showDownloadModal('下载最新版', why, '');
        return;
      }
      // 直接弹文件下载框下载 153 安装包；弹窗只留短兜底
      // （没弹出时复制链接/再点下载），不再塞长更新说明。
      dlUrl = d.apk.url;
      if (!d.sent) goDownload();
      showDownloadModal('下载最新版 ' + d.tag,
        (d.sent
          ? '安装包已由机器人自动发到本私聊，关掉面板点文件用 TG 内置下载，不跳浏览器，鸿蒙视界 '
          : '已用 TG 内置下载弹出文件下载框，不跳浏览器，下载鸿蒙视界 ') + d.tag +
        (d.apk.size ? '（' + fmtSize(d.apk.size) + '）' : '') +
        '。可覆盖旧版不用卸载。没弹出就点下面「下载安装包」或复制链接。' +
        '\\n\\n下载地址：\\n' + d.apk.url, d.apk.url);
    }).catch(function () {
      btn.disabled = false;
      showDownloadModal('下载最新版',
        '连不上鉴权服务器，确认网络后重试。', '');
    });
  }
  function renderLines(lines) {
    if (!lines || !lines.lines) return;
    document.getElementById('lines-at').textContent =
      new Date(lines.at * 1000).toLocaleString('zh-CN',
        { month: 'numeric', day: 'numeric', hour: '2-digit',
          minute: '2-digit', hour12: false });
    document.getElementById('lines-list').innerHTML =
      lines.lines.map(function (l) {
        return '<div class="line-row"><span class="dot' +
          (l.ok ? '' : ' bad') + '"></span>' + esc(l.name) +
          '<span class="ms">' + (l.ms == null ? '超时' : l.ms + ' ms') +
          '</span><span class="pct">' +
          (l.availability == null ? '—' : l.availability + '%') +
          '</span></div>';
      }).join('');
  }
  var SPEED_LINES = [
    ['Vercel 主路', 'https://hongmeng-tg-auth.vercel.app/api/ping'],
    ['CF 兜底路', 'https://tgauth.ystv.top/api/ping'],
    ['鸿蒙面板', 'https://hongmeng-tg-auth.vercel.app/panel'],
  ];
  function speedTest() {
    var btn = document.getElementById('speed-btn');
    btn.disabled = true;
    btn.textContent = '测速中…';
    var box = document.getElementById('speed-list');
    box.innerHTML = SPEED_LINES.map(function (l, i) {
      return '<div class="line-row"><span class="dot"></span>' + esc(l[0]) +
        '<span class="ms" id="sp-' + i + '">测速中…</span></div>';
    }).join('');
    var left = SPEED_LINES.length;
    SPEED_LINES.forEach(function (l, i) {
      var t0 = Date.now();
      fetch(l[1], { cache: 'no-store' }).then(function () {
        document.getElementById('sp-' + i).textContent =
          (Date.now() - t0) + ' ms';
      }).catch(function () {
        document.getElementById('sp-' + i).textContent = '超时';
      }).then(function () {
        if (--left === 0) {
          btn.disabled = false;
          btn.textContent = '重新测速';
        }
      });
    });
  }
  // 观看排行：站点列表等用户更新，先留搜索/分类/推荐/动态接口与
  // 占位；分区卡是软件内真实分区，报障/关注照常可用。
  var siteCat = '作品榜';
  var SITE_CATS = ['作品榜', '女优榜'];
  function renderCaps() {
    document.getElementById('site-caps').innerHTML =
      SITE_CATS.map(function (c) {
        return '<button class="capsule' + (c === siteCat ? ' on' : '') +
          '" onclick="pickCat(\\'' + c + '\\')">' + c + '</button>';
      }).join('');
  }
  function pickCat(c) { siteCat = c; renderCaps(); renderSites(); }
  renderCaps();

  function renderMpLibrary() {
    var rank = (panelData && panelData.watch_rank) || { actresses: [], works: [] };
    var el = document.getElementById('mp-library');
    if (!el) return;
    var acts = rank.actresses.map(function (r) {
      return '<div class="rank-row">' +
        (r.avatar ? '<img class="rank-img" src="' + esc(r.avatar) + '" loading="lazy" onerror="this.remove()">' : '') +
        '<div class="rank-main"><div class="rank-name">' + esc(r.name) + '</div>' +
        '<div class="muted">演员库女优</div></div>' +
        '<div class="rank-count">' + (r.seed ? (r.count || 0) + ' 部' : (r.count || 0) + ' 次') + '</div></div>';
    }).join('');
    var works = rank.works.map(function (r, i) {
      return '<div class="rank-row"' + (r.play_url ? ' onclick="playWatchWork(' + i + ',\\'mp\\')"' : '') + '>' +
        (r.cover ? '<img class="rank-img work" src="' + esc(r.cover) + '" loading="lazy" onerror="this.remove()">' : '') +
        '<div class="rank-main"><div class="rank-name">' + esc(r.title || r.code) + '</div>' +
        '<div class="muted">' + esc((r.code ? r.code + ' · ' : '') + ((r.actresses || []).join('、'))) + '</div></div>' +
        '<div class="rank-count">' + (r.seed ? '库内' : (r.count || 0) + ' 次') + '</div></div>';
    }).join('');
    el.innerHTML = '<div class="muted" style="margin:8px 0">女优 ' + rank.actresses.length +
      ' · 作品 ' + rank.works.length + '</div>' + acts + works;
    window.__watchShown = rank.works;
  }
  function renderSites() {
    var d = panelData;
    var rank = (d && d.watch_rank) || { actresses: [], works: [] };
    var q = (document.getElementById('site-q').value || '').trim().toLowerCase();
    var isWork = siteCat === '作品榜';
    var list = (isWork ? rank.works : rank.actresses).filter(function (r) {
      if (!q) return true;
      var hay = ((r.name || '') + ' ' + (r.code || '') + ' ' +
        (r.title || '') + ' ' + ((r.actresses || []).join(' '))).toLowerCase();
      return hay.indexOf(q) >= 0;
    });
    document.getElementById('site-count').innerHTML = list.length + '<br>榜';
    document.getElementById('hall-state').textContent =
      '按观看次数排行，观看记录不足时库内榜单补位' + (isWork ? '，点作品在面板里直接播放。' : '。');
    document.getElementById('site-list').innerHTML = list.length
      ? list.map(function (r, i) {
          var img = isWork ? r.cover : r.avatar;
          var name = isWork ? (r.title || r.code) : r.name;
          var sub = isWork
            ? ((r.code ? r.code + ' · ' : '') +
              ((r.actresses || []).join('、') || '') +
              (r.play_from ? ' · ' + r.play_from : ''))
            : '观看排行';
          return '<div class="rank-row"' +
            (isWork && r.play_url
              ? ' onclick="playWatchWork(' + i + ',\\'sites\\')"' : '') + '>' +
            '<div class="rank-no">' + (i + 1) + '</div>' +
            (img ? '<img class="rank-img' + (isWork ? ' work' : '') +
              '" src="' + esc(img) + '" loading="lazy" onerror="this.remove()">'
              : '') +
            '<div class="rank-main"><div class="rank-name">' + esc(name) +
            '</div><div class="muted">' + esc(sub) + '</div></div>' +
            '<div class="rank-count">' + (r.seed ? (isWork ? '库内' : (r.count || 0) + ' 部') : (r.count || 0) + ' 次') + '</div></div>';
        }).join('')
      : '<div class="muted">还没有观看记录，在软件里播放女优作品后这里自动排行。</div>';
    window.__watchWorks = rank.works;
    window.__watchShown = list;
  }
  var watchHls = null;
  function playWatchWork(i, page) {
    var r = (window.__watchShown || [])[i];
    if (!r || !r.play_url) return;
    var card = document.getElementById('watch-player-card');
    var video = document.getElementById('watch-player');
    var state = document.getElementById('watch-player-state');
    document.getElementById('watch-player-title').textContent =
      (r.code ? r.code + ' ' : '') + (r.title || '');
    // 播放器卡原在观看排行页，自动化观影点作品时先把卡搬到当前页，
    // 不然在隐藏页里播、用户看不见（排行榜能看自动化观影不能看定根）。
    var anchor = document.getElementById(page === 'mp' ? 'mp-library' : 'site-list');
    if (anchor && anchor.parentNode) anchor.parentNode.insertBefore(card, anchor);
    card.classList.remove('hide');
    card.scrollIntoView({ behavior: 'smooth' });
    if (watchHls) { watchHls.destroy(); watchHls = null; }
    video.pause(); video.removeAttribute('src'); video.load();
    state.textContent = '线路加载中…';
    video.onerror = function () {
      state.textContent = '这条线路在面板里播不了（可能要带头或已失效），回软件里播。';
    };
    video.onplaying = function () { state.textContent = '播放中'; };
    if (r.play_url.toLowerCase().indexOf('.m3u8') >= 0 &&
        !video.canPlayType('application/vnd.apple.mpegurl') &&
        window.Hls && Hls.isSupported()) {
      watchHls = new Hls();
      watchHls.loadSource(r.play_url);
      watchHls.attachMedia(video);
      watchHls.on(Hls.Events.ERROR, function (e, data) {
        if (data && data.fatal) {
          state.textContent = '这条线路在面板里播不了（可能要带头或已失效），回软件里播。';
        }
      });
    } else {
      video.src = r.play_url;
    }
    video.play().catch(function () {
      state.textContent = '点播放器上的播放键开始播放。';
    });
  }
  function closeWatchPlayer() {
    var video = document.getElementById('watch-player');
    video.pause();
    if (watchHls) { watchHls.destroy(); watchHls = null; }
    document.getElementById('watch-player-card').classList.add('hide');
  }
  var hallClaimed = false;
  window.__onShowSites = function () {
    try {
      if (!localStorage.getItem('hall-declare-ack')) {
        document.getElementById('declare-modal').classList.remove('hide');
      }
    } catch (e) {}
    if (!hallClaimed && initData) {
      hallClaimed = true;
      panelAct('task', { key: 'hall' }, true);
    }
  };
  function ackDeclare() {
    try { localStorage.setItem('hall-declare-ack', '1'); } catch (e) {}
    document.getElementById('declare-modal').classList.add('hide');
  }
  function exitDeclare() {
    document.getElementById('declare-modal').classList.add('hide');
    show('bind');
  }
  function reportSite(name) {
    show('me');
    var ta = document.getElementById('fb-text');
    if (ta && !ta.value) ta.value = '站点报障：' + name + ' ';
    document.getElementById('feedback-card')
      .scrollIntoView({ behavior: 'smooth' });
  }
  function toggleFollow(name) {
    panelAct('follow', { site: name }).then(function () { renderSites(); });
  }
  function toggleNotify() {
    var on = !(panelData && panelData.notify_new);
    panelAct('notify_new', { on: on });
  }
  function renderFollow(d) {
    var follow = d.follow || [];
    document.getElementById('follow-list').textContent = follow.length
      ? '已关注：' + follow.join('、') + '。状态变化会私聊提醒你。'
      : '还没关注站点，去观看排行点 ☆ 关注，状态变化会私聊提醒你。';
    document.getElementById('notify-btn').textContent =
      d.notify_new ? '已开启' : '开启';
    if (d.invite) {
      document.getElementById('invite-desc').textContent =
        '好友通过你的链接进鸿蒙群并开户成功，双方各得 50 积分。'
        + '已邀请 ' + d.invite.count + ' 人，累计奖励 ' +
        d.invite.points + ' 积分。';
    }
    var db = document.getElementById('desktop-btn');
    if (d.desktop_claimed) {
      db.disabled = true;
      db.textContent = '已领取桌面奖励';
    }
    document.getElementById('makeup-use').textContent =
      '使用补签卡（' + (d.makeup_cards || 0) + ' 张）';
  }
  function copyInvite() {
    var link = panelData && panelData.invite ? panelData.invite.link : '';
    if (!link) return;
    var done = function () {
      if (tg && tg.showAlert) tg.showAlert('邀请链接已复制：' + link);
    };
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(link).then(done, done);
    } else if (tg && tg.showAlert) {
      tg.showAlert('邀请链接：' + link);
    }
  }
  function renderTasks(tv) {
    if (!tv || !tv.tasks) return;
    var icons = { quiz: '🧠', hall: '🏛', fetch: '📥' };
    document.getElementById('task-list').innerHTML =
      tv.tasks.map(function (t) {
        var state = t.claimed ? '已完成'
          : t.done ? '领取 +' + t.points : '未完成';
        var go = t.key === 'hall' || t.key === 'fetch' ? "show('sites')"
          : "document.getElementById('quiz-box').scrollIntoView()";
        var click = t.claimed ? ''
          : t.done ? "claimTask('" + t.key + "')" : go;
        return '<div class="task-row"><div><div class="task-name">' +
          icons[t.key] + ' ' + esc(t.name) + '</div>' +
          '<div class="task-sub">+' + t.points + ' 积分 · ' +
          (t.claimed ? '已领取' : '点此前往 ›') + '</div></div>' +
          '<button class="task-state' + (t.claimed ? ' done' : '') +
          '" onclick="' + click + '">' + state + '</button></div>';
      }).join('') +
      (tv.can_claim_all
        ? '<button class="btn soft" onclick="panelAct(\\'task\\',{key:\\'hall\\'})">'
          + '领取全完成额外 +20</button>'
        : tv.all_claimed
          ? '<div class="muted" style="padding-top:9px">全完成额外 +20 已领取。</div>'
          : '');
  }
  function claimTask(key) { panelAct('task', { key: key }); }
  var quizPicks = [null, null, null];
  function renderQuiz(qv) {
    if (!qv || !qv.questions) return;
    if (qv.answered) quizPicks = (qv.answers || []).slice();
    document.getElementById('quiz-box').innerHTML =
      qv.questions.map(function (q, qi) {
        return '<div class="quiz-q">' + (qi + 1) + '. ' + esc(q.q) + '</div>' +
          '<div class="quiz-opts">' + q.options.map(function (o, oi) {
            var cls = '';
            if (qv.answered && qv.right) {
              if (oi === qv.right[qi]) cls = ' right';
              else if (oi === quizPicks[qi]) cls = ' wrong';
            } else if (oi === quizPicks[qi]) cls = ' pick';
            return '<button class="' + cls.trim() + '" onclick="pickQuiz(' +
              qi + ',' + oi + ')">' + esc(o) + '</button>';
          }).join('') + '</div>';
      }).join('');
    var btn = document.getElementById('quiz-btn');
    btn.disabled = !!qv.answered;
    btn.textContent = qv.answered
      ? '今日已答题（答对 ' + qv.correct + ' 题）' : '提交答题';
    if (qv.answered) {
      document.getElementById('quiz-hint').textContent =
        '答对 ' + qv.correct + ' 题，积分已到账，明天再来。';
    }
  }
  function pickQuiz(qi, oi) {
    if (panelData && panelData.quiz && panelData.quiz.answered) return;
    quizPicks[qi] = oi;
    renderQuiz(panelData.quiz);
  }
  function submitQuiz() {
    if (quizPicks.some(function (p) { return p == null; })) {
      document.getElementById('quiz-hint').textContent = '3 题都选完再提交。';
      return;
    }
    panelAct('quiz', { answers: quizPicks });
  }
  function renderBadges(d) {
    if (!d.badges) return;
    document.getElementById('badge-count').textContent =
      d.badges_claimed + ' / ' + d.badges.length;
    document.getElementById('badge-grid').innerHTML =
      d.badges.map(function (b) {
        return '<div class="badge-item' + (b.done ? '' : ' off') + '">' +
          '<div class="b-name">' + esc(b.name) + '</div>' +
          '<div class="b-desc">' + esc(b.desc) + '</div>' +
          '<div class="b-prog">' + b.progress + ' / ' + b.target +
          '（' + b.percent + '%）' + (b.done ? ' ✅' : '') + '</div></div>';
      }).join('');
  }
  var acting = false;
  function panelAct(action, extra, silent) {
    if (acting && !silent) return Promise.resolve(null);
    acting = true;
    var body = { initData: initData, action: action };
    if (extra) Object.keys(extra).forEach(function (k) { body[k] = extra[k]; });
    return post(action === 'quiz' ? '/api/quiz' : '/api/task', body)
      .then(function (d) {
        acting = false;
        if (!d || !d.ok) {
          if (!silent && tg && tg.showAlert) {
            tg.showAlert(d && d.reason === 'points_low' ? '积分不够 100 分。'
              : d && d.reason === 'no_card' ? '没有补签卡，先买一张。'
              : d && d.reason === 'not_needed' ? '现在不需要补签。'
              : d && d.reason === 'not_done' ? '任务还没完成。'
              : '操作没成功，稍后再试。');
          }
          return d;
        }
        if (panelData) {
          if (d.tasks) { panelData.tasks = d.tasks; renderTasks(d.tasks); }
          if (d.quiz) { panelData.quiz = d.quiz; renderQuiz(d.quiz); }
          if (d.follow) panelData.follow = d.follow;
          if (d.notify_new != null) panelData.notify_new = d.notify_new;
          if (d.desktop_claimed != null) {
            panelData.desktop_claimed = d.desktop_claimed;
          }
          if (d.makeup_cards != null) {
            panelData.makeup_cards = d.makeup_cards;
          }
          renderFollow(panelData);
          if (d.level) renderLevel(d.level, panelData.checkin);
          if (d.points != null && panelData.checkin) {
            panelData.checkin.points = d.points;
            document.getElementById('ck-points').textContent = d.points + ' 分';
          }
        }
        if (!silent && d.gained) {
          if (tg && tg.showAlert) {
            tg.showAlert(d.gained > 0
              ? '积分 +' + d.gained + '，当前 ' + d.points + ' 分。'
              : '已扣除 ' + (-d.gained) + ' 分，当前 ' + d.points + ' 分。');
          }
        }
        return d;
      }).catch(function () {
        acting = false;
        if (!silent && tg && tg.showAlert) tg.showAlert('连不上服务器，稍后再试。');
        return null;
      });
  }
  function renderLevel(lv, ck) {
    if (!lv) return;
    var icon = (lv.level || '🌱').split(' ')[0];
    document.getElementById('lv-icon').textContent = icon;
    document.getElementById('lv-name').textContent =
      (lv.level || '').replace(/^\\S+\\s*/, '') + ' · ' + lv.points + ' 分';
    document.getElementById('lv-sub').textContent = lv.next_level
      ? '距「' + lv.next_level.replace(/^\\S+\\s*/, '') + '」还差 ' +
        lv.remain + ' 分'
      : '已是最高等级';
    document.getElementById('lv-bar').style.width = lv.percent + '%';
    document.getElementById('ck-level').textContent = lv.level;
  }
  function renderProfile(d) {
    var name = d.user.first_name || d.user.username || '群友';
    document.getElementById('hello').textContent =
      '你好，' + name + ' · 欢迎使用鸿蒙视界鉴权中心';
    var av = document.getElementById('p-avatar');
    if (d.user.photo_url) {
      av.innerHTML = '';
      var img = document.createElement('img');
      img.src = d.user.photo_url;
      img.alt = '';
      av.appendChild(img);
    } else {
      av.textContent = name.slice(0, 1);
    }
    var inGroup = d.channel.known && d.channel.in_channel;
    var badge = document.getElementById('p-badge');
    badge.textContent = !d.channel.known ? '状态查不到'
      : inGroup ? (d.bound ? '● 已绑定' : '● 在群待绑定') : '● 不在鸿蒙群';
    badge.classList.toggle('bad', d.channel.known && !inGroup);
    var setCell = function (id, text, ok) {
      var el = document.getElementById(id);
      el.textContent = text;
      el.classList.toggle('ok', !!ok);
    };
    setCell('g-group', !d.channel.known ? '查不到'
      : inGroup ? '● 已在群' : '不在群', inGroup);
    setCell('g-auth', d.bound ? '已绑定'
      : (d.auto_reg && d.auto_reg.ok) ? '已发注册 ID' : '还没绑定', d.bound);
    setCell('g-sys', '正常', true);
    var ck = d.checkin || {};
    setCell('g-checkin', ck.signed_today ? '● 已签到' : '还没签到',
      ck.signed_today);
    var prof = d.profile || {};
    if (prof.checkins_today != null) {
      setCell('g-today-checkins', prof.checkins_today + ' 人', false);
    }
    if (prof.first_at) {
      setCell('g-first', new Date(prof.first_at * 1000)
        .toLocaleString('zh-CN', { hour12: false }), false);
    }
    if (prof.visits_today != null) {
      document.getElementById('visits-bar').innerHTML =
        '今日已有 <b>' + prof.visits_today + '</b> 人访问面板 · 累计 <b>' +
        prof.visits_total + '</b> 人';
    }
    renderLevel(d.level, ck);
    var st = d.stats || {};
    document.getElementById('st-join').textContent =
      st.join_days == null ? '—' : st.join_days;
    document.getElementById('st-days').textContent = ck.total_days || 0;
    document.getElementById('st-report').textContent = st.reports || 0;
  }
  function renderCheckin(ck, board) {
    if (!ck) return;
    document.getElementById('ck-state').textContent = ck.exempt
      ? '作者免签到 ✅'
      : ck.keepalive_active ? '保活期内 ✅（不用签到）'
      : ck.signed_today ? '今天已签到 ✅' : '今天还没签到';
    document.getElementById('ck-level').textContent = ck.level || '-';
    document.getElementById('ck-streak').textContent =
      (ck.streak || 0) + ' 天';
    document.getElementById('ck-points').textContent =
      (ck.points || 0) + ' 分';
    var balance = ck.balance != null ? ck.balance : (ck.points || 0);
    document.getElementById('ck-balance').textContent = balance + ' 分';
    document.getElementById('ck-keepalive').textContent = ck.exempt
      ? '作者免签到'
      : ck.keepalive_until
        ? ck.keepalive_until + '（剩 ' + (ck.keepalive_days_left || 0) + ' 天）'
        : '还没兑换';
    document.getElementById('ck-maxdays').textContent =
      Math.floor(balance / 24);
    [1, 7, 30].forEach(function (d) {
      var b = document.getElementById('ck-ex-' + d);
      if (b) b.disabled = !!ck.exempt || balance < d * 24;
    });
    document.getElementById('ck-total').textContent =
      (ck.total_days || 0) + ' 天';
    document.getElementById('ck-rank').textContent =
      ck.rank ? '第 ' + ck.rank + ' 名' : '还没上榜';
    var btn = document.getElementById('checkin-btn');
    btn.disabled = !!ck.signed_today;
    btn.textContent = ck.signed_today ? '今天已签到，明天再来' : '今日签到';
    if (board && board.length) {
      document.getElementById('ck-board').innerHTML =
        '<div class="muted">🏆 签到积分榜</div>' + board.map(function (e) {
          return '<div class="row"><span>' + e.rank + '. ' + esc(e.name) +
            '</span><b>' + e.points + ' 分 · 连签 ' + e.streak + ' 天</b></div>';
        }).join('');
    }
  }
  var checkingIn = false;

  // 云端自动化观影（MoviePilot 改 CF 版）：搜索/订阅/任务走
  // /api/mp，身份 initData，免填服务器。
  var mpLoaded = false;
  var MP_STATUS = { pending: '待离线', submitted: '离线中',
    done: '已入库', failed: '失败' };
  function mpPanName(p) {
    return p === '115' ? '115网盘' : p === 'pikpak' ? 'PikPak' : '自动网盘';
  }
  function mpRender(d) {
    if (!d || !d.ok) {
      document.getElementById('mp-state').textContent =
        d && d.reason === 'not_member' ? '先在鸿蒙群内才能用自动化观影'
        : '读取失败，稍后再试';
      return;
    }
    document.getElementById('mp-state').textContent =
      '订阅 ' + d.subs.length + ' 个 · 任务 ' + d.tasks.length + ' 个'
      + (d.sources && d.sources.length
        ? ' · 搜索源 ' + d.sources.join('、') : ' · 搜索源待配置，可订阅或贴磁力');
    document.getElementById('mp-subs').innerHTML = d.subs.length
      ? d.subs.map(function (e) {
          return '<div class="task-row"><div><div class="task-name">'
            + esc(e.keyword) + '</div><div class="task-sub">'
            + mpPanName(e.pan) + (e.last_check
              ? ' · 上次查到 ' + e.last_found + ' 个' : ' · 还没查过')
            + '</div></div><button class="task-state" data-id="' + e.id
            + '" onclick="mpUnsub(this.dataset.id)">取消订阅</button></div>';
        }).join('')
      : '<div class="muted">还没订阅，搜片名点「订阅追更」，有新资源自动建离线任务并通知你。</div>';
    document.getElementById('mp-rss-list').innerHTML =
      (d.rss && d.rss.length) ? d.rss.map(function (r) {
        return '<div class="task-row"><div class="task-name">' + esc(r.url)
          + '</div><button class="task-state" data-id="' + r.id
          + '" onclick="mpDelRss(this.dataset.id)">删</button></div>';
      }).join('') : '<div class="muted">暂无 RSS 订阅</div>';
    document.getElementById('mp-tasks').innerHTML = d.tasks.length
      ? d.tasks.map(function (e) {
          var btn = e.status === 'failed'
            ? '<button class="task-state" data-id="' + e.id
              + '" onclick="mpRetry(this.dataset.id)">重试</button>'
            : '<button class="task-state' + (e.status === 'done' ? ' done' : '')
              + '" data-id="' + e.id + '" onclick="mpDelTask(this.dataset.id)">删除</button>';
          return '<div class="task-row"><div style="min-width:0">'
            + '<div class="task-name">' + esc(e.title) + '</div>'
            + '<div class="task-sub">' + (MP_STATUS[e.status] || e.status)
            + ' · ' + mpPanName(e.pan)
            + (e.note ? ' · ' + esc(e.note) : '') + '</div></div>'
            + btn + '</div>';
        }).join('')
      : '<div class="muted">还没任务，贴磁力或订阅追更自动建。</div>';
  }
  function mpPost(body) {
    body.initData = initData;
    return post('/api/mp', body).then(mpRender).catch(function () {
      document.getElementById('mp-state').textContent = '网络失败，稍后再试';
    });
  }
  window.__onShowMp = function () {
    if (mpLoaded) return;
    mpLoaded = true;
    mpPost({ action: 'state' });
  };
  function mpSearch() {
    var q = document.getElementById('mp-q').value.trim();
    if (!q) return;
    document.getElementById('mp-state').textContent = '搜索中…';
    post('/api/mp', { initData: initData, action: 'search', keyword: q })
      .then(function (d) {
        var box = document.getElementById('mp-results');
        if (!d || !d.ok) {
          document.getElementById('mp-state').textContent = '搜索失败，稍后再试';
          return;
        }
        document.getElementById('mp-state').textContent =
          d.hint || ('找到 ' + d.results.length + ' 个资源');
        box.innerHTML = d.results.map(function (e, i) {
          return '<div class="task-row"><div style="min-width:0">'
            + '<div class="task-name">' + esc(e.title) + '</div>'
            + '<div class="task-sub">' + esc(e.source) + '</div></div>'
            + '<button class="task-state" data-mp-link="'
            + esc(e.link) + '" data-mp-title="' + esc(e.title)
            + '" onclick="mpAddFromSearch(this)">离线</button></div>';
        }).join('');
      }).catch(function () {
        document.getElementById('mp-state').textContent = '搜索失败，稍后再试';
      });
  }
  function mpAddFromSearch(btn) {
    mpPost({ action: 'add_task', title: btn.getAttribute('data-mp-title'),
      link: btn.getAttribute('data-mp-link'),
      pan: document.getElementById('mp-pan').value });
  }
  function mpSubscribe() {
    var q = document.getElementById('mp-q').value.trim();
    if (!q) return;
    mpPost({ action: 'subscribe', keyword: q,
      pan: document.getElementById('mp-pan').value });
  }
  function mpAddTask() {
    var link = document.getElementById('mp-link').value.trim();
    if (!link) return;
    document.getElementById('mp-link').value = '';
    mpPost({ action: 'add_task', link: link,
      pan: document.getElementById('mp-pan').value });
  }
  function mpUnsub(id) { mpPost({ action: 'unsubscribe', id: id }); }
  function mpCheck() { mpPost({ action: 'check' }); }
  function mpDelTask(id) { mpPost({ action: 'delete_task', id: id }); }
  function mpRetry(id) { mpPost({ action: 'retry_task', id: id }); }
  function mpRetryAll() { mpPost({ action: 'retry_all' }); }
  function mpSync() { mpPost({ action: 'sync' }); }
  function mpAddRss() {
    var url = document.getElementById('mp-rss').value.trim();
    if (!url) return;
    document.getElementById('mp-rss').value = '';
    mpPost({ action: 'add_rss', url: url });
  }
  function mpDelRss(id) { mpPost({ action: 'delete_rss', id: id }); }
  function doFeedback() {
    var ta = document.getElementById('fb-text');
    var ver = document.getElementById('fb-version');
    var st = document.getElementById('fb-state');
    var text = ta ? ta.value.trim() : '';
    if (!text) { if (st) st.textContent = '先写问题说明'; return; }
    if (st) st.textContent = '提交中…';
    post('/api/feedback', { initData: initData, text: text,
      version: ver ? ver.value.trim() : '' }).then(function (d) {
        if (d && d.ok) {
          if (st) st.textContent = '已收到，谢谢（今天还能发 ' + d.left + ' 条）';
          if (ta) ta.value = '';
        } else if (st) {
          st.textContent = d && d.reason === 'rate_limited'
            ? '今天已达 5 条上限，明天再发'
            : d && d.reason === 'not_member' ? '先在鸿蒙群内才能反馈'
            : '提交失败，稍后再试或私聊机器人 /feedback';
        }
      }).catch(function () {
        if (st) st.textContent = '提交失败，稍后再试或私聊机器人 /feedback';
      });
  }
  function doCheckin() {
    if (checkingIn) return;
    checkingIn = true;
    var btn = document.getElementById('checkin-btn');
    btn.disabled = true;
    btn.textContent = '签到中…请稍等';
    post('/api/checkin', { initData: initData }).then(function (d) {
      checkingIn = false;
      if (d.ok && d.checkin) {
        var c = d.checkin;
        document.getElementById('g-checkin').textContent = '● 已签到';
        document.getElementById('g-checkin').classList.add('ok');
        renderCheckin({ signed_today: true, streak: c.streak,
          points: c.points, balance: c.balance,
          keepalive_until: c.keepalive_until,
          keepalive_days_left: c.keepalive_days_left,
          exempt: c.exempt,
          total_days: c.total_days, level: c.level,
          rank: c.rank }, d.board);
        if (panelData) {
          panelData.checkin.signed_today = true;
          renderTasks(panelData.tasks);
        }
        document.getElementById('ck-hint').textContent = c.already
          ? '今天已经签到过了，不用重复签，回软件即可进界面。'
          : '签到成功 +' + c.gained + ' 分，战绩卡已发到鸿蒙群，'
            + '60 秒自动消失，鉴权 ID 已保活，回软件即可进界面。';
      } else {
        btn.disabled = false;
        btn.textContent = '今日签到';
        document.getElementById('ck-hint').textContent =
          d.reason === 'not_member' ? '不在鸿蒙群内，进群后再签到。'
          : d.reason === 'quota_exceeded' ? '服务器今日额度满了，明早 8 点恢复后再签到。'
          : '签到没成功，稍后再点一次。';
      }
    }).catch(function () {
      checkingIn = false;
      btn.disabled = false;
      btn.textContent = '今日签到';
      document.getElementById('ck-hint').textContent =
        '连不上鉴权服务器，确认网络后点「今日签到」重试。';
    });
  }
  var exchanging = false;
  function doExchange(days) {
    if (exchanging) return;
    exchanging = true;
    var hint = document.getElementById('ck-hint');
    hint.textContent = '兑换中…请稍等';
    post('/api/checkin-exchange', { initData: initData, days: days,
      request_id: 'panel-' + Date.now() + '-' +
        Math.random().toString(36).slice(2, 10) }).then(function (d) {
      exchanging = false;
      if (d.ok && d.checkin) {
        renderCheckin(d.checkin, null);
        hint.textContent = '兑换成功：保活到期顺延到 ' +
          d.exchange.keepalive_until + '（剩 ' +
          d.exchange.keepalive_days_left + ' 天），扣 ' +
          d.exchange.cost + ' 分，余额 ' + d.exchange.balance + ' 分。';
      } else {
        hint.textContent =
          d.reason === 'insufficient_points'
            ? '积分不够：兑 ' + days + ' 天要 ' + (days * 24) +
              ' 分，当前余额 ' + (d.balance || 0) + ' 分。'
          : d.reason === 'not_member' ? '不在鸿蒙群内，进群后再兑换。'
          : d.reason === 'quota_exceeded' ? '服务器今日额度满了，明早 8 点恢复后再兑换。'
          : '兑换没成功，稍后再点一次。';
      }
    }).catch(function () {
      exchanging = false;
      hint.textContent = '连不上鉴权服务器，确认网络后重试兑换。';
    });
  }
  function confirmRebind() {
    var msg = '换设备重新绑定？发新注册 ID 的同时，旧设备绑定作废、旧凭证不能再续期。';
    if (tg && tg.showConfirm) {
      tg.showConfirm(msg, function (ok) { if (ok) claimReg(true); });
    } else if (window.confirm(msg)) {
      claimReg(true);
    }
  }
  var claiming = false;
  function claimReg(rebind, retried) {
    if (claiming) return;
    claiming = true;
    var btn = document.getElementById(rebind ? 'rebind-btn' : 'claim-btn');
    var oldText = btn.textContent;
    btn.disabled = true;
    btn.textContent = '注册中…请稍等';
    document.getElementById('reg-id').textContent = '领取中…';
    document.getElementById('reg-hint').textContent =
      '正在注册，接口较慢请等几秒，不要重复点。';
    var done = function () {
      claiming = false;
      btn.disabled = false;
      btn.textContent = oldText;
    };
    var body = { initData: initData, rebind: !!rebind };
    if (deviceId) body.device_id = deviceId;
    if (deviceSecretHash) body.device_secret_hash = deviceSecretHash;
    post('/api/reg', body).then(function (d) {
      done();
      if (d.ok && d.bound) {
        document.getElementById('reg-id').textContent = '已自动绑定本机';
        document.getElementById('reg-hint').textContent =
          '不用复制注册 ID：本机已绑定成功，正在回软件自动解锁…';
        setTimeout(function () { if (tg && tg.close) tg.close(); }, 1800);
        return;
      }
      if (d.ok) {
        regId = d.reg_id;
        document.getElementById('reg-id').textContent = regId;
        document.getElementById('reg-hint').textContent =
          '注册 ID 一次性、24 小时有效，已自动复制，回软件「TG 鉴权」页粘贴点验证。' +
          (d.rebound ? '旧设备绑定已作废。' : '');
        copyReg(true);
      } else {
        var reason = d.reason;
        if (!retried && (reason === 'busy' || reason === 'lookup_failed')) {
          document.getElementById('reg-id').textContent = '正在自动重试…';
          document.getElementById('reg-hint').textContent =
            '服务器忙了一下，正在自动重试，请稍等。';
          setTimeout(function () { claimReg(rebind, true); }, 1800);
          return;
        }
        document.getElementById('reg-id').textContent =
          d.reason === 'not_member' ? '不在鸿蒙群内，进群再领'
          : d.reason === 'already_bound' ? '已绑定，不用重复注册'
          : d.reason === 'quota_exceeded' ? '服务器额度满了，明早 8 点恢复'
          : d.reason === 'busy' || d.reason === 'lookup_failed'
            ? '服务器忙，点按钮再来一次'
          : '领取失败，点按钮重试';
      }
    }).catch(function () {
      done();
      document.getElementById('reg-id').textContent = '网络超时，点按钮重试';
      document.getElementById('reg-hint').textContent =
        '连不上鉴权服务器（梯子/网络问题），确认网络后点「直接注册」重试。';
    });
  }
  function copyReg(silent) {
    if (!regId) {
      if (tg && tg.showAlert) tg.showAlert(panelData && panelData.bound
        ? '已绑定，但鉴权 ID 暂没取到，刷新面板再复制'
        : '先领取注册 ID 再复制');
      return;
    }
    var done = function () {
      if (!silent && tg && tg.showAlert) tg.showAlert('注册 ID 已复制：' + regId);
    };
    var fallback = function () {
      var ta = document.createElement('textarea');
      ta.value = regId;
      ta.style.position = 'fixed'; ta.style.opacity = '0';
      document.body.appendChild(ta);
      ta.focus(); ta.select();
      var ok = false;
      try { ok = document.execCommand('copy'); } catch (e) {}
      document.body.removeChild(ta);
      if (ok) { done(); return; }
      var el = document.getElementById('reg-id');
      var range = document.createRange();
      range.selectNodeContents(el);
      var sel = window.getSelection();
      sel.removeAllRanges(); sel.addRange(range);
      if (!silent && tg && tg.showAlert) tg.showAlert('自动复制失败，已选中注册 ID，长按复制：' + regId);
    };
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(regId).then(done, fallback);
    } else {
      fallback();
    }
  }
</script>
</body>
</html>`;
