/// TG 鉴权三处常量（2026-12-12 用户连令定版）。
///
/// 原签名鉴权链（仓库 feed.txt 验签 → CF hmauth → 24h 缓存）已整项
/// 移除，只留 TG 鉴权。本文件单独成册是因为鉴权核心的密钥派生
/// （lib/auth/auth_gate.dart）与 TG 鉴权本体（tg_group_auth.dart）
/// 都要读它：改/删这里的公钥，核心派生即断裂、App 起不来——
/// 鉴权常量与承重启动链绑死，不是可随手摘掉的开关。
library;

import '../security/hardening.dart';

/// TG 鉴权服务器地址三路（2026-12-13 用户令三路鉴权）：Vercel
/// 直达主路（不经 CF、不用改 DNS）、CF 兜底。顺序即尝试顺序，
/// 一路连不上/5xx 自动切下一路。
// 字符串加密（2026-12-18 A 档）：地址编译期异或编码、运行时
// 解，解出值与旧常量逐字相同，鉴权派生链不受影响。
final List<String> kTgAuthServerUrls = <String>[
  hmObfString(
    '5c7D2pSKuuh/njl59piKi9bFy9OtqNBwV3YUPfxDmQTul8I=',
    'hm-str-auth1-v1',
  ),
  hmObfString('LkouXsy+zo7XuxNN/uF+eHwLCUg6nog=', 'hm-str-auth2-v1'),
];

/// 兼容旧引用：主路地址。
final String kTgAuthServerUrl = hmObfString(
  '5c7D2pSKuuh/njl59piKi9bFy9OtqNBwV3YUPfxDmQTul8I=',
  'hm-str-auth1-v1',
);

/// 凭证签名公钥 JWK（ECDSA P-256）。私钥只在 Worker secret。
/// 同时参与鉴权核心三路派生（自身签名 + 本公钥指纹 + 种子分片）。
const String kTgAuthPublicKeyJwk =
    '{"kty":"EC","crv":"P-256",'
    '"x":"wtk-gK4fGSAxLnilRllOZw4uVZpmZMroY51zYHr-8QI",'
    '"y":"ve1Tr8jNVkWCE06yfCYPkvegU27oqORHf5EKWkcrSUc"}';

/// Vercel 主路签名公钥（2026-12-13）：CF 私钥读不出、额度满时
/// 签名代理回 429 壳连不上。Vercel 用新钥本地签名脱 CF，壳双
/// 公钥验签（新钥 Vercel / 旧钥 CF 兜底与缓存凭证）。旧公钥
/// 常量不动，核心三路派生不断裂。
const String kTgAuthPublicKeyJwkV2 =
    '{"kty":"EC","crv":"P-256",'
    '"x":"9fM-vePdGIqX-JrG-_sN3CE8q6_wnyZOi4VJ176aF58",'
    '"y":"nhGsbXoFGJXphcoQjqGqQrn6LTKxU0Fq1MaaGV8z1Yw"}';

/// 第四路兜底（2026-12-13 用户令公开仓哈希鉴权）：公开仓放
/// 300000 预设 ID 的 SHA-256 哈希清单（哈希扒不回 ID），机器人
/// 随机发 ID，壳拉清单本地比对，壳不带任何令牌。清单只含哈希，
/// 公开可读；ID 绑定手机型号，换型号/替换 ID 旧 ID 报废。
final String kAuthIdHashesUrl = hmObfString(
  'SOsG0OO/jItus2E+Cai2MOUB0op2AgyvvoKTzdKuZQxWMT4vuuFWtZPckuW3xuoa248/zzVMkKA7wy8ad+6jh4e3EQ+NmHdh0wDxD7aoaN/uzJU8Z6/KcHo6gQ==',
  'hm-str-hashUrl-v1',
);

