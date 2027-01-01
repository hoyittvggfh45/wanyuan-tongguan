// MusicK 内置洛雪音源播种（2026-12-26 用户上传墨澜聚合
// 音源 v2.5.0 令「能不能内置到音乐模块里」）。
//
// 实证结论（2026-12-26 核查）：
// - 墨澜聚合音源 v2.5.0（白姬9527，2026-12-26 更新）是
//   标准 LX 自定义源：lx.on(request) + lx.send(inited)，
//   声明 tx/wy/kw/kg/mg/qs/sd/joox 八源 musicUrl，无
//   到期声明（ikun 冬至限定已于 2026-12-23 到期且
//   API_KEY 为空，本脚本无全局 API_KEY，个别备后端
//   X-Api-Key 为空不挡主后端）。
// - MusicK 后端（0.3.46/0.3.69 同）自带 LX 宿主：
//   Web UI 内 lx 垫片执行脚本，脚本存后端数据目录
//   music-scripts/，接口 GET/POST /api/music/scripts、
//   POST /api/music/scripts/import、toggle、DELETE。
//   播放解析每次先 loadScripts() 重拉列表，播种后
//   下一首即生效，不用重启模块。
// - vpm 包内预置走不通：壳安装只解 classes.dex +
//   assets/ + lib/，data/ 更新保留整目录搬入，包里
//   塞 data/music-scripts/ 不落盘、塞 assets/ 后端
//   不扫。dex 桥也没有脚本预置口。
// 所以内置走壳侧播种：脚本随壳资产下发（热补丁
// bundle 须带 assets/music/lx_molan_v2.5.0.js），
// MusicK 装好/打开时经后端导入接口自动导入一次。
// 播种标记记版本：用户在 MusicK 里删掉/停用后不
// 复活；用户手动导入了更新版不降级；旧版同名脚本
// 先删后导换新。导入失败不记标记，下次打开重试。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'hot_asset_override.dart';
import 'listening_session.dart';

/// MusicK 模块 id（清单 id，org.jmwpower.musick）。
const String kMusicKModuleId = 'org.jmwpower.musick';

/// 内置脚本资产路径（热补丁 bundle 同路径带一份）。
const String kBuiltinLxScriptAsset = 'assets/music/lx_molan_v2.5.0.js';
const String kBuiltinLxScriptName = '墨澜聚合音源';
const String kBuiltinLxScriptVersion = '2.5.0';

/// 内置脚本本体 sha256（用户上传原文件，553482 B）：
/// 资产被截断/换错时不导入坏脚本。
const String kBuiltinLxScriptSha256 =
    '40eb82fb06841c8ab13340ec21d9085beb9e0285d5d140d9c1de21e5ced139ce';

/// MusicK 后端本机地址（dex 桥 -port 2591 拉起）。
const String kMusicKBackendBase = 'http://127.0.0.1:2591';

const String _seededVersionKey = 'musick_lx_seed_molan_version';

/// 后端脚本列表里的一条（GET /api/music/scripts）。
class MusicKLxScriptEntry {
  const MusicKLxScriptEntry({
    required this.id,
    required this.name,
    required this.version,
    required this.enabled,
  });

  final String id;
  final String name;
  final String version;
  final bool enabled;
}

/// 播种动作：已是新版/更新版不动、缺失导入、旧版替换。
enum MusicKLxSeedAction { none, import, replace }

/// 版本号比较：按数字段逐段比，非数字段忽略；
/// 'v2.5.0' 与 '2.5.0' 等同。认不出版本回 0 段。
List<int> lxVersionParts(String version) => [
  for (final part in version.replaceAll(RegExp(r'^[vV]'), '').split('.'))
    int.tryParse(part.replaceAll(RegExp(r'[^0-9].*$'), '')) ?? 0,
];

int compareLxVersions(String a, String b) {
  final pa = lxVersionParts(a);
  final pb = lxVersionParts(b);
  final len = pa.length > pb.length ? pa.length : pb.length;
  for (var i = 0; i < len; i++) {
    final va = i < pa.length ? pa[i] : 0;
    final vb = i < pb.length ? pb[i] : 0;
    if (va != vb) return va.compareTo(vb);
  }
  return 0;
}

/// 按后端现有脚本决定播种动作（纯函数，可测）。
/// 同名脚本取最高版本那条判：>= 内置版不动（用户
/// 手动导入的更新版不降级、已停用也不强开），
/// < 内置版替换，没有同名才导入。
MusicKLxSeedAction musicKLxSeedAction(
  List<MusicKLxScriptEntry> scripts, {
  String name = kBuiltinLxScriptName,
  String bundledVersion = kBuiltinLxScriptVersion,
}) {
  MusicKLxScriptEntry? best;
  for (final entry in scripts) {
    if (entry.name != name) continue;
    if (best == null || compareLxVersions(entry.version, best.version) > 0) {
      best = entry;
    }
  }
  if (best == null) return MusicKLxSeedAction.import;
  return compareLxVersions(best.version, bundledVersion) >= 0
      ? MusicKLxSeedAction.none
      : MusicKLxSeedAction.replace;
}