/// 哈希分片（30 万条全清单约 20MB 节流）：按哈希首字符 16 片，
/// 壳只拉命中的一片（约 1.3MB）；全清单保留兼容旧版壳。
final String kAuthIdHashesShardUrlPrefix = hmObfString(
  'NagUqJM9Hb6Ud0X6OcQbBDKdnRg78pe5r7X0hYbSF/BkNVVoO+nYpQxlSIyPBORLRzsxmbgE+aY0IopVoTxw1JjF7I3dsW3P8LhTkAEeBxaO4RF/',
  'hm-str-hashPrefix-v1',
);
final String kAuthIdHashSalt = hmObfString(
  'xIWT25BRiAKVccN6Sp2EKFlgaw==',
  'hm-str-salt-v1',
);

/// 绑定引导里给用户看的机器人用户名：私聊它要注册 ID。
final String kTgAuthBotUsername = hmObfString(
  'F9ORlGEDwy//L7MI',
  'hm-str-bot-v1',
);

/// 未通过 TG 鉴权时的退出窗口（用户令「鉴权 2 分钟没有验证就闪退」）：
/// 启动后 2 分钟内没验证通过直接退出 App；只有未过期有效凭证才免
/// 退出，断网不宽限（与旧 24h 宽限冲突以新令为准）。
const Duration kTgAuthVerifyWindow = Duration(minutes: 2);

/// 鸿蒙群邀请链接（鉴权查鸿蒙群成员，无需关注频道）。
final String kTgGroupInviteUrl = hmObfString(
  'OxZMGOEO4i1LtsRt2V92xeAnjeYPLNLj3Ko7/2iW',
  'hm-str-group-v1',
);

/// 一键自动注册链接（2026-12-13 用户令「机器人注册自动注册」）：
/// 带着本机 device_id+设备密钥 hash 深链进机器人私聊
/// （?start=dev_id_hash16，只带 hash 不带密钥），机器人回
/// 一个 web_app 面板按钮，点开带 initData 身份，Worker 在面板里把
/// device <-> tg 绑好，用户不用复制注册 ID、不用回软件粘贴——软件
/// 这边轮询 /check，绑上就自动解锁。不走 ?startapp= 直达：未配
/// Main Mini App 时 startapp 打开不带身份，新号面板「没拿到 TG 身份」。
Uri tgAuthAutoBindUri(String deviceId, [String secretHash = '']) => Uri.parse(
  'https://t.me/${kTgAuthBotUsername.replaceFirst('@', '')}'
  '?start=dev_${Uri.encodeComponent(deviceId)}'
  '${secretHash.isEmpty ? '' : '_$secretHash'}',
);

/// TG 深链（2026-12-18 录屏定根）：https://t.me 在部分机型
/// （vivo 浏览器抢链接）会被浏览器接走、加载不出，装了 TG
/// 也不进 TG。自动注册/面板/进群一律 tg:// 深链优先直达
/// Telegram app，https 只在深链拉不起（没装 TG）时兜底。
Uri tgAuthAutoBindDeepLinkUri(String deviceId, [String secretHash = '']) =>
    Uri.parse(
      'tg://resolve?domain=${kTgAuthBotUsername.replaceFirst('@', '')}'
      '&start=dev_${Uri.encodeComponent(deviceId)}'
      '${secretHash.isEmpty ? '' : '_$secretHash'}',
    );

/// 机器人面板深链 / https 兜底（签到、下载最新版共用）。
Uri tgBotPanelDeepLinkUri() => Uri.parse(
  'tg://resolve?domain=${kTgAuthBotUsername.replaceFirst('@', '')}'
  '&start=panel',
);

Uri tgBotPanelUri() => Uri.parse(
  'https://t.me/${kTgAuthBotUsername.replaceFirst('@', '')}?start=panel',
);

/// 鸿蒙群邀请深链：从 https 邀请链接的 +hash 段换 tg://join；
/// 解析不出回 null，调用方走 https 兜底。
Uri? tgGroupInviteDeepLinkUri() {
  final invite = Uri.tryParse(kTgGroupInviteUrl);
  final segment = invite == null || invite.pathSegments.isEmpty
      ? ''
      : invite.pathSegments.last;
  if (!segment.startsWith('+') || segment.length < 2) return null;
  return Uri.parse('tg://join?invite=${segment.substring(1)}');
}