/// 解析 GET /api/music/scripts 响应（{scripts:[...]}，
/// 兼容 {data:{scripts:[...]}} 包裹）。
List<MusicKLxScriptEntry> parseMusicKLxScripts(Object? decoded) {
  Object? list;
  if (decoded is Map) {
    list = decoded['scripts'];
    if (list == null && decoded['data'] is Map) {
      list = (decoded['data'] as Map)['scripts'];
    }
  }
  if (list is! List) return const [];
  return [
    for (final item in list)
      if (item is Map)
        MusicKLxScriptEntry(
          id: '${item['id'] ?? ''}',
          name: '${item['name'] ?? ''}',
          version: '${item['version'] ?? ''}',
          enabled: item['enabled'] != false,
        ),
  ];
}

Future<Object?> _backendJson(
  String method,
  String path, {
  Object? body,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    final request = await client
        .openUrl(method, Uri.parse('$kMusicKBackendBase$path'))
        .timeout(timeout);
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    final response = await request.close().timeout(timeout);
    final text = await response.transform(utf8.decoder).join().timeout(timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw HttpException('MusicK 后端 HTTP ${response.statusCode}');
    }
    if (text.trim().isEmpty) return null;
    final decoded = jsonDecode(text);
    if (decoded is Map && decoded['ok'] == false) {
      throw StateError('${decoded['error'] ?? 'MusicK 后端拒绝'}');
    }
    return decoded;
  } finally {
    client.close(force: true);
  }
}

Future<void> _markSeeded(String version) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(_seededVersionKey, version);
}

/// 单次播种尝试：后端没起/资产没到/导入失败都回
/// false 不记标记，等下次打开 MusicK 再试。
Future<bool> _seedOnce() async {
  final prefs = await SharedPreferences.getInstance();
  final seeded = prefs.getString(_seededVersionKey) ?? '';
  if (seeded.isNotEmpty &&
      compareLxVersions(seeded, kBuiltinLxScriptVersion) >= 0) {
    // 已播种过这一版：用户删掉/停用是他的决定，不复活。
    return true;
  }
  final decoded = await _backendJson(
    'GET',
    '/api/music/scripts',
    timeout: const Duration(seconds: 2),
  );
  final scripts = parseMusicKLxScripts(decoded);
  final action = musicKLxSeedAction(scripts);
  if (action == MusicKLxSeedAction.none) {
    // 已有同名新版/更新版（多半用户手动导入）：记标记收工。
    await _markSeeded(kBuiltinLxScriptVersion);
    return true;
  }
  final bytes = await HotAssets.load(kBuiltinLxScriptAsset);
  final scriptBytes = bytes.buffer.asUint8List(
    bytes.offsetInBytes,
    bytes.lengthInBytes,
  );
  if (sha256.convert(scriptBytes).toString() != kBuiltinLxScriptSha256) {
    // 资产与内置脚本对不上（补丁 bundle 漏带/截断）：不导坏脚本。
    return false;
  }
  if (action == MusicKLxSeedAction.replace) {
    for (final entry in scripts) {
      if (entry.name == kBuiltinLxScriptName && entry.id.isNotEmpty) {
        await _backendJson(
          'DELETE',
          '/api/music/scripts?id=${Uri.encodeQueryComponent(entry.id)}',
        );
      }
    }
  }
  await _backendJson(
    'POST',
    '/api/music/scripts/import',
    body: {'script': utf8.decode(scriptBytes), 'name': kBuiltinLxScriptName},
    timeout: const Duration(seconds: 15),
  );
  await _markSeeded(kBuiltinLxScriptVersion);
  return true;
}

Future<void>? _seedInFlight;

/// 确保内置墨澜音源已导入 MusicK。MusicK 装好后与
/// 打开模块页时调：后端随模块打开才起，[poll] 时
/// 每 2 秒重试至多 60 秒等后端起来；听书中不轮询
/// （补丁84 定根：后台活听书中照跑会招重启），只试
/// 一次。并发调用合并成一趟，失败静默下次再试。
Future<void> ensureMusicKLxSeed({bool poll = false}) {
  return _seedInFlight ??= () async {
    try {
      final deadline = DateTime.now().add(const Duration(seconds: 60));
      while (true) {
        try {
          if (await _seedOnce()) return;
        } catch (_) {
          // 后端还没起/导入被拒：轮询窗口内继续等。
        }
        if (!poll ||
            ListeningSession.instance.active ||
            DateTime.now().isAfter(deadline)) {
          return;
        }
        await Future<void>.delayed(const Duration(seconds: 2));
      }
    } finally {
      _seedInFlight = null;
    }
  }();
}
